# backup.ps1: Exports local T3, provider configs, skills, plugins, and MCP configs to the repository
# Exit codes: 0 ok, 1 error, 3 ok but some secrets were masked without being stored in Bitwarden.
param (
    [switch]$Commit,
    [string]$Message,
    [switch]$NoSecretPrompt
)

$ErrorActionPreference = "Stop"
. "$PSScriptRoot\sync-utils.ps1"
if (Invoke-InPwshIfAvailable $PSCommandPath $PSBoundParameters) { exit $LASTEXITCODE }
. "$PSScriptRoot\secret-utils.ps1"

$root = $script:SyncRoot
$userDir = $script:UserDir
$cursorDir = $script:CursorDir
$geminiDir = $script:GeminiDir
$providersRoot = "$root\config\providers"
$hostName = $env:COMPUTERNAME
$promptToStore = -not $NoSecretPrompt

function Copy-DirectorySafely {
    param (
        [string]$SourceDir,
        [string]$TargetDir
    )
    if (!(Test-Path $TargetDir)) {
        New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
    }
    Copy-Item -Path "$SourceDir\*" -Destination $TargetDir -Recurse -Force
}

Write-Host "Backing up T3 configs from $userDir to $root\config (Host: $hostName)..." -ForegroundColor Cyan

# desktop-settings.json (window size/position) is machine-specific and intentionally not synced.
foreach ($f in @("client-settings.json", "keybindings.json")) {
    if (Test-Path "$userDir\$f") {
        Copy-Item "$userDir\$f" "$root\config\$f" -Force
        Write-Host "  [+] $f"
    }
}

if (Test-Path "$userDir\settings.json") {
    $settings = Read-JsonFile "$userDir\settings.json"
    if ($settings.sourceControlHosts) {
        $settings.sourceControlHosts = [PSCustomObject]@{}
    }
    Sanitize-ObjectSecrets -Obj $settings -ContextName "settings.json" -InteractivePrompt:$promptToStore
    Write-JsonFile -Path "$root\config\settings.template.json" -Value $settings
    Write-Host "  [+] settings.template.json (sanitized)"
}

if (Test-Path "$cursorDir\mcp.json") {
    $mcpContent = Read-JsonFile "$cursorDir\mcp.json"
    Sanitize-ObjectSecrets -Obj $mcpContent -ContextName "mcp.json" -InteractivePrompt:$promptToStore
    Write-JsonFile -Path "$root\config\mcp.json" -Value $mcpContent
    Write-Host "  [+] mcp.json (from ~/.cursor/mcp.json)"
}

if (Test-Path "$userDir\themes") {
    $themesTarget = "$root\config\themes"
    Copy-DirectorySafely -SourceDir "$userDir\themes" -TargetDir $themesTarget
    Write-Host "  [+] themes (~/.t3/userdata/themes)"
}

# --- Provider Configs Backup (Gemini / Antigravity) ---
Write-Host "`nBacking up Provider configs (Gemini / Antigravity: configs, skills, plugins, MCPs)..." -ForegroundColor Cyan
if (Test-Path $geminiDir) {
    $geminiTarget = "$providersRoot\gemini"
    if (!(Test-Path $geminiTarget)) {
        New-Item -ItemType Directory -Path $geminiTarget -Force | Out-Null
    }

    # 1. Backup & Smart Merge config.json (including plugins & permissions)
    $repoConfigPath = "$geminiTarget\config.json"
    $localConfigPath = "$geminiDir\config.json"
    if (Test-Path $localConfigPath) {
        $gConfig = Read-JsonFile $localConfigPath

        # Merge with existing repo config to prevent losing plugins or permissions from other machines
        if (Test-Path $repoConfigPath) {
            try {
                $repoConfig = Read-JsonFile $repoConfigPath

                # Merge plugins: preserve plugins from repo if missing locally
                if ($repoConfig.plugins) {
                    if (-not $gConfig.plugins) {
                        $gConfig | Add-Member -NotePropertyName "plugins" -NotePropertyValue ([PSCustomObject]@{})
                    }
                    foreach ($p in $repoConfig.plugins.PSObject.Properties) {
                        if (-not $gConfig.plugins.PSObject.Properties[$p.Name]) {
                            $gConfig.plugins | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value
                        }
                    }
                }

                # Merge globalPermissionGrants: union allow list
                if ($repoConfig.userSettings.globalPermissionGrants.allow) {
                    if (-not $gConfig.userSettings) {
                        $gConfig | Add-Member -NotePropertyName "userSettings" -NotePropertyValue ([PSCustomObject]@{})
                    }
                    if (-not $gConfig.userSettings.globalPermissionGrants) {
                        $gConfig.userSettings | Add-Member -NotePropertyName "globalPermissionGrants" -NotePropertyValue ([PSCustomObject]@{})
                    }
                    $existingAllow = @($gConfig.userSettings.globalPermissionGrants.allow)
                    foreach ($grant in $repoConfig.userSettings.globalPermissionGrants.allow) {
                        if ($existingAllow -notcontains $grant) {
                            $existingAllow += $grant
                        }
                    }
                    $gConfig.userSettings.globalPermissionGrants | Add-Member -NotePropertyName "allow" -NotePropertyValue $existingAllow -Force
                }
            } catch {
                Write-Warning "Could not parse existing repo config.json during merge: $_"
            }
        }

        Sanitize-ObjectSecrets -Obj $gConfig -ContextName "gemini/config.json" -InteractivePrompt:$promptToStore
        Write-JsonFile -Path $repoConfigPath -Value $gConfig
        Write-Host "  [+] gemini/config.json (merged plugins & settings)"
    }

    # 2. Backup & Smart Merge mcp_config.json
    $repoMcpPath = "$geminiTarget\mcp_config.json"
    $localMcpPath = "$geminiDir\mcp_config.json"
    $mergedMcpServers = [ordered]@{}

    foreach ($src in @($repoMcpPath, $localMcpPath)) {
        try {
            $parsed = Read-JsonFile $src
            if ($parsed -and $parsed.mcpServers) {
                foreach ($s in $parsed.mcpServers.PSObject.Properties) {
                    $mergedMcpServers[$s.Name] = $s.Value
                }
            }
        } catch {
            Write-Warning "Could not parse $($src): $_"
        }
    }

    if ($mergedMcpServers.Keys.Count -gt 0) {
        $mcpObj = [PSCustomObject]@{ mcpServers = [PSCustomObject]$mergedMcpServers }
        Sanitize-ObjectSecrets -Obj $mcpObj -ContextName "gemini/mcp_config.json" -InteractivePrompt:$promptToStore
        Write-JsonFile -Path $repoMcpPath -Value $mcpObj
        Write-Host "  [+] gemini/mcp_config.json (merged $($mergedMcpServers.Keys.Count) servers: $($mergedMcpServers.Keys -join ', '))"
    }

    # 3. Backup Skills (~/.gemini/config/skills -> config/providers/gemini/skills)
    $geminiSkillsDir = "$geminiDir\skills"
    $skillsTarget = "$geminiTarget\skills"
    if (!(Test-Path $skillsTarget)) {
        New-Item -ItemType Directory -Path $skillsTarget -Force | Out-Null
    }
    $repoRootSkills = "$root\skills"
    if (Test-Path $repoRootSkills) {
        Get-ChildItem -Path $repoRootSkills -Directory | ForEach-Object {
            $dest = "$skillsTarget\$($_.Name)"
            if (!(Test-Path $dest)) {
                Copy-DirectorySafely -SourceDir $_.FullName -TargetDir $dest
            }
        }
    }
    if (Test-Path $geminiSkillsDir) {
        Get-ChildItem -Path $geminiSkillsDir -Directory | ForEach-Object {
            $dest = "$skillsTarget\$($_.Name)"
            Copy-DirectorySafely -SourceDir $_.FullName -TargetDir $dest
            Write-Host "  [+] gemini/skills/$($_.Name)"
            # Mirror to repo root skills as well
            if (Test-Path $repoRootSkills) {
                Copy-DirectorySafely -SourceDir $_.FullName -TargetDir "$repoRootSkills\$($_.Name)"
            }
        }
    }

    # 4. Backup Plugins (~/.gemini/config/plugins -> config/providers/gemini/plugins)
    $geminiPluginsDir = "$geminiDir\plugins"
    $pluginsTarget = "$geminiTarget\plugins"
    if (!(Test-Path $pluginsTarget)) {
        New-Item -ItemType Directory -Path $pluginsTarget -Force | Out-Null
    }
    if (Test-Path $geminiPluginsDir) {
        Get-ChildItem -Path $geminiPluginsDir -Directory | ForEach-Object {
            $dest = "$pluginsTarget\$($_.Name)"
            Copy-DirectorySafely -SourceDir $_.FullName -TargetDir $dest
            Write-Host "  [+] gemini/plugins/$($_.Name)"
        }
    }

    # 5. Backup Explicit Customization Manifests (skills.json / plugins.json)
    foreach ($mFile in @("skills.json", "plugins.json")) {
        if (Test-Path "$geminiDir\$mFile") {
            Copy-Item "$geminiDir\$mFile" "$geminiTarget\$mFile" -Force
            Write-Host "  [+] gemini/$mFile"
        }
    }

    # 6. Backup project definitions (projects/*.json)
    if (Test-Path "$geminiDir\projects") {
        $projTarget = "$geminiTarget\projects"
        if (!(Test-Path $projTarget)) {
            New-Item -ItemType Directory -Path $projTarget -Force | Out-Null
        }
        Get-ChildItem -Path "$geminiDir\projects\*.json" | ForEach-Object {
            Copy-Item $_.FullName "$projTarget\$($_.Name)" -Force
            Write-Host "  [+] gemini/projects/$($_.Name)"
        }
    }
}

Write-Host "`nBackup completed!" -ForegroundColor Green

if ($Commit) {
    Set-Location $root
    # Only stage what backup writes; anything else in the repo is left for a manual commit.
    # Staging first means files whose only change is line endings drop out of the list.
    Invoke-GitChecked add -A '--' $script:SyncedRepoPaths | Out-Null
    $stagedFiles = @(Invoke-GitChecked diff --cached --name-only --no-renames '--' $script:SyncedRepoPaths | Where-Object { $_ })
    if ($stagedFiles.Count -eq 0) {
        Write-Host "No changes detected to commit." -ForegroundColor Yellow
    } else {
        $changedList = @($stagedFiles | ForEach-Object { [System.IO.Path]::GetFileName($_.Trim('"')) } | Select-Object -Unique)
        $maxNames = 5
        $changedSummary = ($changedList | Select-Object -First $maxNames) -join ", "
        if ($changedList.Count -gt $maxNames) { $changedSummary += " +$($changedList.Count - $maxNames) more" }

        if ([string]::IsNullOrWhiteSpace($Message)) {
            $commitMsg = "sync($hostName): update $changedSummary [source: $hostName]"
        } else {
            $commitMsg = "$Message [source: $hostName | changed: $changedSummary]"
        }

        # Path-limited commit: anything else the user had staged stays out of the sync commit.
        Invoke-GitChecked commit -m $commitMsg '--' $script:SyncedRepoPaths | Out-Null
        Write-Host "Committed changes to git repository: '$commitMsg'" -ForegroundColor Green
    }
    # Local files now match HEAD; later syncs merge upstream changes relative to this commit.
    Set-LastSyncCommit "HEAD"
}

if ($script:UnstoredSecrets.Count -gt 0) {
    Write-Host "`n[!] $($script:UnstoredSecrets.Count) secret(s) were masked in the repo but NOT stored in Bitwarden." -ForegroundColor Red
    Write-Host "    Other machines will get empty values for these until you store them (re-run backup.ps1 without -NoSecretPrompt):" -ForegroundColor Red
    foreach ($s in $script:UnstoredSecrets) {
        Write-Host "    - $($s.Placeholder) at $($s.Location)" -ForegroundColor Yellow
    }
    exit 3
}
exit 0
