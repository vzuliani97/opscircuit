#!/usr/bin/env bash
# GitOps drift drill: Argo CD syncs k8s/eks-gitops-drill at REVISION, then someone changes the cluster by hand
# (scales the Deployment to zero and edits the ConfigMap). With automated sync and self-heal, Argo CD must
# restore git's state on its own. Writes reports/gitops-drift.json.
set -euo pipefail

REPO_URL=${REPO_URL:-https://github.com/vzuliani97/opscircuit.git}
REVISION=${REVISION:?commit to sync}
NS=gitops-drill
mkdir -p reports

now() { date +%s; }
wait_for() { # wait_for <timeout-s> <command...>
  local limit=$1; shift; local start; start=$(now)
  until "$@" >/dev/null 2>&1; do
    if (( $(now) - start > limit )); then return 1; fi
    sleep 1
  done
}

# The core install has no "default" project (argocd-server creates it), and a narrow project is safer anyway:
# only this repository, only the drill namespace, and Namespace as the one cluster-scoped kind.
cat <<APP | kubectl apply -f - >/dev/null
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: gitops-drill
  namespace: argocd
spec:
  sourceRepos: [$REPO_URL]
  destinations:
    - server: https://kubernetes.default.svc
      namespace: $NS
  clusterResourceWhitelist:
    - group: ""
      kind: Namespace
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: gitops-drill
  namespace: argocd
spec:
  project: gitops-drill
  source:
    repoURL: $REPO_URL
    targetRevision: $REVISION
    path: k8s/eks-gitops-drill
  destination:
    server: https://kubernetes.default.svc
    namespace: $NS
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
APP

synced_healthy() {
  [ "$(kubectl -n argocd get application gitops-drill -o jsonpath='{.status.sync.status}/{.status.health.status}')" = "Synced/Healthy" ]
}
restored() {
  [ "$(kubectl -n $NS get deploy web -o jsonpath='{.status.readyReplicas}')" = "2" ] &&
    [ "$(kubectl -n $NS get configmap web-config -o jsonpath='{.data.MODE}')" = "desired" ]
}

t0=$(now)
wait_for 300 synced_healthy || { echo "initial sync did not finish"; kubectl -n argocd get application gitops-drill -o yaml | tail -40; exit 1; }
first_sync=$(( $(now) - t0 ))
echo "initial sync: Synced/Healthy after ${first_sync}s"

# Drift by hand, the way an urgent fix in production often starts.
kubectl -n $NS scale deploy web --replicas=0 >/dev/null
kubectl -n $NS patch configmap web-config --type merge -p '{"data":{"MODE":"tampered"}}' >/dev/null
t1=$(now)
wait_for 300 restored || { echo "drift was not corrected"; kubectl -n argocd get application gitops-drill -o yaml | tail -40; exit 1; }
heal=$(( $(now) - t1 ))
echo "drift corrected: 2/2 ready and MODE=desired after ${heal}s"

ops=$(kubectl -n argocd get application gitops-drill -o jsonpath='{range .status.history[*]}{.id}{" "}{end}' | wc -w)
cat > reports/gitops-drift.json <<JSON
{
  "status": "PASS",
  "revision": "$REVISION",
  "seconds": { "initial_sync_to_healthy": $first_sync, "manual_drift_to_restored": $heal },
  "drift": ["deployment/web scaled 2 -> 0", "configmap/web-config MODE desired -> tampered"],
  "argo_sync_history_entries": $ops
}
JSON
cat reports/gitops-drift.json
