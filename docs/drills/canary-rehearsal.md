# Canary rehearsal: healthy release promoted, broken release aborted

Workflow: [`canary.yml`](../../.github/workflows/canary.yml) · Script: [`scripts/canary-rehearsal.sh`](../../scripts/canary-rehearsal.sh) · Manifests: [`rollouts/lab.yaml`](../../rollouts/lab.yaml)

## Setup
kind cluster on a GitHub Actions runner, Argo Rollouts v1.10.2, PayPoint (NekoBet) frontend built from source.
The Rollout has 4 replicas and three steps: `setWeight: 50` (2 canary pods), a job-based analysis that sends
40 requests to the **canary service only** and fails above a 5% error rate, then `setWeight: 100`.

The broken release is a config change that starts and passes a TCP readiness probe but answers 500 to every
request: the kind of failure that health checks miss and canary analysis is meant to catch.

## First passing run (run 47740252398, 2026-12-07)

| Step | Result | Seconds |
|---|---|---:|
| v1 deployed | Healthy | 4 |
| v2 (healthy) | analysis Successful, promoted | 19 |
| v3 (broken) | analysis Failed, rollout aborted, stable unchanged | 20 |
| Desired state fixed to v2 | Healthy | 0 |
| Probe on the stable service during v3 | 240 ok, 0 failed | — |

Abort reason recorded by Argo Rollouts: `Metric "error-rate" assessed Failed due to failed (1) > failureLimit (0)`.

## Second run: the stable service dropped requests

The next run (same manifests) failed its own check: the probe on the **stable** service saw 2 of 240 requests
fail during the broken release. The canary step scales the stable ReplicaSet from 4 to 2 pods, and nginx exited on
SIGTERM before Kubernetes removed those pods from the Service endpoints. The fix is a 5 s `preStop` sleep (and a
15 s grace period), so endpoints update before the process stops.

| Run (after the fix) | Trigger | v2 promoted (s) | v3 aborted (s) | Stable probe |
|---|---|---:|---:|---|
| 47742135602 | pull_request | 17 | 21 | 240 ok, 0 failed |
| 47742185558 | workflow_dispatch | 20 | 20 | 240 ok, 0 failed |
| 47742197823 | workflow_dispatch | 18 | 21 | 240 ok, 0 failed |

The failing run did not record failure timestamps, so the cause is the most likely explanation rather than a
proven one; the probe now logs the time of every failed request (`reports/stable-probe.log`).

## Notes and limits
- The first CI attempt failed before the rehearsal: Argo Rollouts' CRDs exceed the client-side apply annotation
  limit; installing with `kubectl apply --server-side` fixed it.
- Replica-weighted canary: without a traffic router (Istio, NGINX, Gateway API) the weight is a pod ratio,
  not an exact share of requests. The analysis avoids that by probing the canary service directly.
- Fixing the desired state takes 0 s because v2 is still the stable ReplicaSet; in GitOps the same fix is a
  revert commit that Argo CD syncs.
- One run on a single-node cluster; numbers vary between runs.

## On Amazon EKS (2026-12-07)

[eks-rehearsal.yml run 47931856221](https://github.com/vzuliani97/opscircuit/actions/runs/47931856221), sandbox account:

| Step | Result |
|---|---|
| Image | `ghcr.io/vzuliani97/paypoint-frontend` by digest; `cosign verify` required the signer to be `nekobet/.github/workflows/ci.yml@refs/heads/main` |
| Cluster | EKS 1.34 (eks.39), two on-demand `t3.small` nodes in public subnets, API endpoint open to the runner's /32 only; created in 722 s |
| Healthy release (v2) | promoted after a passing analysis in 19 s |
| Broken release (v3) | aborted after a failing analysis in 21 s; stable probe 240 ok / 0 failed |
| Destroy | 683 s; 0 resources in Terraform state, no cluster; the one security group the tagging index still listed no longer existed |

What it took to get there, kept because it is the useful part:

1. **Free plan instance types.** The first apply created the control plane but the node group never got an instance: the
   account is on the AWS free plan, which refused `t3.medium` spot as "not eligible for Free Tier". `t3.small` on demand is
   eligible.
2. **Cancelled apply, stale lock.** Cancelling that run left the node group still creating and the S3 state lock in place,
   so the always-run destroy could not take the lock. I deleted the node group by hand, added a `destroy-only` mode that
   skips the lock, and made it remove the stale lock file once the state is empty.
3. Cost of the three attempts: about an hour and a half of EKS control plane and about 25 minutes of two `t3.small` nodes, well under
   a dollar.

### With admission control ([run 47946836110](https://github.com/vzuliani97/opscircuit/actions/runs/47946836110))

Kyverno v1.19.1 and `policies/verify-nekobet-images.yaml` (an `ImageValidatingPolicy`, cosign keyless, Rekor) were
installed before the canary, so the canary ran with signature checks on every pod: v2 promoted in 23 s, v3 aborted in
37 s, stable probe 240/240. Then, as server-side dry runs in a separate namespace:

| Image reference | Result |
|---|---|
| the signed multi-arch index digest | admitted |
| the `linux/amd64` manifest digest of the same image (same bytes, nobody signed this digest) | denied: *The image is not signed by NekoBet's CI on main.* |

The first attempt ran these probes in `canary-lab`, where Pod Security "restricted" rejected both bare pods before
Kyverno saw them; the probes now use their own namespace so the check measures the policy, not Pod Security.

### With GitOps ([run 47969510469](https://github.com/vzuliani97/opscircuit/actions/runs/47969510469))

All in one job on three `t3.small` nodes: canary (v2 promoted in 21 s, v3 aborted in 33 s, stable 240/240), admission
(signed digest admitted, unsigned digest denied), then Argo CD v3.5.6 core:

| Step | Result |
|---|---|
| Sync `k8s/eks-gitops-drill` at the commit under test | Synced/Healthy in 10 s |
| Hand-made drift: `deployment/web` 2 → 0 replicas, `configmap/web-config` MODE desired → tampered | restored by self-heal in 7 s (2/2 ready, MODE=desired) |
| Destroy | 688 s; 0 resources in Terraform state, no cluster |

Three earlier attempts failed and each taught something: the core install has no `default` AppProject (the drill now
creates a narrow one), the drill pods waited for room while the canary still ran (its namespace is now deleted first),
and nginx in the frontend image exits when the `backend` upstream name does not resolve (the drill now carries the same
stub Service as the canary lab).

### A leftover the check missed (found 2026-12-09)

A manual inventory two days later found one `opscircuit` launch template from the first, cancelled run (free, but still
a leftover). The workflow's check had looked only at resources tagged with the current run id, through the tagging index,
which also lags behind deletions. I deleted the template, and the check now asks EKS, EC2 and CloudWatch Logs directly
for anything with the project tag from any run: clusters, instances, VPCs, launch templates and log groups must all be 0.
