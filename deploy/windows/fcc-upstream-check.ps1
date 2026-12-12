<#
.SYNOPSIS
  Daily READ-ONLY upstream check for the owner's FCC deployment.

.DESCRIPTION
  Fetches upstream metadata (git refs and tags, GitHub releases and published security
  advisories), compares it with the deployed image and the owner's fork, classifies the
  changed areas and writes a Markdown + JSON report under $HOME\.fcc-docker\reports\upstream.

  It never merges, checks out, builds, pulls images or restarts anything. The only write to
  the repository is `git fetch` into refs/remotes/* and tags (no working-tree changes).
  Updates are deployed only through the reviewed procedure in docs/deployment/06-updates.md.

.PARAMETER AssumeInstalledRevision
  Test hook: evaluate as if the given revision (e.g. v6.19.60) were deployed.

.PARAMETER Notify
  Show a Windows notification when an update or a security-relevant change is found.
#>
[CmdletBinding()]
param(
    [switch]$Notify,
    # Test hook: evaluate as if this revision were deployed (exercises the update path).
    [string]$AssumeInstalledRevision
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$UpstreamRepo = 'Alishahryar1/free-claude-code'
$ForkRepo = 'idanzam/free-claude-code'
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$OutDir = Join-Path $env:USERPROFILE '.fcc-docker\reports\upstream'
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$LogFile = Join-Path $OutDir "upstream-check-$Stamp.log"

function Invoke-Git([string[]]$GitArgs) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & git -C $RepoRoot @GitArgs 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $prev }
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $($out -join ' ')" }
    return $out
}

function Get-GitHubJson([string]$Path) {
    $headers = @{ 'Accept' = 'application/vnd.github+json'; 'User-Agent' = 'fcc-upstream-check'; 'X-GitHub-Api-Version' = '2022-11-28' }
    try { return Invoke-RestMethod -Uri "https://api.github.com$Path" -Headers $headers -TimeoutSec 30 }
    catch { Add-Content $LogFile "GitHub API $Path failed: $($_.Exception.Message)"; return $null }
}

# Areas that need review before an update; first match wins per file.
$Areas = [ordered]@{
    'dependencies'   = '^(pyproject\.toml|uv\.lock|\.python-version)$'
    'authentication' = '^(?!tests/|smoke/|e2e/).*(admin_security|api/dependencies\.py|connected_accounts|/auth|oauth|credentials|api_keys|proxy_auth)'
    'configuration'  = '^src/free_claude_code/config/'
    'protocol'       = '^src/free_claude_code/(api|core|providers)/'
    'installation'   = '^(scripts/|\.github/workflows/)'
    'desktop'        = '^src/free_claude_code/(cli/desktop|cli/macos|harnesses/)'
}
$SecurityPattern = '(?i)\b(security|cve-\d|ghsa-|vulnerab|xss|csrf|ssrf|injection|auth bypass|leak|secret|token exposure|sanitiz)'

$report = [ordered]@{ checked_at = (Get-Date).ToString('o'); status = 'unknown'; errors = @() }
try {
    # 1. Fetch metadata (refs only).
    $null = Invoke-Git @('fetch', '--quiet', '--prune', 'upstream', '+refs/heads/main:refs/remotes/upstream/main', '--tags')
    $null = Invoke-Git @('fetch', '--quiet', '--prune', 'origin', '+refs/heads/main:refs/remotes/origin/main')

    # 2. Revisions.
    $upstreamSha = @(Invoke-Git @('rev-parse', 'refs/remotes/upstream/main'))[0]
    $forkSha = @(Invoke-Git @('rev-parse', 'refs/remotes/origin/main'))[0]
    $installedVersion = $null; $installedSha = $null
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $labelsJson = & docker image inspect source-dev-fcc/fcc:current --format '{{json .Config.Labels}}' 2>$null
    $dockerOk = ($LASTEXITCODE -eq 0); $ErrorActionPreference = $prev
    if ($dockerOk -and $labelsJson) {
        $labels = ($labelsJson -join '') | ConvertFrom-Json
        $installedVersion = $labels.'org.opencontainers.image.version'
        $installedSha = ($labels.'org.opencontainers.image.revision' -replace '-dirty$', '')
    } else { $report.errors += 'Docker not reachable; installed version unknown.' }
    if ($AssumeInstalledRevision) {
        $installedSha = @(Invoke-Git @('rev-parse', $AssumeInstalledRevision))[0]
        $installedVersion = "(simulated) $AssumeInstalledRevision"
    }

    # The deployed source = the fork commit the deployment branch was built from. Compare
    # upstream against the merge-base of the installed commit with upstream (deployment-only
    # commits on the feature branch are not upstream changes).
    $installedBase = $null
    if ($installedSha) {
        try { $installedBase = @(Invoke-Git @('merge-base', $installedSha, $upstreamSha))[0] } catch { $report.errors += "Installed revision $installedSha not found locally." }
    }
    $counts = @(Invoke-Git @('rev-list', '--left-right', '--count', "$forkSha...$upstreamSha"))[0] -split '\s+'
    $forkAhead = [int]$counts[0]; $forkBehind = [int]$counts[1]
    $installedBehind = if ($installedBase) { [int]@(Invoke-Git @('rev-list', '--count', "$installedBase..$upstreamSha"))[0] } else { $null }

    # 3. Commits and changed files since the installed base (or the fork, if unknown).
    $base = if ($installedBase) { $installedBase } else { @(Invoke-Git @('merge-base', $forkSha, $upstreamSha))[0] }
    $commits = @(Invoke-Git @('log', '--no-merges', '--format=%h%x09%ad%x09%s', '--date=short', "$base..$upstreamSha") | Where-Object { $_ })
    $files = @(Invoke-Git @('diff', '--name-only', "$base..$upstreamSha") | Where-Object { $_ })
    $areaHits = [ordered]@{}
    foreach ($k in $Areas.Keys) { $areaHits[$k] = @($files | Where-Object { $_ -match $Areas[$k] }) }
    $securityCommits = @($commits | Where-Object { $_ -match $SecurityPattern })
    $depDiff = @()
    if ($areaHits['dependencies'].Count -gt 0) {
        $depDiff = @(Invoke-Git @('diff', '-U0', "$base..$upstreamSha", '--', 'pyproject.toml') | Where-Object { $_ -match '^[+-]\s+"' })
        $lockChanges = @(Invoke-Git @('diff', '-U0', "$base..$upstreamSha", '--', 'uv.lock') | Where-Object { $_ -match '^[+-]version = ' }).Count
        $depDiff += "uv.lock: $lockChanges package version line(s) changed"
    }

    # 4. Releases and published advisories.
    $latestTag = @(Invoke-Git @('describe', '--tags', '--abbrev=0', $upstreamSha))[0]
    $release = Get-GitHubJson "/repos/$UpstreamRepo/releases/latest"
    $advisories = @(Get-GitHubJson "/repos/$UpstreamRepo/security-advisories?state=published&per_page=20")
    $advisories = @($advisories | Where-Object { $_ -and $_.PSObject.Properties.Name -contains 'ghsa_id' })

    $updateAvailable = ($installedBehind -gt 0) -or (-not $installedBase -and $forkBehind -gt 0)
    $securityRelevant = ($securityCommits.Count -gt 0) -or ($areaHits['authentication'].Count -gt 0)
    $breaking = @($commits | Where-Object { $_ -match '\bmajor:' -or $_ -match '(?i)breaking' })

    $recommendation = if (-not $updateAvailable) { 'No action. The deployment matches upstream.' }
    elseif ($breaking.Count -gt 0) { 'Major/breaking change upstream: review release notes, back up, test in the disposable restore environment, then follow the full update procedure.' }
    elseif ($securityRelevant) { 'Security-relevant change: review the listed commits soon, then update via the documented procedure (backup, build, acceptance tests, rollback ready).' }
    elseif ($areaHits['dependencies'].Count -gt 0 -or $areaHits['configuration'].Count -gt 0) { 'Dependency/config changes: update in the next maintenance window via the documented procedure and re-run acceptance tests.' }
    else { 'Routine patch update: update at convenience via the documented procedure.' }

    $report.status = if ($updateAvailable) { 'update-available' } else { 'up-to-date' }
    $report.installed = [ordered]@{ version = $installedVersion; revision = $installedSha; upstream_base = $installedBase; behind_upstream = $installedBehind }
    $report.fork = [ordered]@{ repo = $ForkRepo; main = $forkSha; ahead_of_upstream = $forkAhead; behind_upstream = $forkBehind; diverged = ($forkAhead -gt 0 -and $forkBehind -gt 0) }
    $report.upstream = [ordered]@{ repo = $UpstreamRepo; main = $upstreamSha; latest_tag = $latestTag; latest_release = $(if ($release) { $release.tag_name }); release_published = $(if ($release) { $release.published_at }) }
    $report.commits = $commits
    $report.changed_areas = $areaHits
    $report.dependency_changes = $depDiff
    $report.security = [ordered]@{ relevant = $securityRelevant; commits = $securityCommits; advisories = @($advisories | ForEach-Object { "$($_.ghsa_id) [$($_.severity)] $($_.summary) (published $($_.published_at))" }) }
    $report.breaking_candidates = $breaking
    $report.recommendation = $recommendation
} catch {
    $report.status = 'error'
    $report.errors += $_.Exception.Message
}

# ---- write reports
$json = $report | ConvertTo-Json -Depth 6
Set-Content -Path (Join-Path $OutDir "upstream-check-$Stamp.json") -Value $json -Encoding UTF8
$md = New-Object System.Collections.Generic.List[string]
$md.Add("# FCC upstream check - $($report.checked_at)")
$md.Add(''); $md.Add("**Status:** $($report.status)")
if ($report.Contains('installed')) {
    $md.Add(''); $md.Add('| Item | Value |'); $md.Add('| --- | --- |')
    $md.Add("| Installed version | $($report.installed.version) |")
    $md.Add("| Installed revision | $($report.installed.revision) |")
    $md.Add("| Installed upstream base | $($report.installed.upstream_base) |")
    $md.Add("| Fork main (origin) | $($report.fork.main) (ahead $($report.fork.ahead_of_upstream), behind $($report.fork.behind_upstream)) |")
    $md.Add("| Upstream main | $($report.upstream.main) ($($report.upstream.latest_tag)) |")
    $md.Add("| Latest GitHub release | $($report.upstream.latest_release) $($report.upstream.release_published) |")
    $md.Add("| Commits behind (installed) | $($report.installed.behind_upstream) |")
    $md.Add(''); $md.Add("## Recommendation"); $md.Add($report.recommendation)
    $md.Add(''); $md.Add('## Security impact')
    $md.Add("Security-relevant: $($report.security.relevant)")
    foreach ($c in $report.security.commits) { $md.Add("- commit: $c") }
    foreach ($a in $report.security.advisories) { $md.Add("- advisory: $a") }
    if (-not $report.security.advisories) { $md.Add('- No published repository security advisories.') }
    $md.Add(''); $md.Add('## Breaking-change candidates')
    if ($report.breaking_candidates) { foreach ($c in $report.breaking_candidates) { $md.Add("- $c") } } else { $md.Add('- none detected (no major: release prefix)') }
    $md.Add(''); $md.Add('## Changed areas')
    foreach ($k in $report.changed_areas.Keys) { $md.Add("- **$k**: $(@($report.changed_areas[$k]).Count) file(s) $(if (@($report.changed_areas[$k]).Count) { '- ' + ((@($report.changed_areas[$k]) | Select-Object -First 8) -join ', ') })") }
    if ($report.dependency_changes) { $md.Add(''); $md.Add('## Dependency changes'); foreach ($d in $report.dependency_changes) { $md.Add("    $d") } }
    $md.Add(''); $md.Add("## Changelog ($(@($report.commits).Count) commits)")
    foreach ($c in $report.commits) { $md.Add("- $($c -replace "`t", ' ')") }
}
if ($report.errors) { $md.Add(''); $md.Add('## Errors'); foreach ($e in $report.errors) { $md.Add("- $e") } }
$mdText = $md -join "`r`n"
Set-Content -Path (Join-Path $OutDir "upstream-check-$Stamp.md") -Value $mdText -Encoding UTF8
Set-Content -Path (Join-Path $OutDir 'latest.md') -Value $mdText -Encoding UTF8
Write-Host $mdText

# Keep 90 days of reports (only this script's own files).
Get-ChildItem $OutDir -Filter 'upstream-check-*' | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-90) } | Remove-Item -Force

if ($Notify -and $report.status -ne 'up-to-date') {
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $title = if ($report.status -eq 'error') { 'FCC upstream check failed' } elseif ($report.security.relevant) { 'FCC: security-relevant upstream update' } else { 'FCC: upstream update available' }
        $body = if ($report.status -eq 'error') { 'See latest.md in .fcc-docker\reports\upstream' } else { "$($report.upstream.latest_tag): $($report.installed.behind_upstream) commit(s) behind. Report: .fcc-docker\reports\upstream\latest.md" }
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml("<toast><visual><binding template=`"ToastGeneric`"><text>$([Security.SecurityElement]::Escape($title))</text><text>$([Security.SecurityElement]::Escape($body))</text></binding></visual></toast>")
        # PowerShell's AppUserModelID, so the toast is attributed to Windows PowerShell.
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
        Add-Content $LogFile "Notification shown: $title"
    } catch { Add-Content $LogFile "Notification failed: $($_.Exception.Message)" }
}
if ($report.status -eq 'error') { exit 1 }
