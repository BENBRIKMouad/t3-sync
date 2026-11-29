# diff-env.ps1: Compares local active environment configurations against repository and Bitwarden secrets
param (
    [string]$SecretItemName = "t3-secrets",
    [switch]$CheckBitwarden
)

$ErrorActionPreference = "Continue"
. "$PSScriptRoot\sync-utils.ps1"
if (Invoke-InPwshIfAvailable $PSCommandPath $PSBoundParameters) { exit $LASTEXITCODE }
. "$PSScriptRoot\secret-utils.ps1"

$root = $script:SyncRoot
$userDir = $script:UserDir
$cursorDir = $script:CursorDir
$geminiDir = $script:GeminiDir
$geminiTarget = "$root\config\providers\gemini"

Write-Host "=====================================================" -ForegroundColor Cyan
Write-Host " T3 / Provider Environment Diff & Secret Inspection" -ForegroundColor Cyan
Write-Host " Hostname: $env:COMPUTERNAME" -ForegroundColor Gray
Write-Host "=====================================================" -ForegroundColor Cyan

$hasDiffs = $false
$diffSummary = @()

function Add-Diff {
    param ([string]$Text, [string]$Summary)
    Write-Host $Text -ForegroundColor Yellow
    $script:hasDiffs = $true
    $script:diffSummary += $Summary
}

# Compares parsed JSON. With -Sanitize the local copy is masked first, the way backup.ps1
# writes it, so a local raw secret vs. its ${VAR} placeholder in the repo is not a diff.
function Compare-ConfigJson {
    param (
        [string]$LocalPath,
        [string]$RepoPath,
        [string]$DisplayName,
        [switch]$Sanitize
    )
    if (-not (Test-Path $LocalPath)) {
        if (Test-Path $RepoPath) { Add-Diff "[-] $DisplayName is missing locally (exists in repo)." "Missing local: $DisplayName" }
        return
    }
    if (-not (Test-Path $RepoPath)) {
        Add-Diff "[+] $DisplayName is new locally (not tracked in repo)." "New local: $DisplayName"
        return
    }

    try {
        $localObj = Read-JsonFile $LocalPath
        if ($Sanitize) { Sanitize-ObjectSecrets -Obj $localObj -ContextName $DisplayName -Quiet }
        $same = (ConvertTo-JsonText $localObj -Compress) -eq (ConvertTo-JsonText (Read-JsonFile $RepoPath) -Compress)
    } catch {
        $same = ([System.IO.File]::ReadAllText($LocalPath).Trim() -replace "`r", "") -eq ([System.IO.File]::ReadAllText($RepoPath).Trim() -replace "`r", "")
    }
    if ($same) {
        Write-Host "    [OK] $DisplayName matches repo" -ForegroundColor DarkGray
    } else {
        Add-Diff "[*] Diff detected in $DisplayName" "Modified: $DisplayName"
    }
}

# Hash of a file's content with CR removed, so CRLF and LF copies compare equal.
function Get-ContentHash {
    param ([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $filtered = New-Object System.Collections.Generic.List[byte] $bytes.Length
    foreach ($b in $bytes) { if ($b -ne 13) { $filtered.Add($b) } }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    return [System.BitConverter]::ToString($sha.ComputeHash($filtered.ToArray()))
}

function Get-TreeHashes {
    param ([string]$Dir)
    $map = @{}
    if (-not (Test-Path $Dir)) { return $map }
    # EnumerateFiles returns paths starting with exactly $Dir (no 8.3 short/long name mismatch).
    $dirPath = $Dir.TrimEnd('\')
    foreach ($f in [System.IO.Directory]::EnumerateFiles($dirPath, '*', [System.IO.SearchOption]::AllDirectories)) {
        $map[$f.Substring($dirPath.Length + 1)] = Get-ContentHash $f
    }
    return $map
}

# Compares item names and file contents. Items only in the repo are reported but are not
# an error: backup never deletes them (another machine may still use them).
function Compare-Directory {
    param (
        [string]$LocalDir,
        [string]$RepoDir,
        [string]$CategoryName
    )
    $localItems = if (Test-Path $LocalDir) { @(Get-ChildItem -Path $LocalDir -Directory | Select-Object -ExpandProperty Name) } else { @() }
    $repoItems = if (Test-Path $RepoDir) { @(Get-ChildItem -Path $RepoDir -Directory | Select-Object -ExpandProperty Name) } else { @() }

    $missingLocally = @($repoItems | Where-Object { $localItems -notcontains $_ })
    $newLocally = @($localItems | Where-Object { $repoItems -notcontains $_ })
    $modified = @()
    foreach ($name in ($localItems | Where-Object { $repoItems -contains $_ })) {
        $l = Get-TreeHashes "$LocalDir\$name"
        $r = Get-TreeHashes "$RepoDir\$name"
        foreach ($k in $l.Keys) {
            if (-not $r.ContainsKey($k) -or $r[$k] -ne $l[$k]) { $modified += $name; break }
        }
    }

    if ($missingLocally.Count -gt 0) { Add-Diff "[-] $CategoryName missing locally: $($missingLocally -join ', ')" "Missing local $($CategoryName): $($missingLocally -join ', ')" }
    if ($newLocally.Count -gt 0) { Add-Diff "[+] $CategoryName new locally: $($newLocally -join ', ')" "New local $($CategoryName): $($newLocally -join ', ')" }
    if ($modified.Count -gt 0) { Add-Diff "[*] $CategoryName changed locally: $($modified -join ', ')" "Modified $($CategoryName): $($modified -join ', ')" }
    if ($missingLocally.Count -eq 0 -and $newLocally.Count -eq 0 -and $modified.Count -eq 0) {
        Write-Host "    [OK] $CategoryName ($($localItems.Count) items) match repo" -ForegroundColor DarkGray
    }
}

function Compare-SharedSettings {
    $localPath = "$userDir\settings.json"
    $repoPath = "$root\config\settings.template.json"
    if (-not (Test-Path $localPath) -or -not (Test-Path $repoPath)) { return }
    $local = Read-JsonFile $localPath
    $repo = Read-JsonFile $repoPath
    $changed = @($script:SharedSettingsKeys | Where-Object {
        (Get-JsonKey (Get-JsonMember $local $_)) -ne (Get-JsonKey (Get-JsonMember $repo $_))
    })
    if ($changed.Count -gt 0) {
        Add-Diff "[*] Diff detected in settings.json shared keys: $($changed -join ', ')" "Modified: settings ($($changed -join ', '))"
    } else {
        Write-Host "    [OK] settings.json shared keys match repo" -ForegroundColor DarkGray
    }
}

Write-Host "`n--- 1. Comparing Local vs. Repo Configs ---" -ForegroundColor Cyan
Compare-ConfigJson -LocalPath "$userDir\client-settings.json" -RepoPath "$root\config\client-settings.json" -DisplayName "client-settings.json"
Compare-ConfigJson -LocalPath "$userDir\keybindings.json" -RepoPath "$root\config\keybindings.json" -DisplayName "keybindings.json"
Compare-SharedSettings
Compare-ConfigJson -LocalPath "$cursorDir\mcp.json" -RepoPath "$root\config\mcp.json" -DisplayName "mcp.json (~/.cursor)" -Sanitize
Compare-ConfigJson -LocalPath "$geminiDir\config.json" -RepoPath "$geminiTarget\config.json" -DisplayName "gemini/config.json" -Sanitize
Compare-ConfigJson -LocalPath "$geminiDir\mcp_config.json" -RepoPath "$geminiTarget\mcp_config.json" -DisplayName "gemini/mcp_config.json" -Sanitize

Write-Host "`n--- 2. Comparing Gemini Skills & Plugins ---" -ForegroundColor Cyan
Compare-Directory -LocalDir "$geminiDir\skills" -RepoDir "$geminiTarget\skills" -CategoryName "gemini/skills"
Compare-Directory -LocalDir "$geminiDir\plugins" -RepoDir "$geminiTarget\plugins" -CategoryName "gemini/plugins"

Write-Host "`n--- 3. Scanning Local Environment for Missed / Hardcoded Secrets ---" -ForegroundColor Cyan
$scanTargets = [ordered]@{
    "settings.json"          = "$userDir\settings.json"
    "mcp.json"               = "$cursorDir\mcp.json"
    "gemini/config.json"     = "$geminiDir\config.json"
    "gemini/mcp_config.json" = "$geminiDir\mcp_config.json"
}
foreach ($name in $scanTargets.Keys) {
    try {
        $obj = Read-JsonFile $scanTargets[$name]
        if ($null -ne $obj) { Sanitize-ObjectSecrets -Obj $obj -ContextName $name -ReportOnly }
    } catch {
        Write-Warning "Could not parse $($scanTargets[$name]): $_"
    }
}

if ($script:SecretFindings.Count -gt 0) {
    Write-Host "[!] Found $($script:SecretFindings.Count) potential secret(s) in active local files (backup will mask them):" -ForegroundColor Red
    foreach ($s in $script:SecretFindings) {
        Write-Host "    - $($s.Location) -> $($s.Placeholder) [length: $($s.Length), preview: $($s.Preview)]" -ForegroundColor Yellow
    }
} else {
    Write-Host "    [OK] No unmasked secrets detected in local config files." -ForegroundColor Green
}

if ($CheckBitwarden) {
    Write-Host "`n--- 4. Verifying Bitwarden Vault Secrets ---" -ForegroundColor Cyan
    $bwCmd = Get-Command bw -ErrorAction SilentlyContinue
    if ($bwCmd) {
        $bwStatusRaw = (bw status 2>$null)
        $bwStatus = if ($bwStatusRaw) { $bwStatusRaw | ConvertFrom-Json } else { $null }
        if ($bwStatus -and $bwStatus.status -eq "locked" -and -not $env:BW_SESSION) {
            Write-Host "    [-] Bitwarden vault is locked. Run 'bw unlock' to verify vault items." -ForegroundColor Yellow
        } else {
            $sessionKey = Ensure-BitwardenSession
            if ($sessionKey) {
                try {
                    $bwItem = bw get item $SecretItemName --session $sessionKey 2>$null | ConvertFrom-Json
                    Write-Host "    [OK] Found Bitwarden item '$SecretItemName'." -ForegroundColor Green
                    $keysInBw = @()
                    if ($bwItem.fields) {
                        foreach ($f in $bwItem.fields) { if ($f.name) { $keysInBw += $f.name } }
                    }
                    if ($bwItem.notes) {
                        $trimmed = $bwItem.notes.Trim()
                        if ($trimmed.StartsWith("{") -and $trimmed.EndsWith("}")) {
                            $jsonNotes = $trimmed | ConvertFrom-Json
                            foreach ($prop in $jsonNotes.PSObject.Properties) { $keysInBw += $prop.Name }
                        }
                    }
                    Write-Host "    Vault contains $($keysInBw.Count) secret key(s): $($keysInBw -join ', ')" -ForegroundColor Gray
                } catch {
                    Write-Host "    [-] Bitwarden item '$SecretItemName' not found or could not be read." -ForegroundColor Yellow
                }
            }
        }
    } else {
        Write-Host "    [-] Bitwarden CLI ('bw') not available." -ForegroundColor Yellow
    }
}

Write-Host "`n=====================================================" -ForegroundColor Cyan
if ($hasDiffs) {
    Write-Host "Summary: Diffs detected ($($diffSummary -join ', '))" -ForegroundColor Yellow
} else {
    Write-Host "Summary: Local environment is fully in sync with repository." -ForegroundColor Green
}
Write-Host "=====================================================`n" -ForegroundColor Cyan
