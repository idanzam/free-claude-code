<#
.SYNOPSIS
  Operate the owner's Docker deployment of Free Claude Code (Compose project "source-dev-fcc").

.DESCRIPTION
  Single entry point for build, lifecycle, diagnostics, authentication, backup and restore.
  It only ever touches resources named source-dev-fcc* and files under $HOME\.fcc-docker.
  It never prunes, never removes the live data volume, and never prints secrets.

.EXAMPLE
  .\deploy\windows\fcc.ps1 status
  .\deploy\windows\fcc.ps1 diagnose
  .\deploy\windows\fcc.ps1 backup
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('build', 'up', 'stop', 'down', 'restart', 'recreate', 'status', 'logs', 'diagnose',
        'enable-auth', 'copy-token', 'rotate-token', 'backup', 'restore-test', 'restore',
        'rollback', 'quality', 'version', 'help')]
    [string]$Command = 'help',
    [string]$Archive,
    [int]$Tail = 200,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- constants
$Project       = 'source-dev-fcc'
$ContainerName = 'source-dev-fcc-app'
$VolumeName    = 'source-dev-fcc-data'
$ImageRepo     = 'source-dev-fcc/fcc'
$HostPort      = if ($env:FCC_HOST_PORT) { [int]$env:FCC_HOST_PORT } else { 8082 }
$BaseUrl       = "http://127.0.0.1:$HostPort"
$RepoRoot      = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$ComposeFile   = Join-Path $RepoRoot 'deploy\docker\compose.yaml'
$StateRoot     = Join-Path $env:USERPROFILE '.fcc-docker'
$SecretsDir    = Join-Path $StateRoot 'secrets'
$BackupDir     = Join-Path $StateRoot 'backups'
$ReportDir     = Join-Path $StateRoot 'reports'
$TokenFile     = Join-Path $SecretsDir 'proxy-auth-token.txt'

# ---------------------------------------------------------------- helpers
function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }

function Invoke-Native {
    # Run a native command, capture stdout+stderr as text, fail on non-zero exit.
    param([string]$File, [string[]]$Arguments, [switch]$AllowFailure)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $File @Arguments 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "$File $($Arguments -join ' ') failed (exit $code):`n$($output -join "`n")"
    }
    return $output
}

function Protect-Directory([string]$Path) {
    # Owner-only ACL on FCC's own host directory: current user + SYSTEM, no inheritance.
    if (-not (Test-Path $Path)) { New-Item -ItemType Directory -Path $Path | Out-Null }
    $user = "$env:USERDOMAIN\$env:USERNAME"
    $null = Invoke-Native icacls @($Path, '/inheritance:r', '/grant:r', "${user}:(OI)(CI)F", '/grant:r', 'SYSTEM:(OI)(CI)F', '/Q')
}

function Initialize-StateRoot {
    foreach ($dir in @($StateRoot, $SecretsDir, $BackupDir, $ReportDir)) { Protect-Directory $dir }
}

function Get-SourceVersion {
    # PEP 440 version derived from git: exact tag => 6.19.73, otherwise 6.19.73+fork.N.gSHA
    $describe = @(Invoke-Native git @('-C', $RepoRoot, 'describe', '--tags', '--long', '--match', 'v[0-9]*'))[0].Trim()
    if ($describe -notmatch '^v(?<ver>\d+\.\d+\.\d+)-(?<n>\d+)-g(?<sha>[0-9a-f]+)$') { throw "Unexpected git describe output: $describe" }
    if ($Matches.n -eq '0') { return $Matches.ver }
    return "$($Matches.ver)+fork.$($Matches.n).g$($Matches.sha)"
}

function Get-ImageLabel([string]$Ref, [string]$Name) {
    # Read labels as JSON: Windows PowerShell 5.1 strips quotes inside native arguments,
    # so Go templates such as {{index .Config.Labels "x"}} cannot be passed reliably.
    $raw = Invoke-Native docker @('image', 'inspect', $Ref, '--format', '{{json .Config.Labels}}') -AllowFailure
    if ($LASTEXITCODE -ne 0) { return $null }
    $labels = ($raw -join '') | ConvertFrom-Json
    if ($labels -and ($labels.PSObject.Properties.Name -contains $Name)) { return $labels.$Name }
    return $null
}

function Set-ComposeEnvironment {
    # compose.yaml interpolates these; for non-build commands use the running image's labels.
    $env:COMPOSE_PROJECT_NAME = $Project
    if (-not $env:FCC_VERSION) {
        $env:FCC_VERSION = Get-ImageLabel "${ImageRepo}:current" 'org.opencontainers.image.version'
        if (-not $env:FCC_VERSION) { $env:FCC_VERSION = 'unbuilt' }
    }
    if (-not $env:FCC_IMAGE) { $env:FCC_IMAGE = "${ImageRepo}:current" }
}

function Invoke-Compose([string[]]$Arguments, [switch]$AllowFailure) {
    Set-ComposeEnvironment
    return Invoke-Native docker (@('compose', '-f', $ComposeFile, '--project-name', $Project) + $Arguments) -AllowFailure:$AllowFailure
}

function Test-ImageExists([string]$Ref) {
    $null = Invoke-Native docker @('image', 'inspect', $Ref) -AllowFailure
    return ($LASTEXITCODE -eq 0)
}

function Get-ContainerState {
    $raw = Invoke-Native docker @('inspect', $ContainerName, '--format', '{{json .State}}') -AllowFailure
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($raw -join '' | ConvertFrom-Json)
}

function Wait-Healthy([int]$TimeoutSeconds = 120) {
    # Event-driven wait on Docker's own health status rather than fixed sleeps.
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $state = Get-ContainerState
        if ($state -and $state.Health -and $state.Health.Status -eq 'healthy') { return $true }
        if ($state -and $state.Status -eq 'exited') { throw "Container exited (code $($state.ExitCode)). Run: fcc.ps1 logs" }
        Start-Sleep -Milliseconds 500
    }
    throw "Container did not become healthy within $TimeoutSeconds s. Run: fcc.ps1 diagnose"
}

function Get-ProxyToken {
    if (-not (Test-Path $TokenFile)) { throw "No proxy token yet. Run: fcc.ps1 enable-auth" }
    return (Get-Content -Raw -Path $TokenFile).Trim()
}

function Invoke-AdminApply([hashtable]$Values) {
    # Admin API is loopback-only by design (FCC api/admin_security.py); reachable here via the relay.
    $body = @{ values = $Values } | ConvertTo-Json -Compress
    $resp = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$BaseUrl/admin/api/config/apply" -ContentType 'application/json' -Body $body
    return ($resp.Content | ConvertFrom-Json)
}

function Invoke-InImage([string[]]$DockerRunArgs, [string[]]$CommandArgs) {
    # One-shot helper container from the current FCC image: no network, same hardening.
    $base = @('run', '--rm', '--network', 'none', '--read-only', '--cap-drop', 'ALL',
        '--security-opt', 'no-new-privileges:true', '--user', '10001:10001',
        '--tmpfs', '/tmp:rw,size=256m,uid=10001,gid=10001,mode=1700',
        '--entrypoint', 'python')
    return Invoke-Native docker ($base + $DockerRunArgs + @("${ImageRepo}:current") + $CommandArgs)
}

# ---------------------------------------------------------------- commands
function Invoke-Build {
    Initialize-StateRoot
    $version = Get-SourceVersion
    $sha = @(Invoke-Native git @('-C', $RepoRoot, 'rev-parse', 'HEAD'))[0].Trim()
    $dirty = @(Invoke-Native git @('-C', $RepoRoot, 'status', '--porcelain', '--untracked-files=no'))
    if ($dirty.Count -gt 0 -and ($dirty -join '').Trim()) {
        if (-not $Force) { throw "Working tree has uncommitted changes; commit first or pass -Force." }
        $sha = "$sha-dirty"
    }
    $tag = "${ImageRepo}:$($version -replace '\+', '_')"
    if (Test-ImageExists "${ImageRepo}:current") {
        Write-Step "Keeping the current image as ${ImageRepo}:previous for rollback"
        $null = Invoke-Native docker @('tag', "${ImageRepo}:current", "${ImageRepo}:previous")
    }
    Write-Step "Building $tag from $sha"
    $env:FCC_VERSION = $version
    $env:FCC_GIT_SHA = $sha
    $env:FCC_IMAGE = $tag
    Invoke-Compose @('build', '--pull') | Select-Object -Last 5 | ForEach-Object { Write-Host $_ }
    $null = Invoke-Native docker @('tag', $tag, "${ImageRepo}:current")
    # Later commands in this session must run the :current tag, not the versioned build tag.
    Remove-Item Env:FCC_IMAGE, Env:FCC_VERSION, Env:FCC_GIT_SHA -ErrorAction SilentlyContinue
    Write-Host "Built $tag (also tagged :current)."
}

function Invoke-Up {
    Initialize-StateRoot
    if (-not (Test-ImageExists "${ImageRepo}:current")) { throw "No image. Run: fcc.ps1 build" }
    Invoke-Compose @('up', '-d', '--no-build', '--remove-orphans') | ForEach-Object { Write-Host $_ }
    $null = Wait-Healthy
    Write-Host "FCC is healthy at $BaseUrl (Admin: $BaseUrl/admin)"
}

function Invoke-Status {
    $state = Get-ContainerState
    if (-not $state) { Write-Host 'Container not created.'; return }
    $restarts = @(Invoke-Native docker @('inspect', $ContainerName, '--format', '{{.RestartCount}}'))[0]
    $image = @(Invoke-Native docker @('inspect', $ContainerName, '--format', '{{.Config.Image}}'))[0]
    [pscustomobject]@{
        Container = $ContainerName; Status = $state.Status
        Health = if ($state.Health) { $state.Health.Status } else { 'n/a' }
        StartedAt = $state.StartedAt; RestartCount = $restarts; OOMKilled = $state.OOMKilled
        Image = $image; Url = $BaseUrl
    } | Format-List
}

function Invoke-Diagnose {
    Initialize-StateRoot
    $secrets = @()
    if (Test-Path $TokenFile) { $secrets += (Get-ProxyToken) }
    $lines = New-Object System.Collections.Generic.List[string]
    function Add-Section([string]$Title, $Content) {
        $lines.Add(''); $lines.Add("## $Title")
        foreach ($l in @($Content)) { $lines.Add("$l") }
    }
    $lines.Add("# FCC diagnostic report ($(Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK'))")
    Add-Section 'Host' @("Computer: $env:COMPUTERNAME", "OS: $((Get-CimInstance Win32_OperatingSystem).Caption) $([Environment]::OSVersion.Version)")
    Add-Section 'Docker' @(Invoke-Native docker @('version', '--format', 'Client {{.Client.Version}} / Server {{.Server.Version}} ({{.Server.Os}}/{{.Server.Arch}})') -AllowFailure)
    Add-Section 'Compose' @(Invoke-Native docker @('compose', 'version') -AllowFailure)
    Add-Section 'Repository' @(
        "Branch: $(@(Invoke-Native git @('-C', $RepoRoot, 'rev-parse', '--abbrev-ref', 'HEAD'))[0])",
        "HEAD: $(@(Invoke-Native git @('-C', $RepoRoot, 'rev-parse', 'HEAD'))[0])")
    $state = Get-ContainerState
    if ($state) {
        $ci = @(Invoke-Native docker @('inspect', $ContainerName)) -join '' | ConvertFrom-Json
        $ci = @($ci)[0]; $hc = $ci.HostConfig; $labels = $ci.Config.Labels
        Add-Section 'Container' @(
            "Status=$($ci.State.Status) Health=$(if ($ci.State.Health) { $ci.State.Health.Status }) StartedAt=$($ci.State.StartedAt) RestartCount=$($ci.RestartCount) OOMKilled=$($ci.State.OOMKilled) ExitCode=$($ci.State.ExitCode)",
            "Image=$($ci.Config.Image) ImageId=$($ci.Image)",
            "Version=$($labels.'org.opencontainers.image.version') Revision=$($labels.'org.opencontainers.image.revision')",
            "RestartPolicy=$($hc.RestartPolicy.Name) ReadOnly=$($hc.ReadonlyRootfs) Privileged=$($hc.Privileged) CapDrop=$($hc.CapDrop -join ',') User=$($ci.Config.User) Memory=$($hc.Memory) NanoCpus=$($hc.NanoCpus) PidsLimit=$($hc.PidsLimit)",
            "Ports=$($hc.PortBindings | ConvertTo-Json -Compress)")
        if ($state.Health) {
            Add-Section 'Recent health checks' ($state.Health.Log | Select-Object -Last 5 | ForEach-Object { "$($_.Start) exit=$($_.ExitCode)" })
        }
        Add-Section 'Resource usage' @(Invoke-Native docker @('stats', '--no-stream', '--format', 'CPU={{.CPUPerc}} Mem={{.MemUsage}} ({{.MemPerc}}) PIDs={{.PIDs}} Net={{.NetIO}}', $ContainerName) -AllowFailure)
        Add-Section 'Volume' @(Invoke-Native docker @('volume', 'inspect', $VolumeName, '--format', 'Name={{.Name}} Driver={{.Driver}} Created={{.CreatedAt}}') -AllowFailure)
        try {
            $health = Invoke-RestMethod -Uri "$BaseUrl/health" -TimeoutSec 5
            Add-Section 'HTTP /health' ($health | ConvertTo-Json -Compress)
            $status = Invoke-RestMethod -Uri "$BaseUrl/admin/api/status" -TimeoutSec 5
            Add-Section 'FCC status' @(
                "status=$($status.status) model=$($status.model) provider=$($status.provider) host=$($status.host) port=$($status.port)",
                "providers: " + (($status.provider_status | ForEach-Object { "$($_.provider_id)=$($_.status)" }) -join ', '))
        } catch { Add-Section 'HTTP checks' "FAILED: $($_.Exception.Message)" }
        Add-Section 'fcc-doctor (summary)' @(Invoke-Native docker @('exec', $ContainerName, 'fcc-doctor') -AllowFailure |
                Select-String -Pattern '"version"|"status"|"source"|"python_version"|"configured": true' | Select-Object -First 40 | ForEach-Object { $_.Line.Trim() })
        Add-Section 'Recent warnings/errors (container log)' @(Invoke-Native docker @('logs', '--tail', '400', $ContainerName) -AllowFailure |
                Select-String -Pattern 'ERROR|WARN|Traceback|CRITICAL' | Select-Object -Last 20 | ForEach-Object { $_.Line })
    } else { Add-Section 'Container' 'not created' }
    # Defense in depth: redact any known secret and anything that looks like a bearer/API key.
    $text = $lines -join "`r`n"
    foreach ($s in $secrets) { if ($s) { $text = $text.Replace($s, '<redacted:proxy-token>') } }
    $text = [regex]::Replace($text, '(?i)(bearer\s+|sk-[a-z0-9_-]{4}|nvapi-)[A-Za-z0-9._\-]{8,}', '$1<redacted>')
    $file = Join-Path $ReportDir ("diagnose-{0}.md" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Set-Content -Path $file -Value $text -Encoding UTF8
    Write-Host $text
    Write-Host "`nReport saved to $file"
}

function Invoke-EnableAuth([switch]$Rotate) {
    Initialize-StateRoot
    if ($Rotate -or -not (Test-Path $TokenFile)) {
        $bytes = New-Object byte[] 32
        [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
        $token = 'fcc_' + ([Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_'))
        Set-Content -Path $TokenFile -Value $token -NoNewline -Encoding ASCII
        $null = Invoke-Native icacls @($TokenFile, '/inheritance:r', '/grant:r', "$env:USERDOMAIN\${env:USERNAME}:F", '/grant:r', 'SYSTEM:F', '/Q')
        Write-Step "Generated a new proxy token in $TokenFile (owner-only ACL)"
    }
    $token = Get-ProxyToken
    Write-Step 'Applying PROXY_AUTH_ENABLED=true and the token through the Admin API'
    $null = Invoke-AdminApply @{ PROXY_AUTH_ENABLED = $true; ANTHROPIC_AUTH_TOKEN = $token }
    # FCC restarts its server in-process for restart_required settings; wait for it to answer with auth.
    $deadline = (Get-Date).AddSeconds(60)
    do {
        Start-Sleep -Milliseconds 500
        $code = (& curl.exe -s -o NUL -w '%{http_code}' "$BaseUrl/v1/models")
    } while ($code -ne '401' -and (Get-Date) -lt $deadline)
    if ($code -ne '401') { throw "Authentication did not take effect (unauthenticated /v1/models returned $code)." }
    Write-Host 'Proxy authentication is enabled. Use fcc.ps1 copy-token to put the token on the clipboard.'
}

function Invoke-Backup {
    Initialize-StateRoot
    if (-not (Test-ImageExists "${ImageRepo}:current")) { throw 'No image to run the backup helper.' }
    $name = 'fcc-state-{0}.tar.gz' -f (Get-Date -Format 'yyyyMMdd-HHmmss')
    Write-Step "Backing up volume $VolumeName to $BackupDir\$name"
    # Read-only volume mount: the backup can never modify live state.
    $out = Invoke-InImage @('-v', "${VolumeName}:/state:ro", '-v', "${BackupDir}:/backup") @('/opt/fcc/fcc_state_archive.py', 'backup', '/state', "/backup/$name")
    $out | ForEach-Object { Write-Host $_ }
    $hash = (Get-FileHash -Algorithm SHA256 -Path (Join-Path $BackupDir $name)).Hash
    Set-Content -Path (Join-Path $BackupDir "$name.sha256") -Value "$hash  $name" -Encoding ASCII
    Write-Host "Backup complete: $BackupDir\$name (sha256 $hash)"
    return (Join-Path $BackupDir $name)
}

function Resolve-Archive {
    if ($Archive) { return (Resolve-Path $Archive).Path }
    $latest = Get-ChildItem -Path $BackupDir -Filter 'fcc-state-*.tar.gz' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) { throw "No backups in $BackupDir" }
    return $latest.FullName
}

function Test-ArchiveChecksum([string]$Path) {
    $sidecar = "$Path.sha256"
    if (Test-Path $sidecar) {
        $expected = ((Get-Content $sidecar -Raw).Trim() -split '\s+')[0]
        if ((Get-FileHash -Algorithm SHA256 -Path $Path).Hash -ne $expected) { throw "Archive checksum mismatch: $Path" }
    }
}

function Invoke-RestoreTest {
    # Restores into a disposable volume and boots a disposable container; live state is untouched.
    $path = Resolve-Archive
    Test-ArchiveChecksum $path
    $dir = Split-Path $path -Parent; $file = Split-Path $path -Leaf
    $stamp = Get-Date -Format 'yyyyMMddHHmmss'
    $tVolume = "source-dev-fcc-restoretest-$stamp"
    $tContainer = "source-dev-fcc-restoretest-$stamp"
    $tPort = 18183
    $result = [ordered]@{ archive = $file; restored = $false; healthy = $false; config_matches_live = $false; auth_enforced = $null }
    try {
        $null = Invoke-Native docker @('volume', 'create', '--label', 'dev.source.fcc.role=restore-test', $tVolume)
        Write-Step "Restoring $file into disposable volume $tVolume"
        # Mount at the image's ~/.fcc so Docker seeds the new volume with fcc (10001) ownership.
        Invoke-InImage @('-v', "${tVolume}:/home/fcc/.fcc", '-v', "${dir}:/backup:ro") @('/opt/fcc/fcc_state_archive.py', 'restore', "/backup/$file", '/home/fcc/.fcc') | ForEach-Object { Write-Host $_ }
        $result.restored = $true
        Write-Step "Booting disposable container on 127.0.0.1:$tPort"
        $null = Invoke-Native docker @('run', '-d', '--name', $tContainer, '--label', 'dev.source.fcc.role=restore-test',
            '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges:true', '--init',
            '--tmpfs', '/tmp:rw,noexec,nosuid,size=256m,uid=10001,gid=10001,mode=1700',
            '--tmpfs', '/home/fcc/.cache:rw,noexec,nosuid,size=64m,uid=10001,gid=10001,mode=0700',
            '-e', 'HOST=127.0.0.1', '-e', 'PORT=8082', '-e', 'FCC_RELAY_PORT=18082', '-e', 'FCC_OPEN_BROWSER=false',
            '-v', "${tVolume}:/home/fcc/.fcc", '-p', "127.0.0.1:${tPort}:18082", "${ImageRepo}:current")
        $deadline = (Get-Date).AddSeconds(120)
        do {
            Start-Sleep -Milliseconds 500
            $h = @(Invoke-Native docker @('inspect', $tContainer, '--format', '{{.State.Health.Status}}') -AllowFailure)[0]
        } while ($h -ne 'healthy' -and (Get-Date) -lt $deadline)
        $result.healthy = ($h -eq 'healthy')
        $fpLive = (Invoke-InImage @('-v', "${VolumeName}:/state:ro") @('/opt/fcc/fcc_state_archive.py', 'fingerprint', '/state')) -join ''
        $fpTest = @(Invoke-Native docker @('exec', $tContainer, 'python', '/opt/fcc/fcc_state_archive.py', 'fingerprint', '/home/fcc/.fcc')) -join ''
        $live = ($fpLive | ConvertFrom-Json).env_keys; $test = ($fpTest | ConvertFrom-Json).env_keys
        $result.config_matches_live = (($live | ConvertTo-Json -Compress) -eq ($test | ConvertTo-Json -Compress))
        $result.auth_enforced = ((& curl.exe -s -o NUL -w '%{http_code}' "http://127.0.0.1:$tPort/v1/models") -eq '401')
    } finally {
        Write-Step 'Removing disposable restore-test resources (by exact name)'
        $null = Invoke-Native docker @('rm', '-f', $tContainer) -AllowFailure
        $null = Invoke-Native docker @('volume', 'rm', $tVolume) -AllowFailure
    }
    $json = $result | ConvertTo-Json
    Set-Content -Path (Join-Path $ReportDir "restore-test-$stamp.json") -Value $json -Encoding UTF8
    Write-Host $json
    if (-not ($result.restored -and $result.healthy -and $result.config_matches_live)) { throw 'Restore test FAILED.' }
}

function Invoke-Restore {
    # Replaces LIVE state. Requires -Force; takes a safety backup first.
    if (-not $Force) { throw 'restore replaces live FCC state. Re-run with -Force (a safety backup is taken first).' }
    $path = Resolve-Archive
    Test-ArchiveChecksum $path
    $dir = Split-Path $path -Parent; $file = Split-Path $path -Leaf
    $safety = Invoke-Backup
    Write-Step 'Stopping FCC'
    Invoke-Compose @('stop') | Out-Null
    $stamp = Get-Date -Format 'yyyyMMddHHmmss'
    $staging = "source-dev-fcc-restore-$stamp"
    try {
        $null = Invoke-Native docker @('volume', 'create', $staging)
        Invoke-InImage @('-v', "${staging}:/home/fcc/.fcc", '-v', "${dir}:/backup:ro") @('/opt/fcc/fcc_state_archive.py', 'restore', "/backup/$file", '/home/fcc/.fcc') | ForEach-Object { Write-Host $_ }
        Write-Step "Replacing contents of $VolumeName (archive verified in staging first)"
        $null = Invoke-Native docker @('run', '--rm', '--network', 'none', '--user', '10001:10001', '--entrypoint', 'sh',
            '-v', "${VolumeName}:/live", '-v', "${staging}:/staging:ro", "${ImageRepo}:current",
            '-c', 'find /live -mindepth 1 -delete && cp -a /staging/. /live/')
    } finally {
        $null = Invoke-Native docker @('volume', 'rm', $staging) -AllowFailure
    }
    Invoke-Up
    Write-Host "Restored $file. Safety backup of the replaced state: $safety"
}

function Invoke-Rollback {
    if (-not (Test-ImageExists "${ImageRepo}:previous")) { throw 'No :previous image to roll back to.' }
    $cur = @(Invoke-Native docker @('image', 'inspect', "${ImageRepo}:current", '--format', '{{.Id}}'))[0]
    $prev = @(Invoke-Native docker @('image', 'inspect', "${ImageRepo}:previous", '--format', '{{.Id}}'))[0]
    Write-Step "Rolling back image :current ($cur) -> :previous ($prev)"
    $null = Invoke-Native docker @('tag', "${ImageRepo}:current", "${ImageRepo}:rolled-back")
    $null = Invoke-Native docker @('tag', "${ImageRepo}:previous", "${ImageRepo}:current")
    $env:FCC_VERSION = $null
    Invoke-Compose @('up', '-d', '--no-build', '--force-recreate') | ForEach-Object { Write-Host $_ }
    $null = Wait-Healthy
    Write-Host 'Rollback complete. If the state format changed, also run: fcc.ps1 restore -Archive <pre-update backup> -Force'
}

function Invoke-Quality {
    # Upstream CI gates (suppression ban, ruff format/check, pyrefly, pytest) on a clean
    # Linux clone of the committed HEAD, with the locked dev dependency group, offline.
    Initialize-StateRoot
    $version = Get-SourceVersion
    Write-Step "Building quality image for $version"
    $null = Invoke-Native docker @('build', '-f', (Join-Path $RepoRoot 'deploy\docker\Dockerfile'), '--target', 'quality',
        '--build-arg', "FCC_VERSION=$version", '-t', 'source-dev-fcc/fcc-quality:current', $RepoRoot)
    $file = Join-Path $ReportDir ("quality-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Write-Step "Running checks (log: $file)"
    # Bounded so a full parallel pytest run cannot saturate the workstation.
    $out = Invoke-Native docker @('run', '--rm', '--name', 'source-dev-fcc-quality', '--cpus', '3', '--memory', '6g', '--network', 'none', '-v', "${RepoRoot}:/repo:ro", '--entrypoint', 'sh',
        'source-dev-fcc/fcc-quality:current', '/repo/deploy/docker/run-quality-checks.sh') -AllowFailure
    $code = $LASTEXITCODE
    Set-Content -Path $file -Value $out -Encoding UTF8
    $out | Where-Object { $_ -match '^(Testing commit|-- |== overall)' -or $_ -match '\d+ passed' } | ForEach-Object { Write-Host $_ }
    if ($code -ne 0) { throw "Quality checks failed (exit $code). See $file" }
}

switch ($Command) {
    'build'        { Invoke-Build }
    'up'           { Invoke-Up }
    'stop'         { Invoke-Compose @('stop') | ForEach-Object { Write-Host $_ } }
    'down'         { Invoke-Compose @('down') | ForEach-Object { Write-Host $_ }; Write-Host "Data volume $VolumeName was kept." }
    'restart'      { Invoke-Compose @('restart') | ForEach-Object { Write-Host $_ }; $null = Wait-Healthy; Write-Host 'Healthy.' }
    'recreate'     { Invoke-Compose @('up', '-d', '--no-build', '--force-recreate') | ForEach-Object { Write-Host $_ }; $null = Wait-Healthy; Write-Host 'Healthy.' }
    'status'       { Invoke-Status }
    'logs'         { Invoke-Native docker @('logs', '--tail', "$Tail", '--timestamps', $ContainerName) -AllowFailure | ForEach-Object { Write-Host $_ } }
    'diagnose'     { Invoke-Diagnose }
    'enable-auth'  { Invoke-EnableAuth }
    'rotate-token' { Invoke-EnableAuth -Rotate }
    'copy-token'   { Get-ProxyToken | Set-Clipboard; Write-Host 'Proxy token copied to the clipboard (not printed).' }
    'backup'       { $null = Invoke-Backup }
    'restore-test' { Invoke-RestoreTest }
    'restore'      { Invoke-Restore }
    'rollback'     { Invoke-Rollback }
    'quality'      { Invoke-Quality }
    'version'      { Set-ComposeEnvironment; Write-Host "Image version: $env:FCC_VERSION"; Write-Host "Source version: $(Get-SourceVersion)" }
    default        { Get-Help $PSCommandPath -Detailed }
}
