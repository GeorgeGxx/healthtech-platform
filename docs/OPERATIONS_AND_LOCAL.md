# 🚀 Local Operations & Minikube CLI (`healthtech-platform`)

> **Visual Blueprint:** [`docs/Diagrams.drawio`](./Diagrams.drawio) (Tab 4)

## 1. Unified Local CLI (`platform-minikube.ps1`)

Azure is the intended cloud provider, but cloud deployment and Terraform apply are currently disabled. Review [Cloud Deployment Status](./CLOUD_DEPLOYMENT_STATUS.md) before any Azure operation. Do not run `apply` while the opt-in remains disabled.

Local Minikube also installs the Istio mesh, Kiali, and a small ephemeral Prometheus instance for mesh traffic metrics. Kiali and Vault are ClusterIP-only; use the port-forward commands from `platform-minikube.ps1 urls` to access them. The bootstrap synchronizes its generated local app/database credentials into Vault KV v2 at `secret/healthtech/<namespace>`. Vault uses dev mode and ephemeral storage for experimentation only; Azure deployments continue to use the Azure Key Vault integration.
```powershell
# Audit local tooling & run all 6 DevSecOps shift-left gates
./platform-minikube.ps1 tools
./platform-minikube.ps1 security-scan

# Build images into Minikube Docker daemon & deploy Helm chart locally
./platform-minikube.ps1 up -Build

# Verify cluster, run contract/performance/DAST suites, or rollback
./platform-minikube.ps1 doctor
./platform-minikube.ps1 contract
./platform-minikube.ps1 performance
./platform-minikube.ps1 rollback

# Optional Azure plan only after account, backend, and workspace are confirmed; do not apply while cloud rollout is paused.
./platform-minikube.ps1 plan -Platform azure -Environment dev

# Regenerate docs/Diagrams.drawio
./platform-minikube.ps1 sync-diagrams
```

The Minikube bootstrap creates random database and PHI/HMAC secrets once and reuses them across PostgreSQL and the Helm release. Its local PostgreSQL identity matches Compose (`postgres` / `centromedico`); the values are not stored in Git or printed by the CLI.

## 2. Docker Compose Quickstart
```powershell
./platform-minikube.ps1 compose-secrets
docker compose up -d --build
```
The CLI creates the ignored `.env` only when it does not already exist; it keeps existing volume credentials unchanged. Compose services that need a password now fail with a short `required` message if it is missing.
Endpoints: Frontend `:80`, Kong `:8000`, Keycloak `:8080`, Kibana `:5601`, Kafka UI `:8085`.
