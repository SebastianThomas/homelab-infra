#!/usr/bin/env bash
#
# Ordered, idempotent apply of the cluster infrastructure.
# Used by .github/workflows/deploy.yml and for local runs.
#
# Requires: kubectl (with a working KUBECONFIG / context) and network access.
#
#   export KUBECONFIG=$PWD/kubeconfig/kube-cp-01.yaml
#   kubernetes/bootstrap.sh
#
set -euo pipefail

# --- pinned upstream operator versions (Renovate-managed) -------------------
# renovate: datasource=github-releases depName=cert-manager/cert-manager
CERT_MANAGER_VERSION="v1.22.0"
# renovate: datasource=github-releases depName=cloudnative-pg/cloudnative-pg
CNPG_VERSION="1.31.0"

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

step "Resource policy (kube-system default memory limits, batch priority class)"
kubectl apply -k "${here}/infrastructure/resource-policy"

step "Traefik configuration (K3s bundled Traefik)"
kubectl apply -k "${here}/infrastructure/traefik"

step "cert-manager ${CERT_MANAGER_VERSION}"
kubectl apply -f "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml"
# The upstream manifest sets no resources; re-applying it leaves these in place (each uses ~20-60Mi).
kubectl -n cert-manager set resources deploy/cert-manager --requests=cpu=10m,memory=64Mi --limits=memory=384Mi
kubectl -n cert-manager set resources deploy/cert-manager-cainjector --requests=cpu=10m,memory=48Mi --limits=memory=256Mi
kubectl -n cert-manager set resources deploy/cert-manager-webhook --requests=cpu=10m,memory=32Mi --limits=memory=128Mi
kubectl -n cert-manager rollout status deploy/cert-manager --timeout=180s
kubectl -n cert-manager rollout status deploy/cert-manager-webhook --timeout=180s
kubectl -n cert-manager rollout status deploy/cert-manager-cainjector --timeout=180s
kubectl apply -k "${here}/infrastructure/cert-manager"

step "Headscale + Headplane"
kubectl apply -k "${here}/infrastructure/headscale"
if ! kubectl -n headscale get secret headplane-secret >/dev/null 2>&1; then
  echo "  ! Secret headscale/headplane-secret is missing - Headplane will stay"
  echo "    NotReady until you create it (see infrastructure/headscale/README.md)."
fi
# Users and pod keys from infrastructure/headscale/users.json. Only warns: the rest must still deploy.
"${here}/infrastructure/headscale/sync-users.sh" ||
  echo "::warning::Headscale users were not synced - see infrastructure/headscale/README.md#users-as-code"

step "CloudNativePG operator ${CNPG_VERSION}"
kubectl apply --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-${CNPG_VERSION%.*}/releases/cnpg-${CNPG_VERSION}.yaml"
kubectl -n cnpg-system rollout status deploy/cnpg-controller-manager --timeout=180s
kubectl apply -k "${here}/infrastructure/cloudnative-pg"

step "Monitoring (VictoriaMetrics + VictoriaLogs + Grafana)"
# Ensure the Grafana admin login exists before the chart's Grafana pod first
# starts (Grafana bakes it into its DB on that first start). If it already
# exists we leave it alone - the deploy workflow owns password *changes*.
kubectl get namespace monitoring >/dev/null 2>&1 || kubectl create namespace monitoring
kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1 || \
  kubectl -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$(openssl rand -base64 24)"
# Grafana is reachable ONLY through the grafana-tailnet pod (its own Tailscale
# node) - without a pre-auth key that pod cannot register and nothing can reach
# Grafana. The deploy workflow writes this from TS_AUTHKEY_GRAFANA.
if ! kubectl -n monitoring get secret grafana-tailnet-authkey >/dev/null 2>&1; then
  echo "  ! Secret monitoring/grafana-tailnet-authkey is missing - the Grafana"
  echo "    tailnet node cannot register, so Grafana will be unreachable."
  echo "    See infrastructure/monitoring/README.md."
fi
# Installed via the in-cluster helm-controller (K3s HelmChart CRs) - async, so
# no rollout wait here. Check: kubectl -n monitoring get helmchart,pods
kubectl apply -k "${here}/infrastructure/monitoring"
# `apply -k` never prunes, so removing a manifest from git does not remove the
# object. Grafana's old public route has to go explicitly or Traefik keeps
# serving it. Idempotent; delete these lines once every cluster has converged.
kubectl -n monitoring delete httproute grafana --ignore-not-found

step "kured (coordinated automatic node reboots)"
# Installed via the in-cluster helm-controller (K3s HelmChart CR) - async, so
# no rollout wait here. Check: kubectl -n kured get helmchart,pods
kubectl apply -k "${here}/infrastructure/kured"

step "App-deployer identity (shared)"
# One ServiceAccount + ClusterRole that every app repo uses to deploy itself.
# homelab-infra carries NO per-app config - see kubernetes/apps/README.md.
kubectl apply -k "${here}/infrastructure/app-deployer"

step "done"
