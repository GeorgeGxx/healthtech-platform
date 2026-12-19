#!/usr/bin/env pwsh
#Requires -Version 7.0
# ==============================================================================
# HealthTech Platform - Minikube & Azure Cloud DevSecOps Orchestrator
# Local Minikube parity + Azure AKS Terraform/Helm/DevSecOps CLI
# ==============================================================================
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet(
        "up", "bootstrap", "start", "resume", "down", "stop", "destroy", "build",
        "test", "doctor", "verify", "status", "security-scan", "policy",
        "dast", "contract", "performance", "plan", "apply", "rollback", "unlock",
        "urls", "glitchtip", "compose-secrets", "sonar", "diagrams", "sync-diagrams", "tools", "help"
    )]
    [string]$Command = "help",

    [ValidateSet("minikube", "azure")]
    [string]$Platform = "minikube",

    [ValidateSet("dev", "minikube", "staging", "prod")]
    [string]$Environment = "dev",

    [string]$Service = "all",
    [string]$ImageTag = "1.0.0",
    [switch]$Build = $false,
    [switch]$Fast = $false,
    [switch]$SkipScans = $false,
    [switch]$AutoApprove = $false,
    [switch]$SkipCosignVerify = $false,
    [string]$LockId = "",
    [string]$TargetUrl = "http://127.0.0.1:8000",
    [ValidateSet("install", "configure", "status", "secrets", "mcp", "integrate")]
    [string]$Action = "install",
    [string]$BackendDsn = "",
    [string]$BrowserDsn = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root          = $PSScriptRoot
$helmChartDir  = Join-Path $root "k8s\helm"
$minikubeDir   = Join-Path $root "k8s\minikube"
$tfAzureDir    = Join-Path $root "terraform\environments\azure"
$scriptsDir    = Join-Path $root "scripts"
$devsecopsDir  = Join-Path $root "devsecops"
$helmRelease   = "healthtech"
$targetNs      = switch ($Environment) {
    "minikube" { "dev" }
    "prod"     { "production" }
    default    { $Environment }
}
$targetCloudEnv = if ($Environment -eq "minikube") { "dev" } else { $Environment }

$HealthTechServices = @(
    @{ Name = "appointment-service";      Port = 3001; Health = "/api/appointments/health/liveness" },
    @{ Name = "patient-service";          Port = 3002; Health = "/api/patients/health/liveness" },
    @{ Name = "billing-service";          Port = 3003; Health = "/api/billing/health/liveness" },
    @{ Name = "pharmacy-service";         Port = 3004; Health = "/api/pharmacy/health/liveness" },
    @{ Name = "notification-service";     Port = 3005; Health = "/api/notifications/health/liveness" },
    @{ Name = "clinical-records-service"; Port = 3006; Health = "/api/health/liveness" },
    @{ Name = "staff-service";            Port = 3007; Health = "/api/doctors/health/liveness" },
    @{ Name = "frontend";                 Port = 80;   Health = "/" }
)

function Show-Banner {
    param([string]$Title)
    Write-Host ""
    Write-Host ("=" * 78) -ForegroundColor Cyan
    Write-Host "  $Title" -ForegroundColor White
    Write-Host ("=" * 78) -ForegroundColor Cyan
}

function Show-Success { param([string]$Msg) Write-Host "  [OK] $Msg" -ForegroundColor Green }
function Show-Warn    { param([string]$Msg) Write-Host "  [WARN] $Msg" -ForegroundColor Yellow }
function Show-Info    { param([string]$Msg) Write-Host "  [INFO] $Msg" -ForegroundColor Cyan }

function Get-KubernetesSecretValue {
    param([string]$Name, [string]$Key, [string]$Namespace)
    $encoded = & kubectl get secret $Name -n $Namespace -o "jsonpath={.data.$Key}" 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $encoded) { return $null }
    return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$encoded))
}

function Set-KubernetesSecret {
    param([string]$Name, [string]$Namespace, [hashtable]$Data, [switch]$HelmManaged)
    $metadata = @{ name = $Name; namespace = $Namespace }
    if ($HelmManaged) {
        $metadata.labels = @{ "app.kubernetes.io/managed-by" = "Helm" }
        $metadata.annotations = @{
            "meta.helm.sh/release-name" = $helmRelease
            "meta.helm.sh/release-namespace" = $Namespace
        }
    }
    $manifest = [ordered]@{
        apiVersion = "v1"; kind = "Secret"
        metadata = $metadata
        type = "Opaque"; stringData = $Data
    } | ConvertTo-Json -Depth 8 -Compress
    $manifest | & kubectl apply -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not apply Kubernetes Secret '$Name' in '$Namespace'." }
}

function New-SecureCredential {
    param([int]$ByteCount = 48)
    $bytes = [byte[]]::new($ByteCount)
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return [Convert]::ToBase64String($bytes).TrimEnd("=").Replace("+", "-").Replace("/", "_")
}

function Ensure-HealthTechMinikubeSecrets {
    param([string]$Namespace)
    $dbPassword = Get-KubernetesSecretValue -Name "healthtech-db-credentials" -Key "POSTGRES_PASSWORD" -Namespace $Namespace
    $appDbPassword = Get-KubernetesSecretValue -Name "healthtech-app-secrets" -Key "DB_PASSWORD" -Namespace $Namespace
    if ($appDbPassword -in @("change-me-in-vault", "healthtech_dev_only")) { $appDbPassword = $null }
    if ($dbPassword -and $appDbPassword -and $dbPassword -cne $appDbPassword) {
        throw "PostgreSQL and application secrets differ in namespace '$Namespace'; refusing to silently break database access."
    }
    if (-not $dbPassword) { $dbPassword = if ($appDbPassword) { $appDbPassword } else { New-SecureCredential -ByteCount 36 } }
    Set-KubernetesSecret -Name "healthtech-db-credentials" -Namespace $Namespace -Data @{ POSTGRES_PASSWORD = $dbPassword }

    $phiKey = Get-KubernetesSecretValue -Name "healthtech-app-secrets" -Key "PHI_ENCRYPTION_KEY" -Namespace $Namespace
    $hmacSecret = Get-KubernetesSecretValue -Name "healthtech-app-secrets" -Key "PRESCRIPTION_HMAC_SECRET" -Namespace $Namespace
    if ($phiKey -in @("change-me-32-byte-phi-key", "")) { $phiKey = $null }
    if ($hmacSecret -in @("change-me-hmac-secret", "")) { $hmacSecret = $null }
    if (-not $phiKey) { $phiKey = New-SecureCredential -ByteCount 48 }
    if (-not $hmacSecret) { $hmacSecret = New-SecureCredential -ByteCount 48 }
    Set-KubernetesSecret -Name "healthtech-app-secrets" -Namespace $Namespace -HelmManaged -Data @{
        DB_PASSWORD = $dbPassword
        PHI_ENCRYPTION_KEY = $phiKey
        PRESCRIPTION_HMAC_SECRET = $hmacSecret
    }
    Show-Success "Local database and application secrets are present in namespace '$Namespace'."
}

function Ensure-HealthTechVault {
    $vaultManifest = Join-Path $minikubeDir "infra\vault.yaml"
    & kubectl apply -f $vaultManifest | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not create the local Vault namespace." }

    $token = Get-KubernetesSecretValue -Name "healthtech-vault-token" -Key "token" -Namespace "vault"
    if (-not $token) { $token = New-SecureCredential -ByteCount 36 }
    Set-KubernetesSecret -Name "healthtech-vault-token" -Namespace "vault" -Data @{ token = $token }
    & kubectl apply -f $vaultManifest | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not deploy local HashiCorp Vault." }
    & kubectl wait -n vault --for=condition=available deployment/vault --timeout=180s | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Local Vault did not become ready." }
    Show-Success "Local HashiCorp Vault is ready (ephemeral Minikube storage; not an Azure production secret store)."
}

function Sync-HealthTechSecretsToVault {
    param([Parameter(Mandatory = $true)][string]$Namespace)

    $token = Get-KubernetesSecretValue -Name "healthtech-vault-token" -Key "token" -Namespace "vault"
    if (-not $token) { throw "The local Vault token Secret is missing." }
    $dbSecret = (& kubectl get secret healthtech-db-credentials -n $Namespace -o json 2>$null | ConvertFrom-Json)
    $appSecret = (& kubectl get secret healthtech-app-secrets -n $Namespace -o json 2>$null | ConvertFrom-Json)
    if ($LASTEXITCODE -ne 0 -or -not $dbSecret -or -not $appSecret) { throw "Could not read generated HealthTech Kubernetes secrets for Vault synchronization." }
    $secretData = @{}
    foreach ($item in @(@{ Secret = $dbSecret; Prefix = "DB_" }, @{ Secret = $appSecret; Prefix = "" })) {
        foreach ($key in $item.Secret.data.PSObject.Properties.Name) {
            $decoded = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$item.Secret.data.$key))
            $secretData["$($item.Prefix)$key"] = $decoded
        }
    }

    $forward = Start-Process -FilePath "kubectl" -ArgumentList @("port-forward", "-n", "vault", "svc/vault", "18200:8200") -WindowStyle Hidden -PassThru
    try {
        $ready = $false
        for ($attempt = 0; $attempt -lt 30; $attempt++) {
            if ($forward.HasExited) { throw "Could not start the local Vault port-forward." }
            try { Invoke-RestMethod -Uri "http://127.0.0.1:18200/v1/sys/health" -TimeoutSec 2 | Out-Null; $ready = $true; break } catch { Start-Sleep -Milliseconds 300 }
        }
        if (-not $ready) { throw "Local Vault did not respond through port-forward." }
        $headers = @{ "X-Vault-Token" = $token }
        try { Invoke-RestMethod -Method Get -Uri "http://127.0.0.1:18200/v1/sys/mounts/secret" -Headers $headers -TimeoutSec 5 | Out-Null }
        catch {
            $mountBody = @{ type = "kv"; options = @{ version = "2" } } | ConvertTo-Json -Compress
            Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:18200/v1/sys/mounts/secret" -Headers $headers -ContentType "application/json" -Body $mountBody -TimeoutSec 5 | Out-Null
        }
        $body = @{ data = $secretData } | ConvertTo-Json -Depth 8 -Compress
        Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:18200/v1/secret/data/healthtech/$Namespace" -Headers $headers -ContentType "application/json" -Body $body -TimeoutSec 10 | Out-Null
        Show-Success "HealthTech local application and database secrets synchronized to Vault KV v2 without printing values."
    } finally {
        if ($forward -and -not $forward.HasExited) { Stop-Process -Id $forward.Id -Force -ErrorAction SilentlyContinue }
    }
}

function Initialize-ComposeSecrets {
    $envFile = Join-Path $root ".env"
    if (Test-Path -LiteralPath $envFile) {
        throw "'$envFile' already exists. It was left untouched to avoid breaking credentials stored in local data volumes; review and rotate it deliberately if needed."
    }
    $postgresPassword = New-SecureCredential -ByteCount 36
    $redisPassword = New-SecureCredential -ByteCount 36
    $keycloakPassword = New-SecureCredential -ByteCount 36
    $lines = @(
        "POSTGRES_PASSWORD=$postgresPassword",
        "REDIS_PASSWORD=$redisPassword",
        "KEYCLOAK_ADMIN=admin",
        "KEYCLOAK_ADMIN_PASSWORD=$keycloakPassword"
    )
    Set-Content -LiteralPath $envFile -Value $lines -Encoding utf8NoBOM
    Show-Success "Created ignored .env with random local Compose credentials; values were not printed."
}

function Get-ToolInventory {
    $tools = @(
        @{ Name = "docker";    Purpose = "Container runtime & build" },
        @{ Name = "minikube";  Purpose = "Local Kubernetes cluster" },
        @{ Name = "kubectl";   Purpose = "Kubernetes CLI" },
        @{ Name = "helm";      Purpose = "Helm 4 chart deployments" },
        @{ Name = "terraform"; Purpose = "Azure IaC provisioning" },
        @{ Name = "az";        Purpose = "Azure CLI (AKS/ACR/KeyVault)" },
        @{ Name = "tflint";    Purpose = "Terraform linter" },
        @{ Name = "gitleaks";  Purpose = "SAST secret detection" },
        @{ Name = "semgrep";   Purpose = "SAST code rules" },
        @{ Name = "trivy";     Purpose = "Vuln, IaC & SBOM scanner" },
        @{ Name = "conftest";  Purpose = "OPA Rego policy gate" },
        @{ Name = "cosign";    Purpose = "Supply-chain signature verify" },
        @{ Name = "k6";        Purpose = "SLO load testing" },
        @{ Name = "newman";    Purpose = "API contract testing" },
        @{ Name = "python";    Purpose = "Draw.io & helper scripts" },
        @{ Name = "node";      Purpose = "NestJS / Angular runtime" }
    )
    foreach ($t in $tools) {
        $found = [bool](Get-Command $t.Name -ErrorAction SilentlyContinue)
        $status = if ($found) { "INSTALLED" } else { "MISSING" }
        $color  = if ($found) { "Green" } else { "Yellow" }
        Write-Host ("  {0,-12} [{1,-9}] - {2}" -f $t.Name, $status, $t.Purpose) -ForegroundColor $color
    }
}

function New-GitleaksScanSource {
    $scanSource = Join-Path ([System.IO.Path]::GetTempPath()) ("healthtech-gitleaks-{0}" -f [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $scanSource -Force | Out-Null
    $files = & git -C $root ls-files --cached --others --exclude-standard 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $files) {
        throw "Could not enumerate git files for Gitleaks scan."
    }
    foreach ($rel in $files) {
        $src = Join-Path $root $rel
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            $dst = Join-Path $scanSource $rel
            $dstDir = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $dstDir)) {
                New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
            }
            Copy-Item -LiteralPath $src -Destination $dst -Force
        }
    }
    return $scanSource
}

function Invoke-DevSecOpsGates {
    param([switch]$IncludeRenderedPolicy = $true)
    Show-Banner "HealthTech DevSecOps Shift-Left Security Gates (devsecops/)"

    $gitleaksConfig = Join-Path $devsecopsDir "sast\gitleaks\.gitleaks.toml"
    $semgrepConfig  = Join-Path $devsecopsDir "sast\semgrep\semgrep-rules.yaml"
    $tflintConfig   = Join-Path $devsecopsDir "iac\tflint\.tflint.hcl"
    $trivyConfig    = Join-Path $devsecopsDir "compliance\trivy\trivy.yaml"
    $trivyIgnore    = Join-Path $devsecopsDir "compliance\trivy\.trivyignore"
    $conftestPolicy = Join-Path $devsecopsDir "policies\conftest"
    $cosignPub      = Join-Path $devsecopsDir "supply-chain\cosign\cosign.pub"
    $cosignManifest = Join-Path $devsecopsDir "supply-chain\cosign\supply-chain-manifest.json"
    $cosignBundle   = Join-Path $devsecopsDir "supply-chain\cosign\supply-chain-manifest.sigstore.json"

    # 1. Gitleaks
    if (Get-Command gitleaks -ErrorAction SilentlyContinue) {
        Show-Info "[1/6] Running Gitleaks secret scan..."
        $src = New-GitleaksScanSource
        try {
            & gitleaks detect --source $src --config $gitleaksConfig --no-git --redact=100 --no-banner
            if ($LASTEXITCODE -ne 0) { throw "Gitleaks detected secrets." }
            Show-Success "Gitleaks: 0 secret leaks."
        } finally {
            Remove-Item -LiteralPath $src -Recurse -Force -ErrorAction SilentlyContinue
        }
    } else { Show-Warn "[1/6] gitleaks not installed; skipping." }

    # 2. Semgrep
    if (Get-Command semgrep -ErrorAction SilentlyContinue) {
        Show-Info "[2/6] Running Semgrep SAST..."
        & semgrep scan --config $semgrepConfig --config p/security-audit --severity ERROR --error $root
        if ($LASTEXITCODE -ne 0) { throw "Semgrep reported ERROR findings." }
        Show-Success "Semgrep: clean."
    } else { Show-Warn "[2/6] semgrep not installed; skipping." }

    # 3. TFLint
    if (Get-Command tflint -ErrorAction SilentlyContinue) {
        Show-Info "[3/6] Running TFLint on terraform/environments/azure..."
        & tflint --init --config=$tflintConfig --chdir=$tfAzureDir | Out-Null
        & tflint --config=$tflintConfig --chdir=$tfAzureDir
        if ($LASTEXITCODE -ne 0) { throw "TFLint failed." }
        Show-Success "TFLint: clean."
    } else { Show-Warn "[3/6] tflint not installed; skipping." }

    # 4. Trivy IaC / Config
    if (Get-Command trivy -ErrorAction SilentlyContinue) {
        Show-Info "[4/6] Running Trivy IaC & misconfiguration scan..."
        & trivy config --config $trivyConfig --ignorefile $trivyIgnore --severity HIGH,CRITICAL --exit-code 0 $root
        if ($LASTEXITCODE -ne 0) { throw "Trivy config scan failed." }
        Write-Host "Trivy IaC scan completed; review any findings above." -ForegroundColor Gray
        & trivy fs --config $trivyConfig --ignorefile $trivyIgnore --scanners vuln --include-dev-deps --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 $root
        if ($LASTEXITCODE -ne 0) { throw "Trivy found fixable HIGH/CRITICAL dependency vulnerabilities." }
        Show-Success "Trivy dependency scan: no fixable HIGH/CRITICAL findings."
    } else { Show-Warn "[4/6] trivy not installed; skipping." }

    # 5. OPA Conftest on rendered Helm chart
    if ($IncludeRenderedPolicy -and (Get-Command helm -ErrorAction SilentlyContinue) -and (Get-Command conftest -ErrorAction SilentlyContinue)) {
        Show-Info "[5/6] Rendering Helm chart and running OPA Conftest..."
        $tmpYaml = Join-Path ([System.IO.Path]::GetTempPath()) "healthtech-rendered.yaml"
        & helm template $helmRelease $helmChartDir --namespace $targetNs | Set-Content -Path $tmpYaml -Encoding UTF8
        try {
            & conftest test $tmpYaml --policy $conftestPolicy
            if ($LASTEXITCODE -ne 0) { throw "Conftest policy gate failed." }
            Show-Success "OPA Conftest: all Kubernetes manifests compliant."
        } finally {
            Remove-Item -LiteralPath $tmpYaml -Force -ErrorAction SilentlyContinue
        }
    } else { Show-Warn "[5/6] helm or conftest missing; skipping policy gate." }

    # 6. Cosign supply-chain manifest verification
    if (-not $SkipCosignVerify -and (Get-Command cosign -ErrorAction SilentlyContinue)) {
        Show-Info "[6/6] Verifying Cosign supply-chain manifest..."
        & cosign verify-blob --key $cosignPub --bundle $cosignBundle --insecure-ignore-tlog=true $cosignManifest
        if ($LASTEXITCODE -ne 0) { throw "Cosign manifest verification failed." }
        Show-Success "Cosign: supply-chain manifest verified."
    } else { Show-Warn "[6/6] cosign skipped or not installed." }
}

function Invoke-ServiceBuild {
    param([string]$TargetService = $Service)
    Show-Banner "Building HealthTech Container Images ($TargetService)"
    $targets = if ($TargetService -eq "all") { $HealthTechServices } else { @($HealthTechServices | Where-Object { $_.Name -eq $TargetService }) }
    if ($targets.Count -eq 0) { throw "Unknown service '$TargetService'." }

    foreach ($svc in $targets) {
        $svcDir = Join-Path $root $svc.Name
        $tag = "georgegxx/$($svc.Name):$ImageTag"
        Show-Info "Building $tag..."
        & docker build -t $tag -f (Join-Path $svcDir "Dockerfile") $svcDir
        if ($LASTEXITCODE -ne 0) { throw "Docker build failed for $($svc.Name)." }
        Show-Success "Built $tag"
    }
}

function Sync-PlatformImagesIntoMinikube {
    param([switch]$ForceBuild)

    $isMinikubeActive = (Get-Command minikube -ErrorAction SilentlyContinue) -and ((& minikube status --format='{{.Host}}' 2>$null) -eq 'Running')
    if (-not $isMinikubeActive) { return }

    $minikubeImagesRaw = @(& minikube image ls 2>$null)
    $targets = if ($Service -eq "all") { $HealthTechServices } else { @($HealthTechServices | Where-Object { $_.Name -eq $Service }) }

    if ($ForceBuild) {
        Invoke-ServiceBuild -TargetService $Service
    } else {
        foreach ($svc in $targets) {
            $expectedImg = "georgegxx/$($svc.Name):$ImageTag"
            $hasLocal = & docker images -q $expectedImg 2>$null
            $inMinikube = @($minikubeImagesRaw | Where-Object { $_ -match [regex]::Escape($expectedImg) }).Count -gt 0
            if (-not $hasLocal -and -not $inMinikube) {
                Show-Warn "Image '$expectedImg' missing in Minikube & local Docker; building automatically..."
                Invoke-ServiceBuild -TargetService $svc.Name
            }
        }
    }

    Show-Info "Synchronizing local Docker images into Minikube containerd store..."
    $loadCacheRoot = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "healthtech-platform\minikube-load-cache" } else { $null }
    if ($loadCacheRoot) { New-Item -ItemType Directory -Path $loadCacheRoot -Force | Out-Null }

    foreach ($svc in $targets) {
        $expectedImg = "georgegxx/$($svc.Name):$ImageTag"
        $localImgId = (& docker image inspect --format '{{.Id}}' $expectedImg 2>$null | Select-Object -First 1)
        if (-not $localImgId) { continue }
        $localImgId = $localImgId.Trim()
        $inMinikube = @($minikubeImagesRaw | Where-Object { $_ -match [regex]::Escape($expectedImg) }).Count -gt 0
        $cacheFile = if ($loadCacheRoot) { Join-Path $loadCacheRoot ("$($svc.Name)-$ImageTag.id" -replace '[^a-zA-Z0-9_.-]', '_') } else { $null }
        $cachedId = if ($cacheFile -and (Test-Path -LiteralPath $cacheFile -PathType Leaf)) { (Get-Content -LiteralPath $cacheFile -Raw).Trim() } else { "" }

        if (-not $ForceBuild -and $inMinikube -and $cachedId -eq $localImgId) {
            continue
        }

        & minikube image load $expectedImg --overwrite 2>$null
        if ($LASTEXITCODE -eq 0 -and $cacheFile) {
            Set-Content -LiteralPath $cacheFile -Value $localImgId -NoNewline
        }
    }
}

function Invoke-ServiceTests {
    Show-Banner "Running HealthTech Unit Tests & Builds"
    $targets = if ($Service -eq "all") { $HealthTechServices } else { @($HealthTechServices | Where-Object { $_.Name -eq $Service }) }
    foreach ($svc in $targets) {
        $svcDir = Join-Path $root $svc.Name
        Show-Info "Testing $($svc.Name)..."
        Push-Location $svcDir
        try {
            if (-not (Test-Path "node_modules")) { & npm ci --no-audit }
            & npm run build
            if ($LASTEXITCODE -ne 0) { throw "Build failed for $($svc.Name)." }
            if ($svc.Name -ne "frontend") {
                & npm test -- --passWithNoTests
                if ($LASTEXITCODE -ne 0) { throw "Tests failed for $($svc.Name)." }
            }
            Show-Success "$($svc.Name) passed."
        } finally {
            Pop-Location
        }
    }
}

function Invoke-AzureTerraform {
    param([Parameter(Mandatory = $true)][ValidateSet("plan", "apply", "destroy", "unlock", "status")][string]$Action)
    Show-Banner "Azure Cloud Terraform ($Action - $targetCloudEnv)"
    if (-not (Get-Command terraform -ErrorAction SilentlyContinue)) { throw "terraform CLI not found." }
    Push-Location $tfAzureDir
    try {
        & terraform fmt -check -recursive
        if ($LASTEXITCODE -ne 0) { throw "terraform fmt check failed." }
        switch ($Action) {
            "plan" {
                & terraform init -backend=false -input=false
                & terraform workspace select $targetCloudEnv 2>$null
                if ($LASTEXITCODE -ne 0) { & terraform workspace new $targetCloudEnv }
                & terraform validate -no-color
                $varFile = "$targetCloudEnv/terraform.tfvars"
                $argsList = @("plan", "-no-color")
                if (Test-Path $varFile) { $argsList += "-var-file=$varFile" }
                & terraform @argsList
            }
            "apply" {
                & terraform init -input=false
                & terraform workspace select $targetCloudEnv 2>$null
                if ($LASTEXITCODE -ne 0) { & terraform workspace new $targetCloudEnv }
                $varFile = "$targetCloudEnv/terraform.tfvars"
                $argsList = @("apply", "-no-color")
                if (Test-Path $varFile) { $argsList += "-var-file=$varFile" }
                if ($AutoApprove) { $argsList += "-auto-approve" }
                & terraform @argsList
            }
            "destroy" {
                & terraform workspace select $targetCloudEnv
                $varFile = "$targetCloudEnv/terraform.tfvars"
                $argsList = @("destroy", "-no-color")
                if (Test-Path $varFile) { $argsList += "-var-file=$varFile" }
                if ($AutoApprove) { $argsList += "-auto-approve" }
                & terraform @argsList
            }
            "unlock" {
                if (-not $LockId) { throw "Pass -LockId <id> to unlock Terraform state." }
                & terraform force-unlock -force $LockId
            }
            "status" {
                & terraform workspace list
            }
        }
        if ($LASTEXITCODE -ne 0) { throw "Terraform $Action failed." }
    } finally {
        Pop-Location
    }
}

function Show-Help {
    Show-Banner "HealthTech Platform CLI (platform-minikube.ps1)"
    Write-Host @"
  Local Minikube Commands:
    up | bootstrap       Start Minikube, run DevSecOps gates (unless -SkipScans), deploy Helm chart
    start | resume       Start stopped Minikube cluster
    down | stop          Stop Minikube cluster (preserves state)
    destroy              Delete Minikube cluster
    build                Build Docker images into Minikube daemon (-Service all|<name>)
    test                 Run NestJS/Angular builds & unit tests
    doctor | verify      Check Minikube, namespaces, pods, and Helm release health
    status               Show Kubernetes pods, services, and Helm releases
    rollback             Rollback Helm release on Minikube
    urls                 Print local service & Kong/Keycloak/Kibana endpoints
    glitchtip            Manage local GlitchTip (-Action install|configure|status)
      install            Provision PostgreSQL 18, local secrets, and GlitchTip 7.0.0 on Minikube
      configure          Store -BackendDsn and -BrowserDsn in the application namespace Secret

  DevSecOps & Testing Commands (devsecops/):
    security-scan        Run Gitleaks, Semgrep, TFLint, Trivy, OPA Conftest, Cosign
    sonar                Run local secret scan (default), MCP (-Action mcp), or Codex setup (-Action integrate)
    policy               Run OPA Conftest against rendered Helm manifests
    dast                 Run OWASP ZAP DAST baseline against -TargetUrl
    contract             Run Newman API contract suite
    performance          Run k6 load test against -TargetUrl
    tools                Audit installed local DevSecOps & cloud CLI tools

  Azure Cloud (Terraform) Commands (-Platform azure -Environment dev|staging|prod):
    plan | apply         Validate, plan, or apply Azure AKS/ACR/Postgres/KeyVault Terraform
    unlock               Force-unlock Azure Blob state (-LockId <id>)
    diagrams             Open/validate docs/Diagrams.drawio
    sync-diagrams        Regenerate docs/Diagrams.drawio via scripts/generate_drawio.py
"@
}

function Invoke-GlitchTip {
    if ($Platform -ne "minikube") { throw "GlitchTip local actions are available only with -Platform minikube." }
    $namespace = "glitchtip"
    $applicationNamespace = $targetNs

    if ($Action -eq "status") {
        & helm status glitchtip -n $namespace
        & kubectl get statefulset,pods,svc,pvc -n $namespace
        return
    }

    if ($Action -eq "configure") {
        if ([string]::IsNullOrWhiteSpace($BackendDsn) -or [string]::IsNullOrWhiteSpace($BrowserDsn)) {
            throw "Provide both -BackendDsn and -BrowserDsn from the GlitchTip project settings."
        }
        & kubectl get namespace $applicationNamespace 1>$null 2>$null
        if ($LASTEXITCODE -ne 0) { throw "Application namespace '$applicationNamespace' does not exist. Deploy the application first." }
        Set-KubernetesSecret -Name "glitchtip-client-dsn" -Namespace $applicationNamespace -Data @{
            SENTRY_DSN = $BackendDsn
            GLITCHTIP_DSN = $BrowserDsn
        }
        & kubectl rollout restart deployment -n $applicationNamespace
        if ($LASTEXITCODE -ne 0) { throw "Could not restart workloads in '$applicationNamespace'." }
        Show-Success "GlitchTip DSNs stored in namespace '$applicationNamespace'; workloads restarted."
        return
    }

    foreach ($tool in @("kubectl", "helm")) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Required CLI '$tool' was not found in PATH." }
    }
    & kubectl create namespace $namespace --dry-run=client -o yaml | & kubectl apply -f - | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not ensure namespace '$namespace'." }

    $djangoKey = Get-KubernetesSecretValue -Name "glitchtip-django-secret" -Key "SECRET_KEY" -Namespace $namespace
    if (-not $djangoKey) {
        $djangoKey = New-SecureCredential -ByteCount 64
        Set-KubernetesSecret -Name "glitchtip-django-secret" -Namespace $namespace -Data @{ SECRET_KEY = $djangoKey }
    }
    $databasePassword = Get-KubernetesSecretValue -Name "glitchtip-postgres-auth" -Key "POSTGRES_PASSWORD" -Namespace $namespace
    if (-not $databasePassword) {
        $databasePassword = New-SecureCredential -ByteCount 36
        Set-KubernetesSecret -Name "glitchtip-postgres-auth" -Namespace $namespace -Data @{ POSTGRES_PASSWORD = $databasePassword }
    }
    $databaseUrl = "postgresql://glitchtip:$databasePassword@glitchtip-db.glitchtip.svc.cluster.local:5432/glitchtip"
    Set-KubernetesSecret -Name "glitchtip-database-url" -Namespace $namespace -Data @{ DATABASE_URL = $databaseUrl }

    & kubectl apply -f (Join-Path $minikubeDir "infra\glitchtip-postgres.yaml")
    if ($LASTEXITCODE -ne 0) { throw "Could not apply local GlitchTip PostgreSQL resources." }
    & kubectl rollout status statefulset/glitchtip-db -n $namespace --timeout=180s
    if ($LASTEXITCODE -ne 0) { throw "GlitchTip PostgreSQL did not become ready." }
    & helm repo add glitchtip https://gitlab.com/api/v4/projects/16325141/packages/helm/stable --force-update
    if ($LASTEXITCODE -ne 0) { throw "Could not configure the official GlitchTip Helm repository." }
    & helm repo update glitchtip
    if ($LASTEXITCODE -ne 0) { throw "Could not update the GlitchTip Helm repository." }
    & helm upgrade --install glitchtip glitchtip/glitchtip --version 9.2.0 --namespace $namespace --values (Join-Path $root "k8s\helm\glitchtip\values-minikube.yaml") --wait --timeout 10m
    if ($LASTEXITCODE -ne 0) { throw "GlitchTip Helm deployment failed." }
    Show-Success "GlitchTip is ready. Port-forward with: kubectl port-forward -n glitchtip svc/glitchtip-web 8091:80"
    Write-Host "Create the first user/project, then configure DSNs with -Command glitchtip -Action configure -BackendDsn <dsn> -BrowserDsn <dsn>."
}

function Invoke-SonarCli {
    $sonarAction = if ($Action -in @("", "install")) { "secrets" } else { $Action }
    if (-not (Get-Command sonar -ErrorAction SilentlyContinue)) {
        throw "SonarQube CLI is not installed or is not on PATH. Install it and authenticate with 'sonar auth login'."
    }
    switch ($sonarAction) {
        "secrets" {
            & sonar analyze secrets $root
            if ($LASTEXITCODE -ne 0) { throw "SonarQube CLI secret scan failed with exit code $LASTEXITCODE." }
        }
        "mcp" {
            Push-Location $root
            try {
                & sonar run mcp --read-only
                if ($LASTEXITCODE -ne 0) { throw "SonarQube MCP server exited with code $LASTEXITCODE." }
            } finally { Pop-Location }
        }
        "integrate" {
            Write-Host "This action updates the current user's Codex MCP configuration." -ForegroundColor Yellow
            & sonar integrate codex --non-interactive
            if ($LASTEXITCODE -ne 0) { throw "SonarQube Codex MCP integration failed with exit code $LASTEXITCODE." }
        }
        default { throw "Select -Action secrets|mcp|integrate for SonarQube." }
    }
}

switch ($Command) {
    "glitchtip"     { Invoke-GlitchTip }
    "compose-secrets" { Initialize-ComposeSecrets }
    "help"          { Show-Help }
    "tools"         { Show-Banner "Tooling Inventory"; Get-ToolInventory }
    "security-scan" { Invoke-DevSecOpsGates -IncludeRenderedPolicy:$true }
    "sonar"         { Invoke-SonarCli }
    "policy"        {
        $tmpYaml = Join-Path ([System.IO.Path]::GetTempPath()) "healthtech-rendered.yaml"
        & helm template $helmRelease $helmChartDir --namespace $targetNs | Set-Content -Path $tmpYaml -Encoding UTF8
        & conftest test $tmpYaml --policy (Join-Path $devsecopsDir "policies\conftest")
        Remove-Item -LiteralPath $tmpYaml -Force -ErrorAction SilentlyContinue
    }
    "build"         { Invoke-ServiceBuild }
    "test"          { Invoke-ServiceTests }
    "dast"          {
        $zapCfg = Join-Path $devsecopsDir "dast\zap\zap.yaml"
        & docker run --rm --network host -v "${devsecopsDir}\dast\zap:/zap/wrk" ghcr.io/zaproxy/zaproxy:stable zap.sh -cmd -autorun /zap/wrk/zap.yaml
    }
    "contract"      {
        $col = Join-Path $devsecopsDir "testing\newman\microservices.postman_collection.json"
        & newman run $col --env-var "baseUrl=$TargetUrl"
    }
    "performance"   {
        $k6Script = Join-Path $devsecopsDir "testing\k6\load-test.js"
        & k6 run -e BASE_URL=$TargetUrl $k6Script
    }
    { $_ -in @("up", "bootstrap") } {
        Show-Banner "HealthTech Minikube Bootstrap ($targetNs)"
        if (-not $SkipScans) { Invoke-DevSecOpsGates -IncludeRenderedPolicy:$true }
        & minikube status 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) {
            & minikube start --cpus=4 --memory=8192 --kubernetes-version=v1.37.0
            if ($LASTEXITCODE -ne 0) { throw "Failed to start Minikube." }
        }
        & kubectl apply -f (Join-Path $minikubeDir "infra\namespaces.yaml")
        Ensure-HealthTechVault
        Ensure-HealthTechMinikubeSecrets -Namespace $targetNs
        Sync-HealthTechSecretsToVault -Namespace $targetNs
        & kubectl apply -n $targetNs -f (Join-Path $minikubeDir "infra\data-stack.yaml")
        $istioOverlayDir = Join-Path $root "k8s\istio\overlays\minikube"
        if (Get-Command istioctl -ErrorAction SilentlyContinue) {
            Show-Info "Installing/updating Istio Service Mesh (Minikube overlay)..."
            & istioctl install -y -f (Join-Path $istioOverlayDir "istio-operator.yaml")
            if ($LASTEXITCODE -eq 0) {
                & kubectl apply -n $targetNs -k $istioOverlayDir
                if ($LASTEXITCODE -ne 0) { throw "Could not apply the HealthTech Istio policies." }
                & kubectl apply -f (Join-Path $minikubeDir "infra\istio-prometheus.yaml")
                if ($LASTEXITCODE -ne 0) { throw "Could not deploy the Istio metrics collector for Kiali." }
                & kubectl apply -f (Join-Path $minikubeDir "infra\kiali.yaml")
                if ($LASTEXITCODE -ne 0) { throw "Could not deploy Kiali." }
                & kubectl wait -n observability --for=condition=available deployment/prometheus deployment/kiali --timeout=180s | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "Prometheus or Kiali did not become ready." }
                Show-Success "Istio and Kiali are ready; Kiali is exposed only through kubectl port-forward."
            } else {
                throw "istioctl could not install the required Minikube mesh."
            }
        } else {
            throw "istioctl is required to bootstrap the configured HealthTech Minikube Istio mesh."
        }
        Sync-PlatformImagesIntoMinikube -ForceBuild:$Build
        & helm upgrade --install $helmRelease $helmChartDir --namespace $targetNs --create-namespace --values (Join-Path $helmChartDir "values-$targetCloudEnv.yaml") --wait --timeout 5m
        if ($LASTEXITCODE -ne 0) { throw "Helm deployment failed." }
        Show-Success "HealthTech Platform deployed to Minikube namespace '$targetNs'."
    }
    { $_ -in @("start", "resume") } { & minikube start }
    { $_ -in @("down", "stop") }    { & minikube stop }
    "destroy"       { & minikube delete }
    "rollback"      {
        if ($Platform -eq "azure") {
            throw "Azure AKS rollback is owned by Azure DevOps (azure-devops/templates/steps/helm-rollback.yml)."
        }
        & helm rollback $helmRelease --namespace $targetNs --wait --timeout 5m
    }
    { $_ -in @("doctor", "verify", "status") } {
        if ($Platform -eq "azure") {
            Invoke-AzureTerraform -Action status
        } else {
            Show-Banner "Minikube Health & Status ($targetNs)"
            & minikube status
            & helm status $helmRelease --namespace $targetNs
            & kubectl get pods,svc -n $targetNs
        }
    }
    "plan"          { Invoke-AzureTerraform -Action plan }
    "apply"         { Invoke-AzureTerraform -Action apply }
    "unlock"        { Invoke-AzureTerraform -Action unlock }
    "urls"          {
        Show-Banner "HealthTech Local Endpoints"
        Write-Host "  Frontend SPA (Angular) : http://127.0.0.1:80" -ForegroundColor Green
        Write-Host "  Kong API Gateway       : http://127.0.0.1:8000 (Admin: :8001)" -ForegroundColor Green
        Write-Host "  Keycloak IAM           : http://127.0.0.1:8080 (realm: healthtech-realm)" -ForegroundColor Green
        Write-Host "  Vault (local only)     : kubectl port-forward -n vault svc/vault 8200:8200" -ForegroundColor Green
        Write-Host "  Kiali (mesh graph)     : kubectl port-forward -n observability svc/kiali 20001:20001 (then /kiali/)" -ForegroundColor Green
        Write-Host "  Kibana Observability   : http://127.0.0.1:5601" -ForegroundColor Green
        foreach ($svc in $HealthTechServices | Where-Object { $_.Port -ne 80 }) {
            Write-Host ("  {0,-24}: http://127.0.0.1:{1}{2}" -f $svc.Name, $svc.Port, $svc.Health) -ForegroundColor Cyan
        }
    }
    "sync-diagrams" {
        Push-Location $root
        try { & python (Join-Path $scriptsDir "generate_drawio.py") } finally { Pop-Location }
    }
    "diagrams"      {
        $diag = Join-Path $root "docs\Diagrams.drawio"
        if (Test-Path $diag) { Show-Success "Diagram available at $diag" } else { Show-Warn "Run sync-diagrams first." }
    }
}
