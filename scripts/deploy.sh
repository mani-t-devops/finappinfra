#!/usr/bin/env bash
# Usage: scripts/deploy.sh <dev|preprod|prod> <image-tag>
set -euo pipefail
ENV="$1"; TAG="$2"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# 1. Read this environment's Terraform outputs
OUT="$(cd "$ROOT/infra/envs/$ENV" && terraform init -input=false >/dev/null && terraform output -json)"
o() { echo "$OUT" | jq -r ".$1.value"; }
REGISTRY="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.us-east-2.amazonaws.com"
API_IMG="$REGISTRY/finapp/finance-api:$TAG"
WEB_IMG="$REGISTRY/finapp/finance-web:$TAG"
cd "$ROOT"

# 2. One kubeconfig file per environment
export KUBECONFIG="$HOME/.kube/finapp-$ENV"
aws eks update-kubeconfig --name "$(o cluster_name)" --region us-east-2

# 3. AWS Load Balancer Controller, with its IRSA role on the service account
helm repo add eks https://aws.github.io/eks-charts >/dev/null 2>&1 || true
helm repo update >/dev/null
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --namespace kube-system \
  --set clusterName="$(o cluster_name)" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set-string 'serviceAccount.annotations.eks\.amazonaws\.com/role-arn'="$(o lbc_role_arn)" \
  --set region=us-east-2 \
  --set vpcId="$(o vpc_id)" \
  --set keepTLSSecret=true \
  --wait
kubectl -n kube-system rollout restart deployment aws-load-balancer-controller
kubectl -n kube-system rollout status deployment aws-load-balancer-controller --timeout=180s

# 3b. Monitoring: Prometheus, Alertmanager, Grafana (cluster-internal only).
#     Set MONITORING=false to skip it, e.g. for a quick redeploy.
if [ "${MONITORING:-true}" = "true" ]; then
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo update >/dev/null
  helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
    --namespace monitoring --create-namespace \
    -f k8s/monitoring/values.yaml \
    --wait --timeout 10m
  kubectl apply -f k8s/monitoring/finapp-monitoring.yaml
fi

# 4. Namespace and non-secret config (ARNs only; IAM decides who can read them)
kubectl apply -f k8s/base/namespace.yaml
kubectl -n finapp create configmap finapp-config \
  --from-literal=DB_HOST="$(o db_host)" \
  --from-literal=DB_NAME=finapp \
  --from-literal=APP_SECRET_ARN="$(o app_secret_arn)" \
  --from-literal=JWT_SECRET_ARN="$(o jwt_secret_arn)" \
  --from-literal=MASTER_SECRET_ARN="$(o master_secret_arn)" \
  --dry-run=client -o yaml | kubectl apply -f -

# 5. Database migration first, under the migrator's IRSA role
kubectl -n finapp delete job finance-migrate --ignore-not-found
sed -e "s|IMAGE_API|$API_IMG|" -e "s|ROLE_ARN_MIGRATOR|$(o migrator_role_arn)|" \
  k8s/migrate/migrate-job.yaml | kubectl apply -f -
kubectl -n finapp wait --for=condition=complete job/finance-migrate --timeout=300s

# 6. Web and API tiers with this environment's overlay
kubectl kustomize "k8s/overlays/$ENV" \
  | sed -e "s|IMAGE_API|$API_IMG|" -e "s|IMAGE_WEB|$WEB_IMG|" -e "s|ROLE_ARN_API|$(o api_role_arn)|" \
  | kubectl apply -f -
kubectl -n finapp rollout status deploy/finance-api --timeout=300s
kubectl -n finapp rollout status deploy/finance-web --timeout=300s

# 6b. Let this environment's monitoring server (if it has one) scrape the API's metrics port
MON_IP="$(echo "$OUT" | jq -r '.monitoring_private_ip.value // empty')"
if [ -n "$MON_IP" ]; then
  sed "s|MONITORING_IP|$MON_IP|" k8s/monitoring/allow-monitoring-server.yaml | kubectl apply -f -
fi

# 7. Smoke test through the real ALB (the overlay allows tf-agent's IP)
for _ in $(seq 1 40); do
  HOST=$(kubectl -n finapp get ingress finapp -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
  if [ -n "$HOST" ] && curl -fsS -m 5 "http://$HOST/api/healthz" >/dev/null 2>&1; then
    echo "$ENV is live: http://$HOST"; exit 0
  fi
  sleep 15
done
echo "Smoke test failed for $ENV"; exit 1
