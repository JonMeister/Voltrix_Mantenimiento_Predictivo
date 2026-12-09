#requires -Version 5.1
<#
.SYNOPSIS
Runs API and Kubernetes checks against the Floci deployment from Windows PowerShell.
.PARAMETER Only
Comma-separated test IDs, for example P1,P2.
.PARAMETER Integration
Also run P4, temporarily switching the API to HTTP mode.
.PARAMETER StabilitySeconds
Duration for P7 (default 600 seconds).
.PARAMETER BaseUrl
Test an external deployment; only P1 and P2 apply.
.EXAMPLE
.\scripts\floci-test.ps1
.EXAMPLE
.\scripts\floci-test.ps1 -Only P1,P2
.EXAMPLE
.\scripts\floci-test.ps1 -Integration -StabilitySeconds 120
.EXAMPLE
.\scripts\floci-test.ps1 -BaseUrl http://localhost:8080
#>
[CmdletBinding()]
param(
    [string] $Only = '',
    [switch] $Integration,
    [ValidateRange(0, 2147483647)]
    [int] $StabilitySeconds = 600,
    [string] $BaseUrl = ''
)

$ErrorActionPreference = 'Stop'
$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:KubeconfigFile = if ($env:KUBECONFIG_FILE) { $env:KUBECONFIG_FILE } else { Join-Path $script:RepoRoot 'kubeconfig.floci' }
$script:Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$script:EvidenceDir = Join-Path $script:RepoRoot "evidencias\floci\$script:Stamp"
$script:PortForwardPort = 18088
$script:DeploymentName = 'mantenimiento-api'
$script:AppLabel = 'app=voltrix-mantenimiento'
$script:NoK8s = [bool]$BaseUrl
$script:DeploymentDirty = $false
$script:OriginalDataSource = ''
$script:Base = $BaseUrl.TrimEnd('/')
$script:CurrentTest = ''
$script:LogFile = ''
$script:BodyFile = ''
$script:HeadersFile = ''
$script:HttpCode = '000'
$script:Failures = 0
$script:TestState = ''
$script:TestNote = ''
$script:OrderId = ''
$script:Process = $null
$script:Results = New-Object 'System.Collections.Generic.List[object]'
$script:Selection = @()
if ($Only) {
    $script:Selection = @($Only.ToUpperInvariant().Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($id in $script:Selection) {
        if ($id -notin @('P1', 'P2', 'P3', 'P4', 'P5', 'P6', 'P7')) { throw "Prueba desconocida: $id" }
    }
}
$script:GenerationBody = ''
$script:RunStart = Get-Date
$script:IntegrationEnabled = [bool]$Integration
$script:StabilityDuration = $StabilitySeconds

function Write-Utf8([string] $Path, [string] $Content) {
    [IO.File]::WriteAllText($Path, $Content, (New-Object Text.UTF8Encoding($false)))
}

function Write-TestLog([string] $Message) {
    Write-Host $Message
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $Message -Encoding UTF8 }
}

function Stop-WithError([string] $Message) {
    Write-Host "✘ $Message" -ForegroundColor Red
    exit 2
}

function Invoke-Kubectl {
    param(
        [Parameter(Mandatory = $true)][string[]] $KArgs,
        [switch] $AllowFailure
    )
    $commandArgs = @('--kubeconfig', $script:KubeconfigFile) + $KArgs
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & kubectl @commandArgs 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    $text = ($output | ForEach-Object { "$_" }) -join "`n"
    if ($exitCode -ne 0 -and -not $AllowFailure) {
        throw "kubectl --kubeconfig `"$script:KubeconfigFile`" $($KArgs -join ' ') terminó con código $exitCode.`n$text"
    }
    return $text
}

function Invoke-KubectlLogged([string[]] $KArgs) {
    Write-TestLog ("$ kubectl " + ($KArgs -join ' '))
    $output = Invoke-Kubectl -KArgs $KArgs
    if ($output) {
        Write-TestLog $output
        if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $output -Encoding UTF8 }
    }
}

function Read-JsonFile([string] $Path) {
    if (-not (Test-Path $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { return $null }
}

function Get-JsonValue {
    param([object] $Object, [string] $Path)
    $value = $Object
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $value) { return $null }
        if ($value -is [array]) {
            if ($part -eq 'Count') { $value = $value.Count }
            elseif ($part -match '^\d+$') {
                $index = [int]$part
                if ($index -ge $value.Count) { return $null }
                $value = $value[$index]
            }
            else { return $null }
        }
        else {
            $property = $value.PSObject.Properties[$part]
            if ($null -eq $property) { return $null }
            $value = $property.Value
        }
    }
    return $value
}

function Get-JsonFileValue([string] $Path, [string] $PropertyPath) {
    Get-JsonValue (Read-JsonFile $Path) $PropertyPath
}

function Invoke-Http {
    param([string] $Method, [string] $Path, [string] $Body = '')
    $script:BodyFile = Join-Path $script:EvidenceDir '.last_body'
    $script:HeadersFile = Join-Path $script:EvidenceDir '.last_headers'
    $arguments = @(
        '--silent', '--max-time', '60',
        '--output', $script:BodyFile,
        '--dump-header', $script:HeadersFile,
        '--write-out', '%{http_code}',
        '--request', $Method,
        '--header', 'X-Equipo-Consumidor: equipo-6'
    )
    if ($Body) {
        $requestBodyFile = Join-Path $script:EvidenceDir '.request_body.json'
        Write-Utf8 $requestBodyFile $Body
        $arguments += @('--header', 'Content-Type: application/json', '--data-binary', "@$requestBodyFile")
    }
    $arguments += "$script:Base$Path"
    $output = & curl.exe @arguments 2>$null
    if ($LASTEXITCODE -eq 0 -and $output) { $script:HttpCode = "$output".Trim() }
    else { $script:HttpCode = '000' }
    if (-not $script:HttpCode) { $script:HttpCode = '000' }
}

function Save-Response([string] $Name) {
    if ($script:BodyFile -and (Test-Path $script:BodyFile)) {
        Copy-Item -LiteralPath $script:BodyFile -Destination (Join-Path $script:EvidenceDir "$($script:CurrentTest)-$Name.json") -Force
    }
}

function Expect-Code([string] $Name, [int] $Expected) {
    if ($script:HttpCode -eq "$Expected") { Write-TestLog "  ✔ $Name → HTTP $script:HttpCode" }
    else { Write-TestLog "  ✘ $Name → esperado $Expected, obtenido $script:HttpCode"; $script:Failures++ }
}

function Expect-Equal([string] $Name, [object] $Expected, [object] $Actual) {
    if ("$Actual" -ceq "$Expected") { Write-TestLog "  ✔ $Name → $Actual" }
    else { Write-TestLog "  ✘ $Name → esperado '$Expected', obtenido '$Actual'"; $script:Failures++ }
}

function Expect-AtLeast([string] $Name, [int] $Minimum, [object] $Actual) {
    $number = 0
    $valid = [int]::TryParse("$Actual", [ref]$number)
    if ($valid -and $number -ge $Minimum) { Write-TestLog "  ✔ $Name → $number (≥ $Minimum)" }
    else { Write-TestLog "  ✘ $Name → $Actual (se esperaba ≥ $Minimum)"; $script:Failures++ }
}

function Skip-Test([string] $Message) {
    $script:TestState = 'SKIP'
    $script:TestNote = $Message
    Write-TestLog "  ↷ $Message"
}

function Test-IsWanted([string] $Id) {
    if ($script:Selection.Count -gt 0 -and $Id -notin $script:Selection) { return $false }
    if ($script:NoK8s -and $Id -notin @('P1', 'P2')) { return $false }
    if ($Id -eq 'P4' -and -not $script:IntegrationEnabled) { return $false }
    return $true
}

function Invoke-Test {
    param([string] $Id, [string] $Title, [scriptblock] $Action)
    if (-not (Test-IsWanted $Id)) { return }
    $script:CurrentTest = $Id
    $script:LogFile = Join-Path $script:EvidenceDir "$Id.log"
    Write-Utf8 $script:LogFile ''
    $script:Failures = 0
    $script:TestState = ''
    $script:TestNote = ''
    Write-TestLog "`n━━ $Id · $Title  ($(Get-Date -Format 'HH:mm:ss'))"
    & $Action
    if (-not $script:TestState) {
        if ($script:Failures -eq 0) { $script:TestState = 'PASS' }
        else {
            $script:TestState = 'FAIL'
            if (-not $script:TestNote) { $script:TestNote = "$($script:Failures) verificación(es) fallida(s)" }
        }
    }
    Write-TestLog "  → ${Id}: $($script:TestState) $(if ($script:TestNote) { "($($script:TestNote))" })"
    $script:Results.Add([pscustomobject]@{
        Id = $Id; State = $script:TestState; Note = $script:TestNote; File = "$Id.log"
    })
    $script:LogFile = ''
}

function Get-DeploymentObject {
    $json = Invoke-Kubectl -KArgs @('get', "deployment/$script:DeploymentName", '-o', 'json')
    return ($json | ConvertFrom-Json)
}

function Get-ReadyReplicas {
    $deployment = Get-DeploymentObject
    $count = Get-JsonValue $deployment 'status.readyReplicas'
    if ($null -eq $count) { return 0 }
    return [int]$count
}

function Get-Pods {
    $json = Invoke-Kubectl -KArgs @('get', 'pods', '-l', $script:AppLabel, '-o', 'json')
    return (ConvertFrom-Json $json).items
}

function Get-RunningPods {
    @((Get-Pods | Where-Object { $_.status.phase -eq 'Running' } | ForEach-Object { $_.metadata.name }))
}

function Get-RestartTotal {
    $total = 0
    foreach ($pod in (Get-Pods)) {
        foreach ($container in $pod.status.containerStatuses) {
            $total += [int]$container.restartCount
        }
    }
    return $total
}

function Test-NeedsKubernetes {
    if ($script:NoK8s) {
        Skip-Test 'requiere acceso al clúster (no aplica con -BaseUrl)'
        return $false
    }
    return $true
}

function Wait-DeploymentRollout {
    $output = Invoke-Kubectl -KArgs @('rollout', 'status', "deployment/$script:DeploymentName", '--timeout=240s')
    if ($output) {
        Write-TestLog $output
        if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $output -Encoding UTF8 }
    }
}

function Restore-Deployment {
    if (-not $script:DeploymentDirty) { return }
    Write-TestLog 'Restaurando la configuración original de la API…'
    Invoke-Kubectl -KArgs @('set', 'env', "deployment/$script:DeploymentName", 'URL_INVENTARIO-') -AllowFailure | Out-Null
    if ($script:OriginalDataSource) {
        Invoke-Kubectl -KArgs @('set', 'env', "deployment/$script:DeploymentName", "DATA_SOURCE=$script:OriginalDataSource") -AllowFailure | Out-Null
    }
    else {
        Invoke-Kubectl -KArgs @('set', 'env', "deployment/$script:DeploymentName", 'DATA_SOURCE-') -AllowFailure | Out-Null
    }
    Wait-DeploymentRollout
    $script:DeploymentDirty = $false
}

function Stop-PortForward {
    if ($script:Process -and -not $script:Process.HasExited) {
        Stop-Process -Id $script:Process.Id -ErrorAction SilentlyContinue
        try { $script:Process.WaitForExit(3000) | Out-Null } catch {}
    }
    $script:Process = $null
    Start-Sleep -Seconds 1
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

function Start-PortForward {
    Stop-PortForward
    $kubectl = Get-Command kubectl.exe -ErrorAction SilentlyContinue
    if (-not $kubectl) { $kubectl = Get-Command kubectl -ErrorAction Stop }
    $arguments = '--kubeconfig "' + $script:KubeconfigFile.Replace('"', '\"') +
        '" port-forward svc/mantenimiento-svc ' + $script:PortForwardPort + ':8080'
    $pfLog = Join-Path $script:EvidenceDir 'port-forward.log'
    $pfErrorLog = Join-Path $script:EvidenceDir 'port-forward-error.log'
    $script:Process = Start-Process -FilePath $kubectl.Source -ArgumentList $arguments -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $pfLog -RedirectStandardError $pfErrorLog
    for ($i = 0; $i -lt 30; $i++) {
        if ($script:Process.HasExited) { return $false }
        $script:Base = "http://127.0.0.1:$script:PortForwardPort"
        Invoke-Http 'GET' '/health'
        if ($script:HttpCode -ne '000') { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Invoke-ConcurrentRequests {
    param(
        [int] $Count,
        [string] $Url,
        [string] $Body,
        [string] $OutputFile,
        [int] $TimeoutSeconds = 90,
        [string] $HeaderPrefix = ''
    )
    Add-Type -AssemblyName System.Net.Http
    if ([System.Net.ServicePointManager]::DefaultConnectionLimit -lt $Count) {
        [System.Net.ServicePointManager]::DefaultConnectionLimit = $Count
    }
    $client = New-Object System.Net.Http.HttpClient
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $requests = New-Object 'System.Collections.Generic.List[object]'
    $tasks = New-Object 'System.Collections.Generic.List[object]'
    $watches = New-Object 'System.Collections.Generic.List[object]'
    try {
        for ($i = 0; $i -lt $Count; $i++) {
            $request = [System.Net.Http.HttpRequestMessage]::new(
                [System.Net.Http.HttpMethod]::Post, $Url
            )
            $request.Headers.Add('X-Equipo-Consumidor', 'equipo-6')
            $request.Content = [System.Net.Http.StringContent]::new(
                $Body, [Text.Encoding]::UTF8, 'application/json'
            )
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $requests.Add($request)
            $watches.Add($watch)
            $tasks.Add($client.SendAsync($request))
        }

        try {
            [System.Threading.Tasks.Task]::WaitAll(
                [System.Threading.Tasks.Task[]]$tasks.ToArray(),
                [TimeSpan]::FromSeconds($TimeoutSeconds + 5)
            ) | Out-Null
        }
        catch [System.AggregateException] {}

        $rows = New-Object 'System.Collections.Generic.List[string]'
        for ($i = 0; $i -lt $Count; $i++) {
            $code = '000'
            $headerLines = @()
            $task = $tasks[$i]
            $watches[$i].Stop()
            if ($task.IsCompleted -and -not $task.IsFaulted -and -not $task.IsCanceled) {
                $response = $task.GetAwaiter().GetResult()
                $code = [string][int]$response.StatusCode
                $headerLines += $response.Headers.ToString()
                if ($response.Content) { $headerLines += $response.Content.Headers.ToString() }
                $response.Dispose()
            }
            elseif ($task.IsFaulted) {
                $null = $task.Exception
            }
            $rows.Add(('{0} {1:F3}' -f $code, $watches[$i].Elapsed.TotalSeconds))
            if ($HeaderPrefix) {
                $number = $i + 1
                Write-Utf8 "${HeaderPrefix}-code-$number.txt" $code
                Write-Utf8 "${HeaderPrefix}-headers-$number.txt" ($headerLines -join "`n")
            }
            $requests[$i].Dispose()
        }
        Write-Utf8 $OutputFile (($rows -join "`n") + "`n")
    }
    finally {
        $client.Dispose()
    }
}

function Test-P1 {
    Invoke-Http 'GET' '/health'
    Expect-Code 'GET /health' 200
    Save-Response 'health'
    $json = Read-JsonFile $script:BodyFile
    Expect-Equal 'health.estado' 'disponible' (Get-JsonValue $json 'estado')
    Expect-Equal 'health.baseDatos' 'ok' (Get-JsonValue $json 'baseDatos')
    if (Select-String -LiteralPath $script:HeadersFile -Pattern '^x-request-id:' -Quiet) {
        Write-TestLog '  ✔ Respuesta incluye X-Request-Id'
    }
    else { Write-TestLog '  ✘ Falta X-Request-Id'; $script:Failures++ }

    Invoke-Http 'GET' '/openapi.yaml'; Expect-Code 'GET /openapi.yaml' 200
    Invoke-Http 'POST' '/mantenimiento/generar?modo=paralelo' $script:GenerationBody
    Expect-Code 'POST /generar (paralelo)' 200; Save-Response 'generar'
    $json = Read-JsonFile $script:BodyFile
    Expect-AtLeast 'órdenes generadas' 1 (Get-JsonValue $json 'generados')
    $script:OrderId = Get-JsonValue $json 'ordenes.0.id'

    Invoke-Http 'GET' '/mantenimiento/ordenes?limit=5'; Expect-Code 'GET /mantenimiento/ordenes' 200; Save-Response 'listar'
    Expect-AtLeast 'órdenes en el listado' 1 (Get-JsonValue (Read-JsonFile $script:BodyFile) 'datos.Count')

    Invoke-Http 'GET' '/mantenimiento/ordenes?desde=2026-11-01'; Expect-Code 'fecha sin zona horaria' 400
    Invoke-Http 'POST' '/mantenimiento/generar?workers=100' $script:GenerationBody; Expect-Code 'workers=100' 400
    Invoke-Http 'POST' '/mantenimiento/generar?modo=raro' $script:GenerationBody; Expect-Code 'modo inválido' 400
    Invoke-Http 'POST' '/mantenimiento/generar' '{"desde":"2026-12-01T00:00:00Z","hasta":"2026-11-01T00:00:00Z"}'
    Expect-Code 'rango de fechas invertido' 400
    Expect-Equal 'código de error' 'RANGO_FECHAS_INVALIDO' (Get-JsonValue (Read-JsonFile $script:BodyFile) 'codigo')
    Invoke-Http 'GET' '/mantenimiento/ordenes/OM-NOEXISTE-999'; Expect-Code 'orden inexistente' 404

    if (-not $script:OrderId) { Write-TestLog '  ✘ No hay una orden para probar PATCH'; $script:Failures++; return }
    Invoke-Http 'PATCH' "/mantenimiento/ordenes/$script:OrderId" '{"estado":"en_progreso"}'; Expect-Code 'PATCH programada→en_progreso' 200
    Invoke-Http 'PATCH' "/mantenimiento/ordenes/$script:OrderId" '{"estado":"completada"}'; Expect-Code 'PATCH en_progreso→completada' 200
    Invoke-Http 'PATCH' "/mantenimiento/ordenes/$script:OrderId" '{"estado":"en_progreso"}'; Expect-Code 'PATCH sobre orden terminal' 409
    Expect-Equal 'código de error' 'TRANSICION_INVALIDA' (Get-JsonValue (Read-JsonFile $script:BodyFile) 'codigo')
}

function Test-P2 {
    Invoke-Http 'POST' '/mantenimiento/generar?modo=secuencial' $script:GenerationBody
    $codeA = $script:HttpCode
    Expect-Code 'secuencial' 200; Save-Response 'secuencial'
    Copy-Item $script:BodyFile (Join-Path $script:EvidenceDir '.A.json') -Force
    Invoke-Http 'POST' '/mantenimiento/generar?modo=paralelo&workers=4' $script:GenerationBody
    $codeB = $script:HttpCode
    Expect-Code 'paralelo (4 workers)' 200; Save-Response 'paralelo'
    Copy-Item $script:BodyFile (Join-Path $script:EvidenceDir '.B.json') -Force

    $a = Read-JsonFile (Join-Path $script:EvidenceDir '.A.json')
    $b = Read-JsonFile (Join-Path $script:EvidenceDir '.B.json')
    Expect-Equal 'metricas.modo (A)' 'secuencial' (Get-JsonValue $a 'metricas.modo')
    Expect-Equal 'metricas.workers (A)' '1' (Get-JsonValue $a 'metricas.workers')
    Expect-Equal 'metricas.modo (B)' 'paralelo' (Get-JsonValue $b 'metricas.modo')
    Expect-Equal 'metricas.workers (B)' '4' (Get-JsonValue $b 'metricas.workers')

    $normA = @($a.ordenes | ForEach-Object {
        [pscustomobject]@{
            activoId = $_.activoId; prioridad = $_.prioridad; tipoMantenimiento = $_.tipoMantenimiento
            puntajeRiesgo = [math]::Round([double]$_.puntajeRiesgo, 2); costoEstimado = $_.costoEstimado
        }
    } | Sort-Object activoId, prioridad, tipoMantenimiento, puntajeRiesgo, costoEstimado)
    $normB = @($b.ordenes | ForEach-Object {
        [pscustomobject]@{
            activoId = $_.activoId; prioridad = $_.prioridad; tipoMantenimiento = $_.tipoMantenimiento
            puntajeRiesgo = [math]::Round([double]$_.puntajeRiesgo, 2); costoEstimado = $_.costoEstimado
        }
    } | Sort-Object activoId, prioridad, tipoMantenimiento, puntajeRiesgo, costoEstimado)
    $same = ($codeA -eq '200' -and $codeB -eq '200' -and $null -ne $a -and $null -ne $b -and
        $a.activosEvaluados -eq $b.activosEvaluados -and $a.generados -eq $b.generados -and
        $a.costoTotalEstimado -eq $b.costoTotalEstimado -and
        (ConvertTo-Json -InputObject $normA -Depth 10 -Compress) -ceq (ConvertTo-Json -InputObject $normB -Depth 10 -Compress))
    Write-TestLog "  Evaluados: $($a.activosEvaluados) | generados: $($a.generados) | costo total: $($a.costoTotalEstimado) COP"
    Write-TestLog "  duracionMs → secuencial: $($a.metricas.duracionMs) | paralelo: $($b.metricas.duracionMs) (informativo)"
    if ($same) { Write-TestLog '  ✔ Mismas órdenes en ambos modos' }
    else { Write-TestLog '  ✘ Los resultados secuencial y paralelo difieren'; $script:Failures++ }
    Write-TestLog '  Nota: con pocos activos la duración es ~0 ms; el speedup se mide con el benchmark local (cmd/benchmark).'
}

function Test-P3 {
    if (-not (Test-NeedsKubernetes)) { return }
    Expect-Equal 'réplicas listas al inicio' '2' (Get-ReadyReplicas)
    Invoke-KubectlLogged @('get', 'pods', '-l', $script:AppLabel, '-o', 'wide')
    $pods = @(Get-RunningPods)
    if ($pods.Count -lt 2) { Write-TestLog "  ✘ Se necesitan 2 pods Running (hay $($pods.Count))"; $script:Failures++; return }
    $victim = $pods[0]; $survivor = $pods[1]
    Write-TestLog "Borrando el pod $victim (superviviente: $survivor)"
    Invoke-KubectlLogged @('delete', 'pod', $victim, '--wait=false')
    $okCount = 0
    for ($i = 0; $i -lt 10; $i++) {
        $response = Invoke-Kubectl -KArgs @('exec', $survivor, '--', 'wget', '-q', '-O', '-', 'http://mantenimiento-svc:8080/health') -AllowFailure
        if ($response -match 'disponible') { $okCount++ }
        Start-Sleep -Seconds 1
    }
    Expect-AtLeast 'respuestas OK del servicio durante la recuperación (de 10)' 8 $okCount
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $ready = $false
    for ($i = 0; $i -lt 75; $i++) {
        if ((Get-ReadyReplicas) -eq 2 -and (Get-RunningPods) -notcontains $victim) { $ready = $true; break }
        Start-Sleep -Seconds 2
    }
    $watch.Stop()
    if ($ready) { Write-TestLog "  ✔ Vuelve a 2/2 réplicas listas en $([int]$watch.Elapsed.TotalSeconds) s" }
    else { Write-TestLog '  ✘ No volvió a 2/2 en 150 s'; $script:Failures++ }
    Invoke-KubectlLogged @('get', 'pods', '-l', $script:AppLabel, '-o', 'wide')
    if (Start-PortForward) { Invoke-Http 'GET' '/health'; Expect-Code 'GET /health tras la recuperación' 200 }
    else { Write-TestLog '  ✘ No se pudo reabrir el port-forward'; $script:Failures++ }
}

function Test-P4 {
    if (-not (Test-NeedsKubernetes)) { return }
    foreach ($name in @('URL_INVENTARIO', 'URL_ALERTAS', 'URL_REPORTES', 'URL_PRONOSTICOS')) {
        $url = (Invoke-Kubectl -KArgs @('get', 'configmap', 'mantenimiento-config', "-o", "jsonpath={.data.$name}") -AllowFailure).Trim()
        if (-not $url) { Write-TestLog "  ✘ $name vacío en el ConfigMap"; $script:Failures++; continue }
        $code = & curl.exe --silent --max-time 8 --output NUL --write-out '%{http_code}' "$url/health" 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $code) { $code = '000' }
        if ("$code" -eq '200') { Write-TestLog "  ✔ $name ($url) /health → 200" }
        else { Write-TestLog "  ✘ $name ($url) /health → $code"; $script:Failures++ }
    }
    Write-TestLog 'Cambiando la API a DATA_SOURCE=http (se restaura al terminar)…'
    $script:DeploymentDirty = $true
    Invoke-KubectlLogged @('set', 'env', "deployment/$script:DeploymentName", 'DATA_SOURCE=http')
    Wait-DeploymentRollout
    if (-not (Start-PortForward)) { Write-TestLog '  ✘ No se pudo abrir el port-forward'; $script:Failures++; return }
    Invoke-Http 'POST' '/mantenimiento/generar?modo=paralelo' $script:GenerationBody
    Save-Response 'generar-http'; Expect-Code 'POST /generar consumiendo a los otros equipos' 200
    if ($script:HttpCode -eq '200') {
        $json = Read-JsonFile $script:BodyFile
        Write-TestLog "  Activos evaluados: $($json.activosEvaluados) | generados: $($json.generados)"
    }
    else {
        $body = Get-Content -LiteralPath $script:BodyFile -Raw -ErrorAction SilentlyContinue
        if ($body.Length -gt 600) { $body = $body.Substring(0, 600) }
        Write-TestLog "  Respuesta: $body"
    }
    foreach ($pod in (Get-RunningPods)) {
        Write-TestLog "--- logs de $pod (últimas 15 líneas)"
        $logs = Invoke-Kubectl -KArgs @('logs', $pod, '--tail=15') -AllowFailure
        if ($logs) { Write-TestLog $logs }
    }
    Write-TestLog "  Nota: evidencia oficial de consumo son logs del proveedor mostrando 'equipo-6'."
    Restore-Deployment
    Start-PortForward | Out-Null
}

function Test-P5 {
    if (-not (Test-NeedsKubernetes)) { return }
    $pods = @(Get-RunningPods)
    if ($pods.Count -lt 2) { Write-TestLog '  ✘ Se necesitan 2 pods Running'; $script:Failures++; return }
    $marker = 'PL-LB-' + (Get-Random -Minimum 100000 -Maximum 999999) + (Get-Random -Minimum 100000 -Maximum 999999)
    Write-TestLog "Enviando 100 peticiones desde dentro del clúster (marca: $marker)"
    $command = 'i=0; while [ $i -lt 100 ]; do wget -q -O /dev/null ' +
        "'http://mantenimiento-svc:8080/mantenimiento/ordenes?limit=1&plantaId=$marker'; " +
        'i=$((i+1)); done'
    Invoke-KubectlLogged @('exec', $pods[0], '--', 'sh', '-c', $command)
    $total = 0
    foreach ($pod in $pods) {
        $logs = Invoke-Kubectl -KArgs @('logs', $pod, '--since=15m') -AllowFailure
        $count = ([regex]::Matches($logs, [regex]::Escape($marker))).Count
        Write-TestLog "  $pod recibió $count peticiones"
        Expect-AtLeast "tráfico recibido por $pod" 10 $count
        $total += $count
    }
    Expect-AtLeast 'peticiones registradas en total (de 100)' 95 $total
}

function Test-P6 {
    if (-not (Test-NeedsKubernetes)) { return }
    if (-not (Start-PortForward)) { Write-TestLog '  ✘ port-forward no disponible'; $script:Failures++; return }
    Write-TestLog 'Parte A — carga con datos simulados (se aceptan solo 200 y 429)'
    foreach ($count in @(10, 25, 50)) {
        $file = Join-Path $script:EvidenceDir "P6-carga-$count.txt"
        Invoke-ConcurrentRequests -Count $count -Url "$script:Base/mantenimiento/generar?modo=paralelo" `
            -Body $script:GenerationBody -OutputFile $file
        $rows = @(Get-Content -LiteralPath $file | Where-Object { $_.Trim() } | ForEach-Object {
            $fields = $_.Trim() -split '\s+'
            if ($fields.Count -ge 2) { [pscustomobject]@{ Code = $fields[0]; Seconds = [double]$fields[1] } }
        })
        $codes = @{}
        foreach ($row in $rows) {
            if (-not $codes.ContainsKey($row.Code)) { $codes[$row.Code] = 0 }
            $codes[$row.Code]++
        }
        $times = @($rows | ForEach-Object { $_.Seconds })
        $sorted = @($times | Sort-Object)
        $p50 = 0; $p95 = 0
        if ($sorted.Count -gt 0) {
            $p50 = $sorted[[math]::Min($sorted.Count - 1, [int][math]::Round(.5 * ($sorted.Count - 1)))] * 1000
            $p95 = $sorted[[math]::Min($sorted.Count - 1, [int][math]::Round(.95 * ($sorted.Count - 1)))] * 1000
        }
        $bad = @($codes.Keys | Where-Object { $_ -notin @('200', '429') })
        Write-TestLog "  $count peticiones → $($codes | ConvertTo-Json -Compress) | p50 $([int]$p50) ms | p95 $([int]$p95) ms"
        if ($bad.Count -eq 0 -and $rows.Count -eq $count) { Write-TestLog "  ✔ N=$count sin caídas" }
        else { Write-TestLog "  ✘ N=$count con errores inesperados"; $script:Failures++ }
    }

    Write-TestLog "`nParte B — dependencia caída: Inventario apunta a una IP sin respuesta"
    $deployment = Get-DeploymentObject
    $envVars = Get-JsonValue $deployment 'spec.template.spec.containers.0.env'
    $orig = $envVars | Where-Object { $_.name -eq 'DATA_SOURCE' } | Select-Object -First 1
    $script:OriginalDataSource = if ($orig) { "$($orig.value)" } else { '' }
    $script:DeploymentDirty = $true
    Invoke-KubectlLogged @('set', 'env', "deployment/$script:DeploymentName", 'DATA_SOURCE=http', 'URL_INVENTARIO=http://10.255.255.1:8080')
    Wait-DeploymentRollout
    if (-not (Start-PortForward)) {
        Write-TestLog '  ✘ port-forward no disponible'; $script:Failures++; Restore-Deployment; return
    }
    Invoke-ConcurrentRequests -Count 6 -Url "$script:Base/mantenimiento/generar?modo=paralelo" `
        -Body $script:GenerationBody -OutputFile (Join-Path $script:EvidenceDir 'P6b-concurrent.txt') `
        -TimeoutSeconds 60 -HeaderPrefix (Join-Path $script:EvidenceDir 'P6b')
    $code429 = 0; $code502 = 0; $other = 0
    for ($i = 1; $i -le 6; $i++) {
        $codeFile = Join-Path $script:EvidenceDir "P6b-code-$i.txt"
        $code = if (Test-Path $codeFile) { (Get-Content $codeFile -Raw).Trim() } else { '000' }
        switch ($code) { '429' { $code429++ } '502' { $code502++ } default { $other++ } }
    }
    Write-TestLog "  Resultados de 6 peticiones simultáneas: 429=$code429, 502=$code502, otros=$other"
    Expect-Equal 'códigos distintos de 429/502' 0 $other
    Expect-AtLeast 'respuestas 502 (dependencia fallida)' 1 $code502
    if ($code429 -ge 1) {
        Write-TestLog "  ✔ Hubo $code429 respuestas 429 (semáforo de admisión)"
        $retryAfter = $false
        for ($i = 1; $i -le 6; $i++) {
            $headerFile = Join-Path $script:EvidenceDir "P6b-headers-$i.txt"
            if ((Test-Path $headerFile) -and (Select-String -LiteralPath $headerFile -Pattern '^retry-after:' -Quiet)) { $retryAfter = $true }
        }
        if ($retryAfter) { Write-TestLog '  ✔ El 429 incluye Retry-After' }
        else { Write-TestLog '  ✘ El 429 no incluye Retry-After'; $script:Failures++ }
    }
    else {
        $script:TestNote = 'no se observó 429: la dependencia falló demasiado rápido para saturar el semáforo'
        Write-TestLog "  ! $script:TestNote"
        if ($script:Failures -eq 0) { $script:TestState = 'WARN' }
    }
    Restore-Deployment
    Start-PortForward | Out-Null
}

function Test-P7 {
    if (-not (Test-NeedsKubernetes)) { return }
    if (-not (Start-PortForward)) { Write-TestLog '  ✘ port-forward no disponible'; $script:Failures++; return }
    $before = Get-RestartTotal
    Write-TestLog "Carga baja durante $script:StabilityDuration s (1 petición cada ~2 s; un POST /generar cada 5). Reinicios iniciales: $before"
    Invoke-Kubectl -KArgs @('top', 'pods') -AllowFailure | Set-Content -LiteralPath (Join-Path $script:EvidenceDir 'P7-top-inicio.txt') -Encoding UTF8
    $end = (Get-Date).AddSeconds($script:StabilityDuration)
    $lastReport = Get-Date
    $index = 0; $bad = 0; $total = 0
    $tally = @{}
    while ((Get-Date) -lt $end) {
        $index++
        switch ($index % 5) {
            0 { Invoke-Http 'POST' '/mantenimiento/generar?modo=paralelo' $script:GenerationBody }
            { $_ -in 1, 3 } { Invoke-Http 'GET' '/health' }
            default { Invoke-Http 'GET' '/mantenimiento/ordenes?limit=5' }
        }
        if ($script:HttpCode -eq '000') {
            Start-PortForward | Out-Null
            Invoke-Http 'GET' '/health'
        }
        if (-not $tally.ContainsKey($script:HttpCode)) { $tally[$script:HttpCode] = 0 }
        $tally[$script:HttpCode]++
        $total++
        if ($script:HttpCode -ne '200') { $bad++ }
        if (((Get-Date) - $lastReport).TotalSeconds -ge 60) {
            Write-TestLog "  … $total peticiones, $bad con error ($(Get-Date -Format 'HH:mm:ss'))"
            $lastReport = Get-Date
        }
        Start-Sleep -Seconds 2
    }
    $after = Get-RestartTotal
    Invoke-Kubectl -KArgs @('top', 'pods') -AllowFailure | Set-Content -LiteralPath (Join-Path $script:EvidenceDir 'P7-top-final.txt') -Encoding UTF8
    $summary = ($tally.Keys | ForEach-Object { "$_=$($tally[$_])" }) -join ' '
    Write-TestLog "  Códigos: $summary"
    Expect-Equal 'peticiones con código distinto de 200' 0 $bad
    Expect-Equal 'reinicios de pods durante la prueba' $before $after
    Expect-Equal 'réplicas listas al final' 2 (Get-ReadyReplicas)
    Invoke-KubectlLogged @('get', 'pods', '-l', $script:AppLabel, '-o', 'wide')
}

function Write-EnvironmentEvidence {
    $memory = 0
    try { $memory = [math]::Round((Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize / 1024) } catch {}
    $lines = @(
        "Fecha: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')",
        "Equipo local: $([Environment]::OSVersion.VersionString) | núcleos: $([Environment]::ProcessorCount) | RAM: $memory MiB",
        "Destino: $(if ($BaseUrl) { $BaseUrl.TrimEnd('/') } else { 'Floci EKS (port-forward a mantenimiento-svc)' })"
    )
    if (-not $script:NoK8s) {
        $lines += "DATA_SOURCE efectivo: $(if ($script:OriginalDataSource) { $script:OriginalDataSource } else { 'ConfigMap' })"
        $lines += Invoke-Kubectl -KArgs @('get', 'nodes', '-o', 'wide') -AllowFailure
        $lines += Invoke-Kubectl -KArgs @('get', 'deployments,pods,svc', '-o', 'wide') -AllowFailure
    }
    Write-Utf8 (Join-Path $script:EvidenceDir 'entorno.txt') ($lines -join "`n")
}

function Write-Summary {
    $summary = @(
        "# Resumen de pruebas — $(Get-Date -Format 'yyyy-MM-dd HH:mm')", '',
        '| ID | Resultado | Detalle | Evidencia |',
        '|---|---|---|---|'
    )
    foreach ($result in $script:Results) {
        $note = if ($result.Note) { $result.Note } else { '-' }
        $summary += "| $($result.Id) | $($result.State) | $note | evidencias/floci/$script:Stamp/$($result.File) |"
    }
    Write-Utf8 (Join-Path $script:EvidenceDir 'RESUMEN.md') ($summary -join "`n")
}

function Cleanup {
    Stop-PortForward
    if (-not $script:NoK8s) { Restore-Deployment }
}

try {
    if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) { Stop-WithError 'Falta curl.exe (incluido en Windows 10 y versiones posteriores).' }
    if (-not (New-Item -ItemType Directory -Force -Path $script:EvidenceDir)) { Stop-WithError "No se pudo crear $script:EvidenceDir." }
    $script:GenerationBody = '{"desde":"2026-11-01T00:00:00-05:00","hasta":"' +
        (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") +
        '","umbralRiesgo":50}'

    if ($script:NoK8s) {
        $script:Base = $BaseUrl.TrimEnd('/')
        Write-Host "Modo -BaseUrl: solo P1 y P2 contra $script:Base"
    }
    else {
        if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) { Stop-WithError 'Falta kubectl.' }
        if (-not (Test-Path $script:KubeconfigFile -PathType Leaf)) {
            Stop-WithError "No existe $script:KubeconfigFile. Ejecute primero .\scripts\floci-up.ps1"
        }
        try { Invoke-Kubectl -KArgs @('get', 'nodes') | Out-Null }
        catch { Stop-WithError 'El clúster no responde. Verifique que Floci esté arriba.' }
        if (Test-TcpPort $script:PortForwardPort) {
            Stop-WithError "El puerto $script:PortForwardPort ya está en uso. Cierre el proceso que lo usa y reintente."
        }
        $deployment = Get-DeploymentObject
        $envVars = Get-JsonValue $deployment 'spec.template.spec.containers.0.env'
        $dataSource = $envVars | Where-Object { $_.name -eq 'DATA_SOURCE' } | Select-Object -First 1
        $script:OriginalDataSource = if ($dataSource) { "$($dataSource.value)" } else { '' }
        if (-not (Start-PortForward)) { Stop-WithError 'No se pudo abrir el port-forward a mantenimiento-svc.' }
    }

    Write-EnvironmentEvidence
    Write-Host "Evidencia en: $script:EvidenceDir"
    Invoke-Test P1 'Endpoints y códigos de error' { Test-P1 }
    Invoke-Test P2 'Secuencial vs. paralelo (equivalencia de resultados)' { Test-P2 }
    Invoke-Test P3 'Réplicas y recuperación ante la caída de un pod' { Test-P3 }
    Invoke-Test P5 'Balanceo de carga entre réplicas' { Test-P5 }
    Invoke-Test P6 'Carga y dependencia caída (200/429/502)' { Test-P6 }
    Invoke-Test P7 'Estabilidad con carga baja sostenida' { Test-P7 }
    Invoke-Test P4 'Integración con otros equipos (modo http)' { Test-P4 }
    Write-Summary

    Write-Host "`n════════ RESUMEN ════════"
    $failCount = 0
    foreach ($result in $script:Results) {
        Write-Host ('  {0,-3} {1,-5} {2}' -f $result.Id, $result.State, $result.Note)
        if ($result.State -eq 'FAIL') { $failCount++ }
    }
    Write-Host "Evidencia: $script:EvidenceDir (RESUMEN.md, entorno.txt y logs por prueba)"
    if ($failCount -gt 0) {
        Write-Host "Hay $failCount prueba(s) fallida(s)." -ForegroundColor Red
        exit 1
    }
    exit 0
}
finally {
    Cleanup
}
