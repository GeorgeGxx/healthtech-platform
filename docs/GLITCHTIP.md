# GlitchTip error tracking

## Scope and safety

GlitchTip 7.0.0 is configured as an opt-in local error tracker. It complements Elastic/OTel and must not receive PHI, clinical content, patient identifiers, request bodies, headers, or authentication data. The Sentry-compatible SDK hooks are already initialized in the seven NestJS services and Angular frontend; they remove request/user/context/extra/breadcrumb/message data, redact exception values, disable tracing, and attach only service/environment tags. Keep the DSN blank until the local instance is ready.

Azure is still a gated target. The manual Azure DevOps pipeline now requires the explicit `enableCloudDeploy: true` parameter and the protected `healthtech-<environment>` approval. This does not enable or run cloud deployment. The chart values are pinned to GlitchTip 7.0.0 and chart 9.2.0.

## Docker Compose

The Compose overlay is isolated from the healthcare database, binds only to loopback on port 8091, and uses PostgreSQL 18.7. It explicitly sets an empty `VALKEY_URL`, so GlitchTip uses PostgreSQL for queue/cache and does not depend on the platform Redis service. The password must be URL-safe because it is interpolated into `DATABASE_URL`.

```powershell
$env:GLITCHTIP_DB_PASSWORD = '<URL-safe local password>'
$env:GLITCHTIP_SECRET_KEY = '<generated random secret>'
docker compose -f compose.yaml -f compose.glitchtip.yaml --profile glitchtip up -d glitchtip
```

Open `http://localhost:8091`, create a local admin and project, then set the project's backend DSN as `GLITCHTIP_BACKEND_DSN` and browser DSN as `VITE_GLITCHTIP_DSN` in the ignored local `.env`. Backend SDKs read `SENTRY_DSN`; the Angular runtime config reads `GLITCHTIP_DSN`, which the overlay maps from `VITE_GLITCHTIP_DSN`. Restart the services after changing DSNs. Blank values keep reporting disabled. Use synthetic test events only.

The PostgreSQL 18 data volume is mounted at `/var/lib/postgresql`. This is a new data directory; it does not migrate data from a PostgreSQL 16 volume. Do not remove the volume when stopping the stack. Back up event history before deleting or recreating it.

## Minikube

After deploying HealthTech to Minikube, install GlitchTip and its isolated PostgreSQL 18 database through the unified CLI:

```powershell
.\platform-minikube.ps1 glitchtip -Action install
kubectl port-forward -n glitchtip svc/glitchtip-web 8091:80
```

Create the first user and project at `http://localhost:8091`. Configure both project DSNs in the application namespace; the backend DSN should resolve to `glitchtip-web.glitchtip.svc.cluster.local`, while the browser DSN should use the forwarded `localhost:8091` URL:

```powershell
.\platform-minikube.ps1 glitchtip -Action configure -BackendDsn '<cluster-reachable DSN>' -BrowserDsn '<browser-reachable DSN>'
```

The CLI creates stable random secrets only when absent, keeps them in Kubernetes Secrets, provisions a persistent 2 GiB PostgreSQL volume, and installs the pinned GlitchTip chart. It does not print secret values. Use `-Action status` to inspect the local release. The DSNs remain optional until configured.

Do not use Azure Key Vault, AKS credentials, or Azure deployment steps for local Minikube. For AKS, provision the chart secrets through the approved secret-delivery path and retain the pipeline opt-in and environment approval. Cloud ingress remains disabled and `errors.example.invalid` is only a placeholder.

## Retention and GlitchTip 7 upgrade notes

The current 30-day local retention override uses the supported `GLITCHTIP_RETENTION_DAYS` setting. GlitchTip 7 requires PostgreSQL 15 or newer. Before upgrading existing instances from versions earlier than 6.0.9, migrate through 6.2.6 first; back up the database before the major upgrade. GlitchTip 7 also changed trusted-proxy defaults, so any future reverse-proxy deployment must configure `TRUSTED_PROXIES` for its actual proxy ranges.
