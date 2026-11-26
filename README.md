# CS3-infra

Employee lifecycle automation for Innovatech (CS3-MA-NCA): HR portal on ECS Fargate, Cognito sign-in,
Step Functions on-/offboarding, EC2 workspaces configured by SSM + Ansible.

## Layout
| Path | Contents | Lifetime |
|---|---|---|
| `terraform/bootstrap` | GitHub OIDC roles `cs3-github-plan` (PR, read-only) and `cs3-github-deploy` (main) | once, by hand |
| `terraform/base` | VPC, security groups, DynamoDB, Cognito, IAM groups, ECR, S3, workspaces, lifecycle workflows, SNS, Budgets | stays (data persists) |
| `terraform/runtime` | ECS Fargate cluster + services, internal ALB (HTTPS + Cognito), DNS, monitoring | destroy when idle |
| `app/` | HR portal: `frontend` (nginx) and `api` (Flask) | via pipeline |
| `ansible/workspace` | workspace playbooks: baseline, apps-hr, apps-dev | via pipeline |

## Pipelines (GitHub Actions on self-hosted runner `runner-01`, label `cs3`)
No AWS keys are stored in GitHub: every job gets short-lived credentials via OIDC.

| Workflow | Pull request | Push to `main` |
|---|---|---|
| `infra` | fmt, validate, tflint, **plan** (read-only role) | same + **apply** base, then runtime |
| `app` | code check + docker build | build, push to ECR (tag = commit SHA), rolling deploy on ECS, smoke test |
| `playbooks` | syntax check | publish to S3 + apply on all workspaces |

`infra` and `app` share one concurrency group, so they never change the Terraform state at the same time.
A failed ECS deployment is rolled back automatically (deployment circuit breaker).
