# sync-utils.ps1: Shared helpers for the sync scripts (JSON I/O, git, 3-way merge, path mapping).
# Must stay compatible with Windows PowerShell 5.1 (the t3-sync skill runs `powershell -File`).

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
if ($PSVersionTable.PSVersion.Major -lt 6) {
    # 5.1 bug: wrapped arrays serialize as {"value":[...],"Count":n} unless this type data is removed.
    Remove-TypeData System.Array -ErrorAction SilentlyContinue
}

$script:SyncRoot = (Split-Path -Parent $PSScriptRoot)
$script:UserDir = "$env:USERPROFILE\.t3\userdata"
$script:CursorDir = "$env:USERPROFILE\.cursor"
$script:GeminiDir = "$env:USERPROFILE\.gemini\config"
$script:GeminiCliSkillsDir = "$env:USERPROFILE\.gemini\antigravity-cli\skills"
$script:JsonDepth = 32

# Repo paths that backup.ps1 writes and the pipeline is allowed to stage.
$script:SyncedRepoPaths = @("config", "skills", "instructions")

# Settings keys that travel between machines through settings.template.json.
$script:SharedSettingsKeys = @("favorites", "providerModelPreferences", "defaultModelSelection")

# Re-runs the calling script under PowerShell 7 when started from Windows PowerShell 5.1 and pwsh
# is installed, so every machine writes identically formatted JSON. Returns $true if it re-ran.
# Usage at the top of a script:  if (Invoke-InPwshIfAvailable $PSCommandPath $PSBoundParameters) { exit $LASTEXITCODE }
function Invoke-InPwshIfAvailable {
    param ([string]$ScriptPath, [System.Collections.IDictionary]$BoundParameters)
    if ($PSVersionTable.PSVersion.Major -ge 7) { return $false }
    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $pwsh) { return $false }
    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $ScriptPath)
    foreach ($k in $BoundParameters.Keys) {
        $v = $BoundParameters[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) {
            if ($v.IsPresent) { $argList += "-$k" }
        } else {
            $argList += @("-$k", [string]$v)
        }
    }
    # 5.1's Start-Process does not quote arguments itself.
    $quoted = $argList | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }
    $proc = Start-Process -FilePath $pwsh.Source -ArgumentList $quoted -NoNewWindow -Wait -PassThru
    $global:LASTEXITCODE = $proc.ExitCode
    return $true
}

# ---------------------------------------------------------------- JSON I/O

function Read-JsonText {
    param ([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $Text = $Text.TrimStart([char]0xFEFF)
    if ($PSVersionTable.PSVersion -ge [version]"7.5") {
        # Keep ISO timestamps as strings so they round-trip unchanged.
        return , (ConvertFrom-Json -InputObject $Text -NoEnumerate -DateKind String)
    }
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        return , (ConvertFrom-Json -InputObject $Text -NoEnumerate)
    }
    return , (ConvertFrom-Json -InputObject $Text)
}

function Read-JsonFile {
    param ([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return , (Read-JsonText ([System.IO.File]::ReadAllText($Path)))
}

function ConvertTo-JsonText {
    param ($Value, [switch]$Compress)
    return ConvertTo-Json -InputObject $Value -Depth $script:JsonDepth -Compress:$Compress
}

# Writes UTF-8 without BOM in both PowerShell 5.1 and 7 (Set-Content -Encoding UTF8 adds a BOM in 5.1).
function Write-TextFile {
    param ([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-JsonFile {
    param ([string]$Path, $Value, [switch]$Compress)
    $text = ConvertTo-JsonText -Value $Value -Compress:$Compress
    if (-not $Compress) { $text += "`n" }  # pretty-printed files end with a newline, as before
    Write-TextFile -Path $Path -Text $text
}

# Keeps the formatting style of the file being replaced (T3 writes compact single-line JSON).
function Test-CompactJsonFile {
    param ([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $text = [System.IO.File]::ReadAllText($Path).Trim()
    return ($text.Length -gt 0 -and $text -notmatch "`n")
}

# ---------------------------------------------------------------- git

# Native git calls below run with ErrorActionPreference=Continue: in Windows PowerShell 5.1 any
# stderr line (even a warning) would otherwise throw under the scripts' "Stop" preference.
# Plain $args function (not [Parameter]) so "--", -A, -m reach git untouched; pass "--" quoted.
function Invoke-GitChecked {
    $ErrorActionPreference = "Continue"
    $flat = @($args | ForEach-Object { $_ })  # unroll array arguments
    $out = @(& git @flat 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) {
        throw "git $($flat -join ' ') failed (exit $LASTEXITCODE):`n$($out -join "`n")"
    }
    return $out
}

function Get-GitObjectId {
    param ([string]$Rev)
    $ErrorActionPreference = "Continue"
    $id = & git rev-parse --verify --quiet $Rev 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $id) { return $null }
    return ([string]$id).Trim()
}

function Get-GitFileText {
    param ([string]$Commit, [string]$RepoPath)
    if (-not (Get-GitObjectId "${Commit}:$RepoPath")) { return $null }
    $ErrorActionPreference = "Continue"
    $lines = & git show "${Commit}:$RepoPath" 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($lines -join "`n")
}

# Blob id the file would get if added at $RepoPath (applies the repo's eol/autocrlf rules,
# so CRLF and LF copies of the same content compare equal).
function Get-LocalBlobId {
    param ([string]$LocalPath, [string]$RepoPath)
    if (-not (Test-Path -LiteralPath $LocalPath -PathType Leaf)) { return $null }
    $ErrorActionPreference = "Continue"
    $id = & git hash-object "--path=$RepoPath" '--' $LocalPath 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ([string]$id).Trim()
}

function Test-RebaseInProgress {
    $gitDir = (& git rev-parse --git-dir).Trim()
    return ((Test-Path (Join-Path $gitDir "rebase-merge")) -or (Test-Path (Join-Path $gitDir "rebase-apply")))
}

# The commit this machine's local files last matched (written after backup/apply).
function Get-LastSyncCommit {
    $gitDir = (& git -C $script:SyncRoot rev-parse --absolute-git-dir).Trim()
    $marker = Join-Path $gitDir "t3-sync-last"
    if (-not (Test-Path $marker)) { return $null }
    $sha = (Get-Content $marker -Raw).Trim()
    if ($sha -and (Get-GitObjectId "$sha^{commit}")) { return $sha }
    return $null
}

# Fallback when there is no marker yet (first run of the new pipeline, or a fresh clone): the
# newest commit this host made with backup.ps1, whose message carries "[source: <HOST>]".
function Get-LastHostCommit {
    $ErrorActionPreference = "Continue"
    $pattern = "\[source: $([regex]::Escape($env:COMPUTERNAME))( \||\])"
    $sha = & git -C $script:SyncRoot log -1 --format=%H -E "--grep=$pattern" HEAD 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $sha) { return $null }
    return ([string]$sha).Trim()
}

function Set-LastSyncCommit {
    param ([string]$Commit = "HEAD")
    $sha = Get-GitObjectId $Commit
    if (-not $sha) { return }
    $gitDir = (& git -C $script:SyncRoot rev-parse --absolute-git-dir).Trim()
    Write-TextFile -Path (Join-Path $gitDir "t3-sync-last") -Text $sha
}

# ---------------------------------------------------------------- 3-way JSON merge

$script:JsonAbsent = New-Object psobject -Property @{ __absent = $true }
$script:MergeConflicts = New-Object System.Collections.Generic.List[string]

function Test-JsonAbsent { param ($Value) return [object]::ReferenceEquals($Value, $script:JsonAbsent) }

function Get-JsonKey {
    param ($Value)
    if (Test-JsonAbsent $Value) { return "<absent>" }
    return (ConvertTo-JsonText -Value $Value -Compress)
}

function Get-JsonKind {
    param ($Value)
    if (Test-JsonAbsent $Value) { return "absent" }
    if ($null -eq $Value) { return "null" }
    if ($Value -is [System.Management.Automation.PSCustomObject]) { return "object" }
    if ($Value -is [System.Collections.IList]) { return "array" }
    return "scalar"
}

function Get-JsonMember {
    param ($Obj, [string]$Name)
    if ((Get-JsonKind $Obj) -ne "object") { return $script:JsonAbsent }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $script:JsonAbsent }
    return , $p.Value
}

# Merges $Local and $Remote edits made since $Base. One-sided changes are taken; when both
# sides changed the same scalar, the local value wins and the path is recorded as a conflict.
function Merge-Json3 {
    param ($Base, $Local, $Remote, [string]$Path = '$')
    $b = Get-JsonKey $Base; $l = Get-JsonKey $Local; $r = Get-JsonKey $Remote
    if ($l -eq $r) { return , $Local }
    if ($l -eq $b) { return , $Remote }
    if ($r -eq $b) { return , $Local }

    $bk = Get-JsonKind $Base; $lk = Get-JsonKind $Local; $rk = Get-JsonKind $Remote

    if ($lk -eq "object" -and $rk -eq "object" -and ($bk -eq "object" -or $bk -eq "absent")) {
        $names = New-Object System.Collections.Generic.List[string]
        foreach ($p in $Local.PSObject.Properties) { $names.Add($p.Name) }
        foreach ($p in $Remote.PSObject.Properties) { if (-not $names.Contains($p.Name)) { $names.Add($p.Name) } }
        $out = [ordered]@{}
        foreach ($n in $names) {
            $m = Merge-Json3 -Base (Get-JsonMember $Base $n) -Local (Get-JsonMember $Local $n) -Remote (Get-JsonMember $Remote $n) -Path "$Path.$n"
            if (-not (Test-JsonAbsent $m)) { $out[$n] = $m }
        }
        return , ([pscustomobject]$out)
    }

    if ($lk -eq "array" -and $rk -eq "array" -and ($bk -eq "array" -or $bk -eq "absent")) {
        $baseKeys = @{}; $localKeys = @{}; $remoteKeys = @{}
        if ($bk -eq "array") { foreach ($i in $Base) { $baseKeys[(Get-JsonKey $i)] = $true } }
        foreach ($i in $Local) { $localKeys[(Get-JsonKey $i)] = $true }
        foreach ($i in $Remote) { $remoteKeys[(Get-JsonKey $i)] = $true }
        $result = New-Object System.Collections.ArrayList
        foreach ($i in $Local) {
            $k = Get-JsonKey $i
            if ($baseKeys.ContainsKey($k) -and -not $remoteKeys.ContainsKey($k)) { continue } # removed upstream
            [void]$result.Add($i)
        }
        foreach ($i in $Remote) {
            $k = Get-JsonKey $i
            if (-not $baseKeys.ContainsKey($k) -and -not $localKeys.ContainsKey($k)) { [void]$result.Add($i) } # added upstream
        }
        return , ([object[]]$result.ToArray())
    }

    $script:MergeConflicts.Add($Path)
    return , $Local
}

# ---------------------------------------------------------------- upstream -> local

# Local destinations for a repo file. The first entry is the one compared against.
function Get-LocalTargets {
    param ([string]$RepoPath)
    $p = $RepoPath -replace '\\', '/'
    switch -Regex ($p) {
        '^config/(client-settings|keybindings)\.json$' { return , @("$script:UserDir\$($Matches[1]).json") }
        '^config/mcp\.json$' { return , @("$script:CursorDir\mcp.json") }
        '^config/themes/(.+)$' { return , @("$script:UserDir\themes\$($Matches[1] -replace '/', '\')") }
        '^config/providers/gemini/(config|mcp_config|skills|plugins)\.json$' { return , @("$script:GeminiDir\$($Matches[1]).json") }
        '^config/providers/gemini/(plugins|projects)/(.+)$' { return , @("$script:GeminiDir\$($Matches[1])\$($Matches[2] -replace '/', '\')") }
        '^(?:config/providers/gemini/)?skills/(.+)$' {
            $rel = $Matches[1] -replace '/', '\'
            return , @("$script:GeminiDir\skills\$rel", "$script:GeminiCliSkillsDir\$rel")
        }
    }
    return , @()
}

# Brings files changed upstream (between $Base and HEAD) into the local environment without
# discarding local edits: untouched local files are replaced, JSON edited on both sides is
# 3-way merged, other files edited on both sides keep the local copy and are reported.
function Sync-UpstreamChanges {
    param ([string]$Base)
    $head = Get-GitObjectId "HEAD"
    if (-not $Base -or $Base -eq $head) { return }

    $changed = @(Invoke-GitChecked diff --name-only --no-renames --diff-filter=AM $Base HEAD '--' $script:SyncedRepoPaths)
    if ($changed.Count -eq 0) { return }

    Write-Host "Merging $($changed.Count) upstream change(s) into this machine..." -ForegroundColor Cyan
    $kept = @()
    foreach ($repoPath in $changed) {
        $repoPath = $repoPath.Trim()
        if (-not $repoPath) { continue }
        $repoFile = Join-Path $script:SyncRoot ($repoPath -replace '/', '\')

        if ($repoPath -eq "config/settings.template.json") {
            Merge-SharedSettings -Base $Base -RepoFile $repoFile
            continue
        }

        $targets = Get-LocalTargets $repoPath
        if ($targets.Count -eq 0) { continue }
        $primary = $targets[0]

        $baseId = Get-GitObjectId "${Base}:$repoPath"
        $remoteId = Get-GitObjectId "HEAD:$repoPath"
        $localId = Get-LocalBlobId -LocalPath $primary -RepoPath $repoPath

        if ($localId -eq $remoteId) { continue }

        if (-not $localId -or $localId -eq $baseId) {
            foreach ($t in $targets) {
                $dir = Split-Path -Parent $t
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                Copy-Item -LiteralPath $repoFile -Destination $t -Force
            }
            Write-Host "  [<] $repoPath"
            continue
        }

        if ($repoPath -like "*.json") {
            try {
                $script:MergeConflicts.Clear()
                $baseObj = Read-JsonText (Get-GitFileText -Commit $Base -RepoPath $repoPath)
                if ($null -eq $baseObj) { $baseObj = $script:JsonAbsent }
                $merged = Merge-Json3 -Base $baseObj -Local (Read-JsonFile $primary) -Remote (Read-JsonFile $repoFile)
                $compact = Test-CompactJsonFile $primary
                foreach ($t in $targets) { Write-JsonFile -Path $t -Value $merged -Compress:$compact }
                if ($script:MergeConflicts.Count -gt 0) {
                    Write-Host "  [~] $repoPath (merged; kept local value for: $($script:MergeConflicts -join ', '))" -ForegroundColor Yellow
                } else {
                    Write-Host "  [~] $repoPath (merged)"
                }
                continue
            } catch {
                Write-Warning "Could not merge $($repoPath): $_"
            }
        }
        $kept += $repoPath
    }
    if ($kept.Count -gt 0) {
        Write-Host "  [!] Changed on both machines, kept local copy: $($kept -join ', ')" -ForegroundColor Yellow
    }
}

# settings.template.json only carries a few shared keys into the local settings.json.
function Merge-SharedSettings {
    param ([string]$Base, [string]$RepoFile)
    $localPath = "$script:UserDir\settings.json"
    $remote = Read-JsonFile $RepoFile
    if ($null -eq $remote) { return }
    if (-not (Test-Path -LiteralPath $localPath)) {
        Copy-Item -LiteralPath $RepoFile -Destination $localPath -Force
        Write-Host "  [<] config/settings.template.json -> settings.json (created)"
        return
    }
    $local = Read-JsonFile $localPath
    $base = Read-JsonText (Get-GitFileText -Commit $Base -RepoPath "config/settings.template.json")
    $script:MergeConflicts.Clear()
    $changed = $false
    foreach ($k in $script:SharedSettingsKeys) {
        $lv = Get-JsonMember $local $k
        $m = Merge-Json3 -Base (Get-JsonMember $base $k) -Local $lv -Remote (Get-JsonMember $remote $k) -Path $k
        if ((Get-JsonKey $m) -ne (Get-JsonKey $lv)) {
            if (Test-JsonAbsent $m) { $local.PSObject.Properties.Remove($k) }
            elseif ($local.PSObject.Properties[$k]) { $local.$k = $m }
            else { $local | Add-Member -NotePropertyName $k -NotePropertyValue $m }
            $changed = $true
        }
    }
    if ($changed) {
        Write-JsonFile -Path $localPath -Value $local -Compress:(Test-CompactJsonFile $localPath)
        Write-Host "  [~] config/settings.template.json -> settings.json (shared keys merged)"
    }
    if ($script:MergeConflicts.Count -gt 0) {
        Write-Host "      kept local value for: $($script:MergeConflicts -join ', ')" -ForegroundColor Yellow
    }
}
