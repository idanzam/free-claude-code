<#
.SYNOPSIS
  Acceptance tests for the Docker deployment of FCC. Produces a JSON evidence file.

.DESCRIPTION
  Suites:
    functional  HTTP, authentication, Admin guard, endpoint and hardening checks (non-disruptive)
    lifecycle   Test A (service restart), Test B (container recreation) with persistence proof
    engine      Test C (Docker Engine restart via `docker desktop restart`) - disruptive to ALL
                containers on this Docker Desktop; run only when nothing else depends on Docker.
  No test sends prompts to a paid provider. Requests that reach the provider layer use the
  default model while no provider key is configured, so they stop at FCC's own 503 error.
#>
[CmdletBinding()]
param(
    [ValidateSet('functional', 'lifecycle', 'engine', 'all')]
    [string]$Suite = 'functional'
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$Container = 'source-dev-fcc-app'
$Base = 'http://127.0.0.1:8082'
$Ops = Join-Path $PSScriptRoot 'fcc.ps1'
$ReportDir = Join-Path $env:USERPROFILE '.fcc-docker\reports'
$TokenFile = Join-Path $env:USERPROFILE '.fcc-docker\secrets\proxy-auth-token.txt'
$Token = (Get-Content -Raw $TokenFile).Trim()
$Work = Join-Path $env:TEMP ("fcc-acceptance-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Work | Out-Null
$Results = New-Object System.Collections.Generic.List[object]

function Add-Result([string]$Id, [string]$Name, [bool]$Pass, [string]$Evidence) {
    $r = [pscustomobject]@{ id = $Id; name = $Name; result = $(if ($Pass) { 'PASS' } else { 'FAIL' }); evidence = $Evidence.Replace($Token, '<token>') }
    $Results.Add($r)
    $color = if ($Pass) { 'Green' } else { 'Red' }
    Write-Host ("[{0}] {1} {2} - {3}" -f $r.result, $Id, $Name, $r.evidence) -ForegroundColor $color
}

function Invoke-Http {
    # Returns @{ code; body } using curl.exe (no PowerShell exception handling on 4xx/5xx).
    param([string]$Path, [string]$Method = 'GET', [string]$Json, [hashtable]$Headers = @{}, [switch]$Stream, [int]$MaxTime = 30)
    $curlArgs = @('-s', '-m', "$MaxTime", '-X', $Method, '-w', "`n%{http_code}")
    if ($Stream) { $curlArgs += '-N' }
    foreach ($k in $Headers.Keys) { $curlArgs += @('-H', "${k}: $($Headers[$k])") }
    if ($Json) {
        $f = Join-Path $Work ([guid]::NewGuid().ToString('N') + '.json')
        [IO.File]::WriteAllText($f, $Json)
        $curlArgs += @('-H', 'content-type: application/json', '--data-binary', "@$f")
    }
    $out = & curl.exe @curlArgs "$Base$Path"
    $lines = @($out)
    return @{ code = [int]$lines[-1]; body = (($lines | Select-Object -SkipLast 1) -join "`n") }
}

function Get-StateFingerprint {
    $fp = docker exec $Container python /opt/fcc/fcc_state_archive.py fingerprint /home/fcc/.fcc
    return ($fp -join '')
}

$auth = @{ Authorization = "Bearer $Token" }
$model = 'nvidia_nim/nvidia/nemotron-3-ultra-550b-a55b'
$msgBody = '{"model":"' + $model + '","max_tokens":16,"messages":[{"role":"user","content":"ping"}]}'

function Invoke-FunctionalSuite {
    $r = Invoke-Http '/health'
    Add-Result 'F01' 'HTTP connectivity /health' ($r.code -eq 200 -and $r.body -match 'healthy') "HTTP $($r.code) $($r.body)"

    $listeners = Get-NetTCPConnection -State Listen -LocalPort 8082 -ErrorAction SilentlyContinue
    $nonLoop = @($listeners | Where-Object { $_.LocalAddress -notin @('127.0.0.1', '::1') })
    $lanCodes = Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' } |
        ForEach-Object { "$($_.IPAddress)=$(& curl.exe -s -m 3 -o NUL -w '%{http_code}' "http://$($_.IPAddress):8082/health")" }
    $lanOpen = @($lanCodes | Where-Object { $_ -notmatch '=000$' })
    Add-Result 'F02' 'Host exposure is loopback-only' ($listeners -and $nonLoop.Count -eq 0 -and $lanOpen.Count -eq 0) ("listeners=" + (($listeners | ForEach-Object { "$($_.LocalAddress):$($_.LocalPort)" }) -join ',') + "; non-loopback probes: " + ($lanCodes -join ', '))

    $r = Invoke-Http '/admin'
    Add-Result 'F03' 'Admin UI loads from the workstation' ($r.code -eq 200 -and $r.body -match '<html') "HTTP $($r.code), $($r.body.Length) bytes"
    $r = Invoke-Http '/admin/api/status'
    $st = $r.body | ConvertFrom-Json
    Add-Result 'F04' 'Admin status API' ($r.code -eq 200 -and $st.status -eq 'running' -and $st.port -eq 8082) "HTTP $($r.code) status=$($st.status) port=$($st.port) model=$($st.model)"
    $r = Invoke-Http '/admin/api/status' -Headers @{ Host = 'evil.example' }
    Add-Result 'F05' 'Admin rejects non-local Host header (DNS rebinding guard)' ($r.code -eq 403) "HTTP $($r.code) $($r.body)"
    $r = Invoke-Http '/admin/api/status' -Headers @{ Origin = 'http://evil.example' }
    Add-Result 'F06' 'Admin rejects cross-site Origin' ($r.code -eq 403) "HTTP $($r.code) $($r.body)"

    $r = Invoke-Http '/v1/models'
    Add-Result 'F07' 'API without token is rejected' ($r.code -eq 401) "HTTP $($r.code) $($r.body)"
    $r = Invoke-Http '/v1/models' -Headers @{ Authorization = 'Bearer not-the-token' }
    Add-Result 'F08' 'API with wrong token is rejected' ($r.code -eq 401) "HTTP $($r.code)"
    $r = Invoke-Http '/v1/models?view=messages' -Headers $auth
    $count = if ($r.code -eq 200) { @(($r.body | ConvertFrom-Json).data).Count } else { 0 }
    Add-Result 'F09' 'Model discovery /v1/models with token' ($r.code -eq 200 -and $count -gt 0) "HTTP $($r.code), $count models advertised"

    foreach ($case in @(
            @{ id = 'F10'; path = '/v1/messages'; body = $msgBody },
            @{ id = 'F11'; path = '/v1/chat/completions'; body = '{"model":"' + $model + '","messages":[{"role":"user","content":"ping"}]}' },
            @{ id = 'F12'; path = '/v1/responses'; body = '{"model":"' + $model + '","input":"ping"}' })) {
        $u = Invoke-Http $case.path -Method POST -Json $case.body
        $a = Invoke-Http $case.path -Method POST -Json $case.body -Headers $auth
        $structured = $false
        try { $e = $a.body | ConvertFrom-Json; $structured = [bool]($e.error) } catch { }
        Add-Result $case.id "POST $($case.path): auth enforced, structured provider error" ($u.code -eq 401 -and $a.code -eq 503 -and $structured) "unauth HTTP $($u.code); auth HTTP $($a.code) $($a.body)"
    }
    $r = Invoke-Http '/v1/messages' -Method POST -Json $msgBody -Headers @{ 'x-api-key' = $Token; 'anthropic-version' = '2023-06-01' }
    Add-Result 'F13' 'Anthropic x-api-key authentication accepted' ($r.code -eq 503) "HTTP $($r.code) (503 = passed auth, no provider key)"
    $r = Invoke-Http '/v1/messages/count_tokens' -Method POST -Json ('{"model":"' + $model + '","messages":[{"role":"user","content":"hello world"}]}') -Headers $auth
    Add-Result 'F14' 'Local token counting (no provider needed)' ($r.code -eq 200 -and $r.body -match 'input_tokens') "HTTP $($r.code) $($r.body)"
    $r = Invoke-Http '/v1/messages' -Method POST -Stream -Json ('{"model":"' + $model + '","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"ping"}]}') -Headers $auth
    Add-Result 'F15' 'Streaming request without provider returns a structured error' ($r.code -eq 503 -and $r.body -match '"type":"error"') "HTTP $($r.code) $($r.body)"

    $h = docker inspect $Container --format '{{.Config.User}}|{{.HostConfig.ReadonlyRootfs}}|{{.HostConfig.Privileged}}|{{json .HostConfig.CapDrop}}|{{.HostConfig.NetworkMode}}|{{json .HostConfig.SecurityOpt}}|{{json .HostConfig.PortBindings}}|{{.HostConfig.RestartPolicy.Name}}'
    $mounts = docker inspect $Container --format '{{range .Mounts}}{{.Type}}:{{.Source}}->{{.Destination}};{{end}}'
    $ok = ($h -match '^10001:10001\|true\|false\|\["ALL"\]\|source-dev-fcc-net\|.*no-new-privileges.*\|.*"HostIp":"127\.0\.0\.1".*\|unless-stopped$') -and ($mounts -notmatch 'docker\.sock') -and ($mounts -notmatch 'bind:')
    Add-Result 'F16' 'Container hardening (non-root, RO rootfs, no caps, no socket, loopback ports)' $ok "$h ; mounts=$mounts"
    $findPid = 'import os;print(next(p for p in os.listdir("/proc") if p.isdigit() and open("/proc/%s/cmdline" % p,"rb").read().startswith(b"python\0/opt/fcc/fcc_container_entrypoint")))'
    $appPid = (docker exec $Container python -c $findPid.Replace('"', '\"') | Select-Object -First 1)
    $status = @(docker exec $Container cat "/proc/$appPid/status") | Where-Object { $_ -match '^(Uid|CapEff|CapBnd|NoNewPrivs):' }
    $text = ($status -join '; ') -replace '\s+', ' '
    Add-Result 'F17' 'FCC process runs with no capabilities and NoNewPrivs' ($text -match 'CapEff: 0+;' -and $text -match 'NoNewPrivs: 1' -and $text -match 'Uid: 10001') "pid=$appPid $text"
}

function Invoke-LifecycleSuite {
    $before = Get-StateFingerprint
    $id0 = docker inspect $Container --format '{{.Id}}'
    $inst0 = (Invoke-Http '/admin/api/status').body | ConvertFrom-Json

    & $Ops restart | Out-Null
    $after = Get-StateFingerprint
    $inst1 = (Invoke-Http '/admin/api/status').body | ConvertFrom-Json
    $auth1 = (Invoke-Http '/v1/models').code
    Add-Result 'L01' 'Test A: service restart keeps config and serves' ($before -eq $after -and $inst1.status -eq 'running' -and $inst1.instance_id -ne $inst0.instance_id -and $auth1 -eq 401) "fingerprint equal=$($before -eq $after); new instance=$($inst1.instance_id -ne $inst0.instance_id); unauth=$auth1"

    & $Ops recreate | Out-Null
    $id2 = docker inspect $Container --format '{{.Id}}'
    $after2 = Get-StateFingerprint
    $code2 = (Invoke-Http '/v1/models?view=messages' -Headers $auth).code
    $auth2 = (Invoke-Http '/v1/models').code
    Add-Result 'L02' 'Test B: container recreation keeps state, no reconfiguration' ($id2 -ne $id0 -and $before -eq $after2 -and $code2 -eq 200 -and $auth2 -eq 401) "container id changed=$($id2 -ne $id0); fingerprint equal=$($before -eq $after2); token works=$code2; unauth=$auth2"
    $n = @(docker ps -a --filter 'label=com.docker.compose.project=source-dev-fcc' --format '{{.Names}}').Count
    Add-Result 'L03' 'No duplicate FCC instances' ($n -eq 1) "$n container(s) in project"
}

function Invoke-EngineSuite {
    $before = Get-StateFingerprint
    $others = @(docker ps --format '{{.Names}}' | Where-Object { $_ -ne $Container })
    if ($others.Count -gt 0) { throw "Refusing Docker Engine restart: other running containers: $($others -join ', ')" }
    $t0 = Get-Date
    docker desktop restart 2>&1 | Out-Null
    # Wait for the engine, then for Docker's own health status (no fixed sleeps).
    $deadline = (Get-Date).AddMinutes(5)
    do { Start-Sleep 2; docker info --format '{{.ServerVersion}}' 2>$null | Out-Null } while ($LASTEXITCODE -ne 0 -and (Get-Date) -lt $deadline)
    do { Start-Sleep 2; $h = docker inspect $Container --format '{{.State.Health.Status}}' 2>$null } while ($h -ne 'healthy' -and (Get-Date) -lt $deadline)
    $elapsed = [int]((Get-Date) - $t0).TotalSeconds
    $after = Get-StateFingerprint
    $started = docker inspect $Container --format '{{.State.StartedAt}}'
    $n = @(docker ps --filter 'label=com.docker.compose.project=source-dev-fcc' --format '{{.Names}}').Count
    $code = (Invoke-Http '/v1/models?view=messages' -Headers $auth).code
    Add-Result 'E01' 'Test C: FCC resumes automatically after Docker Engine restart' ($h -eq 'healthy' -and $before -eq $after -and $n -eq 1 -and $code -eq 200) "healthy after ${elapsed}s; StartedAt=$started; fingerprint equal=$($before -eq $after); running instances=$n; token works=$code"
}

try {
    if ($Suite -in 'functional', 'all') { Invoke-FunctionalSuite }
    if ($Suite -in 'lifecycle', 'all') { Invoke-LifecycleSuite }
    if ($Suite -in 'engine') { Invoke-EngineSuite }
} finally {
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$file = Join-Path $ReportDir "acceptance-$Suite-$stamp.json"
$Results | ConvertTo-Json -Depth 4 | Set-Content -Path $file -Encoding UTF8
$failed = @($Results | Where-Object result -ne 'PASS').Count
Write-Host "`n$($Results.Count - $failed)/$($Results.Count) passed. Evidence: $file"
if ($failed -gt 0) { exit 1 }
