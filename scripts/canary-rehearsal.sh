#!/usr/bin/env bash
# Canary rehearsal with Argo Rollouts, on kind (default) or EKS.
#   1. deploy v1 and wait until Healthy
#   2. healthy release v2: canary analysis passes, the rollout is promoted
#   3. broken release v3: canary analysis fails, the rollout aborts, stable keeps serving
#   4. fix the desired state back to v2 and confirm Healthy
# Writes reports/canary-rehearsal.json. Requires: kubectl context on the cluster,
# Argo Rollouts installed and the frontend image reachable: on kind it is loaded into the nodes
# (paypoint-frontend:v1, pull policy Never); on EKS set IMAGE to a registry digest and PULL_POLICY=IfNotPresent.
set -euo pipefail

IMAGE=${IMAGE:-paypoint-frontend:v1}
PULL_POLICY=${PULL_POLICY:-Never}
ENVIRONMENT=${ENVIRONMENT:-kind (GitHub Actions runner)}
LIMITATIONS=${LIMITATIONS:-Replica-weighted canary (no traffic router); one run on a single-node kind cluster.}

NS=canary-lab
OUT=${OUT:-reports/canary-rehearsal.json}
K="kubectl -n $NS"
mkdir -p "$(dirname "$OUT")"

phase() { $K get rollout frontend -o jsonpath='{.status.phase}'; }
stable_hash() { $K get rollout frontend -o jsonpath='{.status.stableRS}'; }

wait_phase() { # wait_phase <wanted> <timeout-seconds>
  local want=$1 limit=$2 start=$SECONDS
  until [ "$(phase)" = "$want" ]; do
    if (( SECONDS - start > limit )); then
      echo "timeout waiting for $want (now: $(phase))" >&2
      $K get rollout frontend -o yaml | tail -40 >&2
      return 1
    fi
    sleep 2
  done
  echo $(( SECONDS - start ))
}

echo "== deploy v1"
sed -e "s#image: paypoint-frontend:v1#image: $IMAGE#" -e "s#imagePullPolicy: Never#imagePullPolicy: $PULL_POLICY#" \
  rollouts/lab.yaml | kubectl apply -f -
t_v1=$(wait_phase Healthy 180)
rs_v1=$(stable_hash)

echo "== healthy release v2"
$K patch rollout frontend --type=json \
  -p '[{"op":"replace","path":"/spec/template/spec/containers/0/env/0/value","value":"v2"}]'
sleep 3
t_v2=$(wait_phase Healthy 300)
rs_v2=$(stable_hash)
[ "$rs_v2" != "$rs_v1" ] || { echo "v2 was not promoted" >&2; exit 1; }

echo "== broken release v3 (stable probe running in parallel)"
$K delete pod stable-probe --ignore-not-found --wait=true >/dev/null
# shellcheck disable=SC2016 # the probe script is expanded inside the pod
$K run stable-probe --image="$IMAGE" --image-pull-policy="$PULL_POLICY" --restart=Never \
  --overrides='{"spec":{"automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":101,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"stable-probe","image":"'"$IMAGE"'","imagePullPolicy":"'"$PULL_POLICY"'","command":["sh","-c","ok=0; fail=0; for i in $(seq 1 240); do if wget -q -O /dev/null -T 2 http://frontend-stable:8080/; then ok=$((ok+1)); else fail=$((fail+1)); echo \"failed at $(date -u +%H:%M:%S)\"; fi; sleep 0.5; done; echo ok=$ok fail=$fail"],"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}},"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"32Mi"}}}]}}' >/dev/null
$K wait --for=condition=Ready pod/stable-probe --timeout=60s >/dev/null
t_bad0=$SECONDS
$K patch rollout frontend --type=json -p '[
  {"op":"add","path":"/spec/template/spec/volumes/-","value":{"name":"broken","configMap":{"name":"nginx-broken"}}},
  {"op":"add","path":"/spec/template/spec/containers/0/volumeMounts/-","value":{"name":"broken","mountPath":"/etc/nginx/conf.d/default.conf","subPath":"default.conf"}},
  {"op":"replace","path":"/spec/template/spec/containers/0/env/0/value","value":"v3-broken"}]'
sleep 3
wait_phase Degraded 300 >/dev/null
t_abort=$(( SECONDS - t_bad0 ))
aborted_msg=$($K get rollout frontend -o jsonpath='{.status.message}' | sed 's/\\/\\\\/g; s/"/\\"/g')
rs_after_abort=$(stable_hash)
analysis_result=$($K get analysisrun -o jsonpath='{range .items[*]}{.status.phase}{" "}{end}')

echo "== fix the desired state (back to v2)"
$K patch rollout frontend --type=json -p '[
  {"op":"remove","path":"/spec/template/spec/containers/0/volumeMounts/1"},
  {"op":"remove","path":"/spec/template/spec/volumes/1"},
  {"op":"replace","path":"/spec/template/spec/containers/0/env/0/value","value":"v2"}]'
t_fix=$(wait_phase Healthy 180)

$K wait --for=jsonpath='{.status.phase}'=Succeeded pod/stable-probe --timeout=180s >/dev/null
$K logs stable-probe > "$(dirname "$OUT")/stable-probe.log"
probe=$(tail -1 "$(dirname "$OUT")/stable-probe.log")
stable_ok=${probe#ok=}; stable_ok=${stable_ok%% *}
stable_fail=${probe##*fail=}

status=PASS
[ "$rs_after_abort" = "$rs_v2" ] || status=FAIL
[ "$stable_fail" = "0" ] || status=FAIL
[[ "$aborted_msg" == *Abort* ]] || status=FAIL

cat > "$OUT" <<JSON
{
  "status": "$status",
  "environment": "$ENVIRONMENT",
  "seconds": {
    "v1_healthy": $t_v1,
    "v2_promoted_after_passing_analysis": $t_v2,
    "v3_aborted_after_failing_analysis": $t_abort,
    "desired_state_fixed_to_healthy": $t_fix
  },
  "stable_unchanged_after_abort": $( [ "$rs_after_abort" = "$rs_v2" ] && echo true || echo false ),
  "stable_probe_during_bad_release": {"ok": $stable_ok, "failed": $stable_fail},
  "abort_message": "$aborted_msg",
  "analysis_runs": "$(echo "$analysis_result" | xargs)",
  "image": "$IMAGE",
  "limitations": "$LIMITATIONS"
}
JSON
python3 -m json.tool "$OUT"   # fails the run if the report is not valid JSON
[ "$status" = PASS ]
