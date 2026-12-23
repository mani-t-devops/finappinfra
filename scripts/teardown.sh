#!/usr/bin/env bash
# Usage: scripts/teardown.sh <dev|preprod|prod>
set -euo pipefail
ENV="$1"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/infra/envs/$ENV"
terraform init -input=false >/dev/null

CLUSTER=$(terraform output -raw cluster_name 2>/dev/null || true)
if [ -n "$CLUSTER" ] && aws eks describe-cluster --name "$CLUSTER" >/dev/null 2>&1; then
  export KUBECONFIG="$HOME/.kube/finapp-$ENV"
  aws eks update-kubeconfig --name "$CLUSTER" --region us-east-2
  kubectl -n finapp delete ingress finapp --ignore-not-found --wait=true
  VPC=$(terraform output -raw vpc_id)
  for _ in $(seq 1 30); do
    LEFT=$(aws elbv2 describe-load-balancers --query "length(LoadBalancers[?VpcId=='$VPC'])" --output text)
    [ "$LEFT" = "0" ] && break
    echo "waiting for the ALB to be deleted..."; sleep 10
  done
fi

terraform destroy -input=false -auto-approve
