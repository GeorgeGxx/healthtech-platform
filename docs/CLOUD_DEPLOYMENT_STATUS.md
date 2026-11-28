# Cloud Deployment Status — `healthtech-platform`

Last reviewed: 2026-11-28

## Decision summary

| Topic | Current repository position |
|---|---|
| Cloud provider retained for this project | Microsoft Azure |
| Local development and validation | Docker Compose and Minikube; Azure DevOps validation pipelines |
| Cloud infrastructure code | Azure Terraform roots and modules under `terraform/environments/azure/` and `terraform/modules/azure/` |
| Cloud deployment status | Disabled by default. Service image publication/deployment requires `enableCloudDeploy: true`; Terraform plan/apply requires `enableCloudPlanApply: true`. These opt-ins must remain off while cloud deployment is paused. |
| GCP in this repository | No GCP delivery target is configured. |

Azure is the intended cloud architecture for this repository, not a claim that Azure resources are provisioned or serving traffic. This review verifies checked-in configuration only; it did not inspect Azure subscriptions, service connections, Terraform state, or live deployments. See [Azure architecture](./ARCHITECTURE_AND_AZURE.md) and [Azure DevOps pipeline design](./DEVSECOPS_AND_AZURE_DEVOPS.md) for implementation details.

## Current pipeline behavior

- Azure DevOps pipelines run tests, security checks, image build/SBOM, and policy validation according to their triggers.
- All cloud image pushes and AKS deployment stages are guarded by `enableCloudDeploy`, whose checked-in default is `false`.
- Terraform applies are included in the pipeline only when `enableCloudPlanApply` is explicitly true; its checked-in default is `false`. The Terraform plan stage itself currently invokes `AzureCLI@2` and Azure authentication on supported branches, so treat it as a cloud-connected operation and do not equate it with offline validation.
- `platform-minikube.ps1` and Docker Compose are the available local execution paths.

Do not infer a successful cloud deployment from a green validation pipeline, a Terraform module, or an AKS Helm chart. Cloud rollout requires explicit owner authorization, configured credentials, a reviewed plan, and the required Azure DevOps environment approvals.

## Reactivation checklist

Confirm Azure account/subscription and resource ownership, backend/state and workspace, service connections/OIDC, AKS/ACR and managed dependencies, secrets, backup/restore, budget alerts, and Azure DevOps environment checks. Review Terraform plan and image/Helm changes, then explicitly opt in only to the approved environment. No deployment was enabled by this documentation change.
