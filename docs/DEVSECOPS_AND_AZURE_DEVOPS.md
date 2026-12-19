# 🛡️ DevSecOps & Azure DevOps CI/CD (`healthtech-platform`)

> **Cloud deployment is paused:** Azure publication and AKS deploy stages require `enableCloudDeploy: true` (default `false`). Terraform apply requires `enableCloudPlanApply: true` (default `false`). See [Cloud Deployment Status](./CLOUD_DEPLOYMENT_STATUS.md).

> **Visual Blueprint:** [`docs/Diagrams.drawio`](./Diagrams.drawio) (Tab 3)

## 1. Centralized DevSecOps Hub (`devsecops/`)
All shift-left, supply-chain, policy, and post-deploy verification controls live in `devsecops/` and are shared by both Azure DevOps pipelines and `platform-minikube.ps1`:

- **SAST & Secrets:** Gitleaks (`devsecops/sast/gitleaks/.gitleaks.toml`), Semgrep (`devsecops/sast/semgrep/semgrep-rules.yaml`)
- **IaC & Containers:** TFLint (`devsecops/iac/tflint/.tflint.hcl`), Trivy (`devsecops/compliance/trivy/trivy.yaml` & `.trivyignore`)
- **Policy-as-Code:** OPA Conftest (`devsecops/policies/conftest/kubernetes.rego`), OPA Gatekeeper (`devsecops/policies/gatekeeper/`)
- **Supply Chain:** Sigstore Cosign (`devsecops/supply-chain/cosign/`)
- **DAST & Quality:** OWASP ZAP (`devsecops/dast/zap/zap.yaml`), k6 (`devsecops/testing/k6/load-test.js`), Newman (`devsecops/testing/newman/`)

## 2. Azure DevOps Pipelines (`azure-devops/`)
- **Infrastructure (`azure-devops/pipelines/infra.yml` + `templates/infra-stages.yml`):**
  1. Trivy IaC scan of the repository runs on matching pushes and pull requests without Azure credentials; protected branches block `HIGH`/`CRITICAL` findings, other branches report warnings.
  2. `terraform fmt`, `validate`, and an optional saved `plan` artifact. TFLint and the cloud-connected plan stage run only when `enableCloudPlanApply` is explicitly enabled.
  3. Optional environment-gated `apply` to `dev`, `staging`, and `prod` (Dual-Dataplane); it is excluded unless explicitly enabled.
- **8 Service Pipelines (`azure-devops/pipelines/<service>.yml` + `templates/app-stages.yml`):**
  - `frontend.yml`, `appointment-service.yml`, `patient-service.yml`, `billing-service.yml`, `pharmacy-service.yml`, `notification-service.yml`, `clinical-records-service.yml`, `staff-service.yml`
  - Validation stages use Semgrep for SAST, Gitleaks for secrets, and Trivy for dependency/IaC and container scans, then publish a CycloneDX SBOM and run Conftest/Cosign gates. Azure ACR push, AKS deployment, post-deployment checks, and rollback stages are conditional on the disabled-by-default `enableCloudDeploy` opt-in.
