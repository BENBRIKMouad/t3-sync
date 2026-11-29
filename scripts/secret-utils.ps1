# secret-utils.ps1: Helper functions for detecting secrets and interacting with Bitwarden CLI (bw)
# Must stay compatible with Windows PowerShell 5.1.

# Every secret masked during this run, and the ones that were masked but not saved to Bitwarden
# (their ${VAR} placeholder will have no value on other machines until they are stored).
$script:SecretFindings = New-Object System.Collections.Generic.List[object]
$script:UnstoredSecrets = New-Object System.Collections.Generic.List[object]

$script:SecretKeyRegex = '(key|token|secret|passw(or)?d|credential|bearer|authorization|cookie)'
$script:NonSecretKeyRegex = '^(key|keys|authMethod|authType|authenticationMethod|policy|strategy|theme|mode|status|tokenType|tokenUrl|keyboard\w*|keybindings?)$'
# Well-known token formats, matched anywhere inside a value.
$script:TokenRegex = '(?<![A-Za-z0-9])(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AIza[0-9A-Za-z_-]{35}|sk-[A-Za-z0-9_-]{20,}|xox[abprs]-[0-9A-Za-z-]{10,}|ntn_[A-Za-z0-9]{20,}|secret_[A-Za-z0-9]{30,}|glpat-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16})'
$script:PlaceholderRegex = '^\$\{[^}]+\}$'
# Containers skipped when naming a placeholder (mcpServers.brave.env.API_KEY -> BRAVE_API_KEY).
$script:GenericSegments = @('env', 'headers', 'args', 'environment', 'auth', 'config', 'settings', 'options', 'params', 'mcpServers', 'servers', 'userSettings', 'providers', 'credentials')

# Kept for callers that only need a yes/no answer for a key/value pair.
function Test-PotentialSecret {
    param ([string]$Key, [string]$Value)
    return ($null -ne (Get-SecretMask -Key $Key -Value $Value))
}

# Returns @{ Masked; Secret; Name } when $Value holds a secret, otherwise $null.
# Only the secret part is replaced, so "Bearer abc..." becomes "Bearer ${NAME}".
# The placeholder is named after the flag or URL parameter when there is one, else after $Key.
function Get-SecretMask {
    param ([string]$Key, [string]$Value, [string[]]$Segments = @(), [string]$DefaultKey = "SECRET")
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Length -lt 8) { return $null }
    if ($Value -match $script:PlaceholderRegex) { return $null }
    $baseKey = if ($Key) { $Key } else { $DefaultKey }
    $Name = Get-SecretPlaceholderName -Segments $Segments -Key $baseKey
    $ph = '${' + $Name + '}'

    # Authorization-style header values
    if ($Value -match '^(Bearer|Basic|token)\s+(\S{8,})$' -and $Matches[2] -notmatch '^\$\{') {
        return @{ Masked = "$($Matches[1]) $ph"; Secret = $Matches[2]; Name = $Name }
    }
    # Secrets in URL query strings
    $m = [regex]::Match($Value, '[?&]((?:api[_-]?key|key|token|access_token|auth|secret|password))=([^&#\s]{8,})', 'IgnoreCase')
    if ($m.Success -and $m.Groups[2].Value -notmatch '^\$\{') {
        $Name = Get-SecretPlaceholderName -Segments $Segments -Key $m.Groups[1].Value
        $g = $m.Groups[2]
        return @{ Masked = $Value.Substring(0, $g.Index) + '${' + $Name + '}' + $Value.Substring($g.Index + $g.Length); Secret = $g.Value; Name = $Name }
    }
    # --api-token=xxx style arguments
    if ($Value -match '^(--?([\w-]*(?:token|key|secret|password)[\w-]*)=)(.{8,})$' -and $Matches[3] -notmatch '^\$\{') {
        $Name = Get-SecretPlaceholderName -Segments $Segments -Key $Matches[2]
        return @{ Masked = $Matches[1] + '${' + $Name + '}'; Secret = $Matches[3]; Name = $Name }
    }
    # Known token formats anywhere in the value
    $m = [regex]::Match($Value, $script:TokenRegex)
    if ($m.Success) {
        return @{ Masked = $Value.Substring(0, $m.Index) + $ph + $Value.Substring($m.Index + $m.Length); Secret = $m.Value; Name = $Name }
    }
    # Whole value of a secret-looking key
    if ($Key -and $Key -match $script:SecretKeyRegex -and $Key -notmatch $script:NonSecretKeyRegex) {
        $isBenign = $Value -match '^(true|false|none|default|null|\d+|oauth-personal|oauth-work|api-key)$' -or
            $Value -match '^\{\{.+\}\}$' -or $Value -match '\$\{[^}]+\}' -or $Value -match '^https?://' -or
            $Value -match '^\$env:' -or $Value -match '^%\w+%$' -or $Value -match '\s'
        if (-not $isBenign) { return @{ Masked = $ph; Secret = $Value; Name = $Name } }
    }
    return $null
}

# Builds an environment-variable name that is unique per owner, e.g. BRAVE_API_KEY.
function Get-SecretPlaceholderName {
    param ([string[]]$Segments, [string]$Key)
    $owner = $null
    for ($i = $Segments.Count - 1; $i -ge 0; $i--) {
        $s = $Segments[$i]
        if ($s -match '^\d+$' -or $script:GenericSegments -contains $s) { continue }
        $owner = $s; break
    }
    $norm = { param($t) (($t -replace '[^A-Za-z0-9]+', '_').Trim('_')).ToUpperInvariant() }
    $name = & $norm $(if ($Key) { $Key } else { "SECRET" })
    if ($owner) {
        $o = & $norm $owner
        if ($o -and $name -notlike "*$o*") { $name = "${o}_$name" }
    }
    return $name
}

function Ensure-BitwardenSession {
    $bwCmd = Get-Command bw -ErrorAction SilentlyContinue
    if (-not $bwCmd) {
        Write-Host "Bitwarden CLI ('bw') is not installed." -ForegroundColor Yellow
        if (Get-Command scoop -ErrorAction SilentlyContinue) {
            Write-Host "Installing via Scoop..." -ForegroundColor Cyan
            scoop install bitwarden-cli
        } elseif (Get-Command winget -ErrorAction SilentlyContinue) {
            Write-Host "Installing via Winget..." -ForegroundColor Cyan
            winget install --id Bitwarden.CLI -e --accept-source-agreements --accept-package-agreements
        } else {
            Write-Warning "Could not find or install 'bw'. Please install Bitwarden CLI manually."
            return $null
        }
    }

    $statusJson = bw status | ConvertFrom-Json
    if ($statusJson.status -eq "unauthenticated") {
        Write-Host "You are not logged in to Bitwarden. Please log in:" -ForegroundColor Yellow
        bw login
    }

    $sessionKey = $env:BW_SESSION
    if (-not $sessionKey -or ($statusJson.status -eq "locked")) {
        Write-Host "Unlocking Bitwarden vault..." -ForegroundColor Cyan
        $sessionKey = (bw unlock --raw)
        if (-not $sessionKey) {
            Write-Warning "Failed to unlock vault."
            return $null
        }
        $env:BW_SESSION = $sessionKey
    }

    bw sync --session $sessionKey | Out-Null
    return $sessionKey
}

function Add-SecretToBitwarden {
    param (
        [string]$Key,
        [string]$Value,
        [string]$ItemName = "t3-secrets"
    )

    $sessionKey = Ensure-BitwardenSession
    if (-not $sessionKey) {
        Write-Warning "No active Bitwarden session. Skipping auto-save to Bitwarden."
        return $false
    }

    # Retrieve existing item or create new
    $existingItem = $null
    try {
        $raw = bw get item $ItemName --session $sessionKey 2>$null
        if ($raw) {
            $existingItem = $raw | ConvertFrom-Json
        }
    } catch {
        $existingItem = $null
    }

    $notesDict = [ordered]@{}
    if ($existingItem -and $existingItem.notes) {
        $trimmedNotes = $existingItem.notes.Trim()
        if ($trimmedNotes.StartsWith("{") -and $trimmedNotes.EndsWith("}")) {
            try {
                $parsed = $trimmedNotes | ConvertFrom-Json
                foreach ($prop in $parsed.PSObject.Properties) {
                    $notesDict[$prop.Name] = [string]$prop.Value
                }
            } catch {}
        }
    }

    $notesDict[$Key] = $Value
    $newNotesText = $notesDict | ConvertTo-Json -Depth 5

    if ($existingItem) {
        $existingItem.notes = $newNotesText
        $payloadJson = $existingItem | ConvertTo-Json -Depth 10 -Compress
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payloadJson))
        bw edit item $existingItem.id $b64 --session $sessionKey | Out-Null
        Write-Host "  [+] Updated '$Key' in Bitwarden item '$ItemName'." -ForegroundColor Green
    } else {
        $newItem = [ordered]@{
            type = 2 # Secure Note
            name = $ItemName
            notes = $newNotesText
        }
        $payloadJson = $newItem | ConvertTo-Json -Depth 10 -Compress
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($payloadJson))
        bw create item $b64 --session $sessionKey | Out-Null
        Write-Host "  [+] Created Bitwarden item '$ItemName' with '$Key'." -ForegroundColor Green
    }

    # Also update environment variable immediately for convenience
    [Environment]::SetEnvironmentVariable($Key, $Value, "User")
    [Environment]::SetEnvironmentVariable($Key, $Value, "Process")
    return $true
}

# Walks a parsed JSON object and replaces secrets with ${NAME} placeholders in place.
#   -InteractivePrompt  ask to store each secret in Bitwarden (otherwise it is recorded as unstored)
#   -ReportOnly         record findings without changing the object
#   -Quiet              change the object silently and record nothing (used to compare files)
function Sanitize-ObjectSecrets {
    param (
        [object]$Obj,
        [string]$ContextName,
        [switch]$InteractivePrompt,
        [switch]$ReportOnly,
        [switch]$Quiet,
        [string[]]$Segments = @()
    )
    if ($null -eq $Obj) { return }

    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Obj.PSObject.Properties)) {
            $val = $prop.Value
            if ($val -is [string]) {
                $mask = Get-SecretMask -Key $prop.Name -Value $val -Segments $Segments
                if ($mask) {
                    $newValue = Register-SecretFinding -Mask $mask -Location (($Segments + $prop.Name) -join '.') -ContextName $ContextName -InteractivePrompt:$InteractivePrompt -ReportOnly:$ReportOnly -Quiet:$Quiet
                    if (-not $ReportOnly) { $prop.Value = $newValue }
                }
            } elseif ($null -ne $val) {
                Sanitize-ObjectSecrets -Obj $val -ContextName $ContextName -InteractivePrompt:$InteractivePrompt -ReportOnly:$ReportOnly -Quiet:$Quiet -Segments ($Segments + $prop.Name)
            }
        }
    } elseif ($Obj -is [System.Collections.IList]) {
        for ($i = 0; $i -lt $Obj.Count; $i++) {
            $item = $Obj[$i]
            if ($item -is [string]) {
                # Value after a flag such as "--token" is a secret even without a known format.
                $flagKey = $null
                if ($i -gt 0 -and $Obj[$i - 1] -is [string] -and $Obj[$i - 1] -match '^--?([\w-]*(?:token|key|secret|password|auth)[\w-]*)$') {
                    $flagKey = $Matches[1]
                }
                $mask = Get-SecretMask -Key $flagKey -Value $item -Segments $Segments -DefaultKey "SECRET_$i"
                if ($mask) {
                    $newValue = Register-SecretFinding -Mask $mask -Location (($Segments + "[$i]") -join '.') -ContextName $ContextName -InteractivePrompt:$InteractivePrompt -ReportOnly:$ReportOnly -Quiet:$Quiet
                    if (-not $ReportOnly) { $Obj[$i] = $newValue }
                }
            } elseif ($null -ne $item) {
                Sanitize-ObjectSecrets -Obj $item -ContextName $ContextName -InteractivePrompt:$InteractivePrompt -ReportOnly:$ReportOnly -Quiet:$Quiet -Segments ($Segments + "$i")
            }
        }
    }
}

function Register-SecretFinding {
    param ($Mask, [string]$Location, [string]$ContextName, [switch]$InteractivePrompt, [switch]$ReportOnly, [switch]$Quiet)
    if ($Quiet) { return $Mask.Masked }

    $secret = $Mask.Secret
    $Name = $Mask.Name
    $finding = [PSCustomObject]@{
        Location    = "$($ContextName): $Location"
        Placeholder = '${' + $Name + '}'
        Length      = $secret.Length
        Preview     = "$($secret.Substring(0, [Math]::Min(4, $secret.Length)))..."
    }
    $script:SecretFindings.Add($finding)
    if ($ReportOnly) { return $Mask.Masked }

    Write-Host "`n[!] Detected potential secret at $($finding.Location) (preview: $($finding.Preview))" -ForegroundColor Yellow
    $stored = $false
    if ($InteractivePrompt) {
        $choice = Read-Host "Store it in Bitwarden as '$Name' and replace it with '$($finding.Placeholder)'? (y/n)"
        if ($choice -match '^(y|yes)$') {
            $stored = (@(Add-SecretToBitwarden -Key $Name -Value $secret) | Select-Object -Last 1) -eq $true
        }
    }
    if (-not $stored) { $script:UnstoredSecrets.Add($finding) }
    # The repository copy is always masked, stored or not.
    return $Mask.Masked
}
