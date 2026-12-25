# FinApp

Three-tier personal-finance app on AWS (ALB → web and API pods on EKS → RDS PostgreSQL), built by Terraform and deployed by Jenkins to three environments.

| Branch    | Environment | How changes arrive                |
|-----------|-------------|-----------------------------------|
| `develop` | dev         | PR from a feature branch          |
| `staging` | preprod     | PR from `develop` only            |
| `master`  | prod        | PR from `staging` only            |

The account-level pieces (IAM users and roles, security groups, the Jenkins and tf-agent servers, the state bucket) live in the separate `finapp-foundation` repo. Apply that first.

## Layout

```
infra/
  modules/network/   VPC, subnets, one NAT gateway
  modules/eks/       EKS cluster, nodes, add-ons, OIDC provider, LB controller IRSA role
  modules/data/      RDS PostgreSQL, Secrets Manager, app IRSA roles
  global/            ECR repositories, shared by all environments
  envs/dev|preprod|prod/   backend.tf, main.tf, terraform.tfvars
app/api/             Go API (Dockerfile)
app/web/             static frontend on nginx-unprivileged (Dockerfile)
k8s/base/            namespace, deployments, services, network policies, ingress
k8s/migrate/         one-off migration job
k8s/overlays/dev|preprod|prod/
scripts/deploy.sh    Helm LB controller + migrate + kustomize apply + smoke test
scripts/teardown.sh  destroys one environment
ci/Jenkinsfile       multibranch pipeline
ci/Jenkinsfile.teardown
```

## 1. Fill in the placeholders

Get the values from `finapp-foundation`:

```bash
cd ../finapp-foundation/foundation
terraform output account_id
terraform output agent_ip
terraform output admin_user_arns
curl https://checkip.amazonaws.com      # your IP
```

| Placeholder        | Value                                        | Files |
|--------------------|----------------------------------------------|-------|
| `<ACCOUNT_ID>`     | `account_id` output                          | `infra/global/main.tf`, `infra/envs/*/backend.tf` |
| `<AGENT_IP>`       | `agent_ip` output                            | `infra/envs/*/terraform.tfvars`, `k8s/overlays/*/kustomization.yaml` |
| `<YOUR_IP>`        | your public IP                               | same files as `<AGENT_IP>` |
| `<ADMIN_ROLE_ARN>` | your admin user's ARN from `admin_user_arns` (an IAM user ARN works for EKS access entries) | `infra/envs/*/terraform.tfvars` |
| `<PINNED_VERSION>` | a Trivy image tag you have checked, e.g. from the Trivy releases page | `ci/Jenkinsfile` |

Check none are left:

```bash
grep -rn "<ACCOUNT_ID>\|<AGENT_IP>\|<YOUR_IP>\|<ADMIN_ROLE_ARN>\|<PINNED_VERSION>" .
```

`ROLE_ARN_API`, `ROLE_ARN_MIGRATOR`, `IMAGE_API` and `IMAGE_WEB` in `k8s/` are **not** for you to fill in: `scripts/deploy.sh` replaces them at deploy time.

If your AWS account is on the Free plan and `t3.small` isn't in its free-tier-eligible list, change `node_instance_type` in each `terraform.tfvars`.

## 2. Create the Go module

The repo has no `go.mod` yet. Create it once, in the VS Code terminal:

```bash
cd app/api
go mod init finapp
go get github.com/aws/aws-sdk-go-v2/config github.com/aws/aws-sdk-go-v2/service/secretsmanager \
  github.com/golang-jwt/jwt/v5 github.com/jackc/pgx/v5 golang.org/x/crypto/bcrypt
go mod tidy && go vet ./... && go build ./...
cd ../..
```

Commit both `go.mod` and `go.sum`: the Dockerfile needs them.

## 3. Check locally

```bash
for d in infra/global infra/envs/dev infra/envs/preprod infra/envs/prod; do
  terraform -chdir=$d fmt -check && terraform -chdir=$d init -backend=false && terraform -chdir=$d validate
done
kubectl kustomize k8s/overlays/dev > /dev/null && echo kustomize OK
```

## 4. Push to the branches

```bash
git checkout develop
git add . && git commit -m "FinApp: infra, app, k8s, pipeline"
git push origin develop
```

Then follow the doc from Part 5 (ruleset) and Part 11 (Jenkins job and webhook). The first PR into `develop` shows the plan; merging it builds dev.

## Cost

EKS and the NAT gateway are not free. One environment costs about $0.22 an hour while it exists. Tear environments down at the end of each session with the `finapp-teardown` job or `scripts/teardown.sh <env>`.

