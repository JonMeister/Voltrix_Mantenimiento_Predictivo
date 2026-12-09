#requires -Version 5.1
<#
.SYNOPSIS
Starts or destroys the Voltrix Floci EKS deployment from Windows PowerShell.
.PARAMETER Mode
API data source: mock (default) or http.
.PARAMETER Destroy
Destroys Kubernetes resources and the emulated cluster.
.PARAMETER RemoveFloci
Also removes Floci and its EKS containers when used with -Destroy.
.EXAMPLE
.\scripts\floci-up.ps1
.EXAMPLE
.\scripts\floci-up.ps1 -Mode http
.EXAMPLE
.\scripts\floci-up.ps1 -Destroy -RemoveFloci
#>
[CmdletBinding()]
param(
    [ValidateSet('mock', 'http')]
    [string] $Mode = 'mock',
    [switch] $Destroy,
    [switch] $RemoveFloci
)

$ErrorActionPreference = 'Stop'
$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:TfDir = Join-Path $script:RepoRoot 'infra\floci-eks'
$script:K8sDir = Join-Path $script:RepoRoot 'k8s'
$script:KubeconfigFile = Join-Path $script:RepoRoot 'kubeconfig.floci'
$script:FlociName = 'floci'
$script:ClusterName = ''
$script:EksContainer = ''
$script:RolloutTimeout = '300s'

function Write-Info([string] $Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Ok([string] $Message) { Write-Host "✔ $Message" -ForegroundColor Green }
function Write-Warn([string] $Message) { Write-Host "! $Message" -ForegroundColor Yellow }
function Stop-WithError([string] $Message) {
    Write-Host "✘ $Message" -ForegroundColor Red
    exit 1
}

function Invoke-External {
    param(
        [Parameter(Mandatory = $true)][string] $Command,
        [string[]] $Arguments
    )
    $output = & $Command @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0) {
        $details = ($output | ForEach-Object { "$_" }) -join [Environment]::NewLine
        throw "$Command terminó con código $exitCode.$(if ($details) { [Environment]::NewLine + $details })"
    }
    return $output
}

function Invoke-Kubectl {
    param([string[]] $Arguments)
    Invoke-External 'kubectl' (@('--kubeconfig', $script:KubeconfigFile) + $Arguments)
}

function Get-ExistingSecret {
    try {
        $json = Invoke-Kubectl @('get', 'secret', 'mantenimiento-secret', '-o', 'json')
        return ($json | Out-String | ConvertFrom-Json)
    }
    catch {
        if ($_.Exception.Message -match '(?i)not found') { return $null }
        throw
    }
}

function Get-DockerNames([switch] $All) {
    $arguments = @('ps', '--format', '{{.Names}}')
    if ($All) { $arguments = @('ps', '-a', '--format', '{{.Names}}') }
    @(Invoke-External 'docker' $arguments | Where-Object { $_ -and "$_".Trim() } | ForEach-Object { "$_".Trim() })
}

function Test-TcpPort([int] $Port) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne(500)) { return $false }
        $client.EndConnect($async)
        return $true
    }
    catch { return $false }
    finally { $client.Close() }
}

function Set-PrivateFilePermissions([string] $Path) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    & icacls.exe $Path '/inheritance:r' '/grant:r' ($identity + ':(R,W)') | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "No se pudieron restringir los permisos de $Path." }
}

function Test-Requirements {
    Write-Info 'Verificando requisitos'
    foreach ($command in @('docker', 'terraform', 'kubectl')) {
        if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
            Stop-WithError "No se encontró '$command' en PATH."
        }
    }
    Invoke-External 'docker' @('info') | Out-Null
    if (-not (Test-Path $script:TfDir -PathType Container)) { Stop-WithError "No existe $script:TfDir." }
    if (-not (Test-Path $script:K8sDir -PathType Container)) { Stop-WithError "No existe $script:K8sDir." }
    Write-Ok 'docker, terraform y kubectl disponibles'
}

function Ensure-Floci {
    Write-Info 'Verificando el contenedor Floci'
    $running = Get-DockerNames
    if ($running -contains $script:FlociName) {
        Write-Ok 'Floci ya está en ejecución'
    }
    elseif ((Get-DockerNames -All) -contains $script:FlociName) {
        Invoke-External 'docker' @('start', $script:FlociName) | Out-Null
        Write-Ok 'Floci iniciado'
    }
    else {
        Invoke-External 'docker' @(
            'run', '-d', '--name', $script:FlociName,
            '-p', '4566:4566',
            '-v', '/var/run/docker.sock:/var/run/docker.sock',
            'floci/floci:latest'
        ) | Out-Null
        Write-Ok 'Contenedor Floci creado'
        $stateFiles = @(
            (Join-Path $script:TfDir 'terraform.tfstate'),
            (Join-Path $script:TfDir 'terraform.tfstate.backup')
        ) | Where-Object { Test-Path $_ }
        if ($stateFiles.Count -gt 0) {
            Write-Warn 'Floci es nuevo: se elimina el estado anterior de Terraform.'
            $stateFiles | Remove-Item -Force
        }
    }

    Write-Host 'Esperando a que Floci responda en http://localhost:4566 ' -NoNewline
    for ($i = 0; $i -lt 60; $i++) {
        if ((Get-DockerNames) -contains $script:FlociName -and (Test-TcpPort 4566)) {
            Write-Host ''
            Write-Ok 'Floci escuchando en el puerto 4566'
            return
        }
        Write-Host '.' -NoNewline
        Start-Sleep -Seconds 2
    }
    Write-Host ''
    Stop-WithError 'Floci no respondió en 120 s. Revise: docker logs floci'
}

function Invoke-Terraform {
    param([Parameter(Mandatory = $true)][string[]] $Arguments)
    Push-Location $script:TfDir
    try { Invoke-External 'terraform' $Arguments | Out-Host }
    finally { Pop-Location }
}

function New-Cluster {
    Write-Info 'Creando el clúster EKS emulado con Terraform'
    Invoke-Terraform @('init', '-input=false')
    Invoke-Terraform @('apply', '-auto-approve', '-input=false')
    Push-Location $script:TfDir
    try { $script:ClusterName = (Invoke-External 'terraform' @('output', '-raw', 'cluster_name') | Out-String).Trim() }
    finally { Pop-Location }
    if (-not $script:ClusterName) { throw 'Terraform no devolvió cluster_name.' }
    $script:EksContainer = "floci-aws-eks-$script:ClusterName"
    Write-Ok "Clúster '$script:ClusterName' creado"
}

function New-Kubeconfig {
    Write-Info "Generando kubeconfig ($script:EksContainer)"
    Write-Host 'Esperando el contenedor del clúster ' -NoNewline
    $containerFound = $false
    for ($i = 0; $i -lt 60; $i++) {
        if ((Get-DockerNames) -contains $script:EksContainer) { $containerFound = $true; break }
        Write-Host '.' -NoNewline
        Start-Sleep -Seconds 3
    }
    Write-Host ''
    if (-not $containerFound) { Stop-WithError "No apareció $script:EksContainer. Revise: docker logs floci" }

    $port = ''
    for ($i = 0; $i -lt 30 -and -not $port; $i++) {
        $portOutput = & docker port $script:EksContainer 6443 2>$null
        if ($LASTEXITCODE -eq 0 -and $portOutput) {
            $port = ("$($portOutput | Select-Object -First 1)" -split ':')[-1].Trim()
        }
        if (-not $port) { Start-Sleep -Seconds 2 }
    }
    if (-not $port) { Stop-WithError "No se pudo obtener el puerto 6443 de $script:EksContainer." }

    $config = ''
    for ($i = 0; $i -lt 60 -and -not $config; $i++) {
        $configLines = & docker exec $script:EksContainer cat /etc/rancher/k3s/k3s.yaml 2>$null
        if ($LASTEXITCODE -eq 0 -and $configLines) {
            $config = ($configLines -join "`n").Replace(
                'https://127.0.0.1:6443',
                "https://localhost:$port"
            )
        }
        if (-not $config) { Start-Sleep -Seconds 3 }
    }
    if (-not $config) { Stop-WithError "No se pudo leer k3s.yaml de $script:EksContainer." }
    [IO.File]::WriteAllText($script:KubeconfigFile, $config + "`n", (New-Object Text.UTF8Encoding($false)))
    Set-PrivateFilePermissions $script:KubeconfigFile

    Write-Host 'Esperando a que el nodo esté Ready ' -NoNewline
    for ($i = 0; $i -lt 60; $i++) {
        $nodes = Invoke-Kubectl @('get', 'nodes')
        if (($nodes -join "`n") -match '\sReady\s') {
            Write-Host ''
            Write-Ok "Nodo Ready (puerto API: $port)"
            return
        }
        Write-Host '.' -NoNewline
        Start-Sleep -Seconds 3
    }
    Write-Host ''
    Stop-WithError 'El nodo no llegó a Ready en 180 s.'
}

function ConvertFrom-SecretValue([string] $Value) {
    if (-not $Value) { return '' }
    [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Value))
}

function Ensure-Secret {
    Write-Info 'Verificando k8s/secret.yaml'
    $secretFile = Join-Path $script:K8sDir 'secret.yaml'
    if (Test-Path $secretFile) {
        Write-Ok 'secret.yaml ya existe; se reutiliza'
        return
    }
    $existingSecret = Get-ExistingSecret
    $oldPass = if ($existingSecret) { ConvertFrom-SecretValue $existingSecret.data.POSTGRES_PASSWORD } else { '' }
    $oldUrl = if ($existingSecret) { ConvertFrom-SecretValue $existingSecret.data.DATABASE_URL } else { '' }
    if ($oldPass -and $oldUrl) {
        $secret = @(
            'apiVersion: v1',
            'kind: Secret',
            'metadata:',
            '  name: mantenimiento-secret',
            '  labels:',
            '    app: voltrix-mantenimiento',
            '    equipo: equipo-6',
            'type: Opaque',
            'stringData:',
            "  POSTGRES_PASSWORD: `"$oldPass`"",
            "  DATABASE_URL: `"$oldUrl`""
        ) -join "`n"
        [IO.File]::WriteAllText($secretFile, $secret + "`n", (New-Object Text.UTF8Encoding($false)))
        Set-PrivateFilePermissions $secretFile
        Write-Warn 'El clúster ya tenía un secret: se reutilizó su contraseña en secret.yaml.'
        return
    }

    $bytes = New-Object byte[] 16
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) }
    finally { $rng.Dispose() }
    $password = ([BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
    $secret = @(
        'apiVersion: v1',
        'kind: Secret',
        'metadata:',
        '  name: mantenimiento-secret',
        '  labels:',
        '    app: voltrix-mantenimiento',
        '    equipo: equipo-6',
        'type: Opaque',
        'stringData:',
        "  POSTGRES_PASSWORD: `"$password`"",
        "  DATABASE_URL: `"postgres://voltrix_user:$password@mantenimiento-db:5432/voltrix_mantenimiento?sslmode=disable`""
    ) -join "`n"
    [IO.File]::WriteAllText($secretFile, $secret + "`n", (New-Object Text.UTF8Encoding($false)))
    Set-PrivateFilePermissions $secretFile
    Write-Ok 'secret.yaml generado con una contraseña aleatoria (está ignorado por Git)'
}

function Get-ReadyReplicas {
    $value = (Invoke-Kubectl @('get', 'deployment', 'mantenimiento-api', '-o', 'jsonpath={.status.readyReplicas}') | Out-String).Trim()
    if ($value) { return [int]$value }
    return 0
}

function Deploy-Manifests {
    Write-Info 'Aplicando manifiestos de Kubernetes'
    $existingSecret = Get-ExistingSecret
    $before = if ($existingSecret) { "$($existingSecret.data.DATABASE_URL)" } else { '' }
    Invoke-Kubectl @('apply', '-f', (Join-Path $script:K8sDir 'secret.yaml')) | Out-Host
    $appliedSecret = Get-ExistingSecret
    $after = if ($appliedSecret) { "$($appliedSecret.data.DATABASE_URL)" } else { '' }
    $secretChanged = $before -and $before -ne $after

    Invoke-Kubectl @(
        'apply',
        '-f', (Join-Path $script:K8sDir 'configmap.yaml'),
        '-f', (Join-Path $script:K8sDir 'postgres.yaml'),
        '-f', (Join-Path $script:K8sDir 'deployment.yaml'),
        '-f', (Join-Path $script:K8sDir 'service.yaml')
    ) | Out-Host

    if ($secretChanged) {
        Write-Warn 'El secret cambió: se reinician PostgreSQL y la API para usar la contraseña vigente.'
        Invoke-Kubectl @('rollout', 'restart', 'deployment/mantenimiento-db') | Out-Host
        Invoke-Kubectl @('rollout', 'status', 'deployment/mantenimiento-db', "--timeout=$script:RolloutTimeout") | Out-Host
        Invoke-Kubectl @('rollout', 'restart', 'deployment/mantenimiento-api') | Out-Host
    }

    Write-Info 'Esperando PostgreSQL'
    Invoke-Kubectl @('rollout', 'status', 'deployment/mantenimiento-db', "--timeout=$script:RolloutTimeout") | Out-Host
    Write-Info "Configurando la fuente de datos de la API: $Mode"
    if ($Mode -eq 'mock') {
        Invoke-Kubectl @('set', 'env', 'deployment/mantenimiento-api', 'DATA_SOURCE=mock') | Out-Host
    }
    else {
        Invoke-Kubectl @('set', 'env', 'deployment/mantenimiento-api', 'DATA_SOURCE-') | Out-Host
    }
    Write-Info 'Esperando la API (2 réplicas)'
    Invoke-Kubectl @('rollout', 'status', 'deployment/mantenimiento-api', "--timeout=$script:RolloutTimeout") | Out-Host
}

function Remove-Deployment {
    Write-Info 'Destruyendo el despliegue'
    if ((Get-DockerNames) -contains $script:FlociName) {
        if (Test-Path $script:KubeconfigFile -PathType Leaf) {
            $manifests = @('service.yaml', 'deployment.yaml', 'postgres.yaml', 'configmap.yaml')
            $args = @('delete')
            foreach ($manifest in $manifests) { $args += @('-f', (Join-Path $script:K8sDir $manifest)) }
            $args += @('--ignore-not-found', '--timeout=60s')
            try { Invoke-Kubectl $args | Out-Null }
            catch { Write-Warn 'No se pudieron borrar todos los recursos de Kubernetes.' }
            $secretFile = Join-Path $script:K8sDir 'secret.yaml'
            if (Test-Path $secretFile) {
                try { Invoke-Kubectl @('delete', '-f', $secretFile, '--ignore-not-found') | Out-Null } catch {}
            }
        }
        try { Invoke-Terraform @('destroy', '-auto-approve', '-input=false') }
        catch { Write-Warn 'terraform destroy terminó con errores.' }
    }
    else {
        Write-Warn 'Floci no está en ejecución; se omite terraform destroy.'
    }

    if (Test-Path $script:KubeconfigFile) { Remove-Item $script:KubeconfigFile -Force }
    if ($RemoveFloci) {
        $allNames = Get-DockerNames -All
        $containers = @($allNames | Where-Object { $_ -eq $script:FlociName -or $_ -like 'floci-aws-eks-*' })
        if ($containers.Count -gt 0) { Invoke-External 'docker' (@('rm', '-f') + $containers) | Out-Null }
        foreach ($stateFile in @('terraform.tfstate', 'terraform.tfstate.backup')) {
            $path = Join-Path $script:TfDir $stateFile
            if (Test-Path $path) { Remove-Item $path -Force }
        }
        Write-Ok 'Contenedores de Floci eliminados'
    }
    Write-Ok 'Entorno destruido'
}

Test-Requirements
if ($Destroy) {
    Remove-Deployment
    exit 0
}

Ensure-Floci
New-Cluster
New-Kubeconfig
Ensure-Secret
Deploy-Manifests

Write-Info 'Estado final'
Invoke-Kubectl @('get', 'pods,svc,deployments', '-o', 'wide') | Out-Host
Write-Host @"

Listo. Para usar el clúster:
  `$env:KUBECONFIG = "$script:KubeconfigFile"
  kubectl port-forward svc/mantenimiento-svc 8088:8080
  Invoke-RestMethod http://localhost:8088/health

Modo de datos: $Mode
Para borrar todo: .\scripts\floci-up.ps1 -Destroy
"@
