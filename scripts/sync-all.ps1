# sync-all.ps1: Full synchronization pipeline
#   Git pull -> merge upstream changes into this machine -> Diff & Secret Scan -> Backup & Commit -> Push
param (
    [switch]$Force,
    [switch]$NoPush,
    [switch]$NoPrompt,
    [switch]$CheckBitwarden,
    [string]$CustomMessage
)

$ErrorActionPreference = "Stop"
. "$PSScriptRoot\sync-utils.ps1"
if (Invoke-InPwshIfAvailable $PSCommandPath $PSBoundParameters) { exit $LASTEXITCODE }

$root = $script:SyncRoot
$hostName = $env:COMPUTERNAME
Set-Location $root

function Invoke-PullRebase {
    $ErrorActionPreference = "Continue"  # git writes progress to stderr
    $out = & git pull --rebase --autostash 2>&1
    $code = $LASTEXITCODE
    $out | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    if ($code -ne 0) {
        if (Test-RebaseInProgress) {
            & git rebase --abort 2>&1 | Out-Null
            Write-Host "[X] git pull hit a conflict; the rebase was aborted and nothing was changed." -ForegroundColor Red
        } else {
            Write-Host "[X] git pull failed (exit $code). Check network access and 'git status'." -ForegroundColor Red
        }
        exit 1
    }
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  T3 Sync: Full Synchronize Pipeline" -ForegroundColor Cyan
Write-Host "  Host: $hostName" -ForegroundColor Gray
Write-Host "==========================================================" -ForegroundColor Cyan

if (Test-RebaseInProgress) {
    Write-Host "[X] A rebase is already in progress in $root. Finish or abort it first." -ForegroundColor Red
    exit 1
}

# Step 1: Git Pull
Write-Host "`n[Step 1/5] Pulling latest changes from remote Git..." -ForegroundColor Cyan
$preHead = Get-GitObjectId "HEAD"
Invoke-PullRebase

# Step 2: Bring changes made on other machines into this one, so the backup below
# does not overwrite them with this machine's older copies.
Write-Host "`n[Step 2/5] Merging upstream changes into local environment..." -ForegroundColor Cyan
$base = Get-LastSyncCommit
if (-not $base) {
    $base = Get-LastHostCommit
    if ($base) { Write-Host "    No sync marker yet; using this host's last sync commit $($base.Substring(0, 7)) as the base." -ForegroundColor DarkGray }
}
if (-not $base) { $base = $preHead }
if ($base -eq (Get-GitObjectId "HEAD")) {
    Write-Host "    Nothing new from other machines." -ForegroundColor DarkGray
} else {
    Sync-UpstreamChanges -Base $base
}

# Step 3: Environment Diff & Secret Check
Write-Host "`n[Step 3/5] Running Environment Diff and Secret Check..." -ForegroundColor Cyan
$diffParams = @{}
if ($CheckBitwarden) { $diffParams["CheckBitwarden"] = $true }
& "$PSScriptRoot\diff-env.ps1" @diffParams

if (-not $Force -and -not $NoPrompt) {
    $confirm = Read-Host "Proceed with backup & commit for this host ($hostName)? (y/n)"
    if ($confirm -notmatch '^(y|yes)$') {
        Write-Host "Aborted by user. No backup performed." -ForegroundColor Yellow
        exit 0
    }
}

# Step 4: Backup & Commit
Write-Host "`n[Step 4/5] Running Backup & Commit..." -ForegroundColor Cyan
$backupParams = @{ Commit = $true }
if ($CustomMessage) { $backupParams["Message"] = $CustomMessage }
if ($NoPrompt) { $backupParams["NoSecretPrompt"] = $true }

& "$PSScriptRoot\backup.ps1" @backupParams
$backupExit = $LASTEXITCODE
if ($backupExit -ne 0 -and $backupExit -ne 3) {
    Write-Host "[X] Backup failed (exit $backupExit). Nothing was pushed." -ForegroundColor Red
    exit $backupExit
}

# Step 5: Git Push (one retry if the remote moved on in the meantime)
if ($NoPush) {
    Write-Host "`n[Step 5/5] Push skipped (-NoPush)." -ForegroundColor Yellow
} else {
    Write-Host "`n[Step 5/5] Pushing changes to remote repository..." -ForegroundColor Cyan
    $ErrorActionPreference = "Continue"  # git writes progress to stderr
    $pushOut = & git push 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host "    Push rejected; pulling the newer remote changes and retrying once..." -ForegroundColor Yellow
        $beforeRetry = Get-GitObjectId "HEAD"
        Invoke-PullRebase
        # Our commit was rebased: diff its old id against the new HEAD to get only the upstream changes.
        Sync-UpstreamChanges -Base $beforeRetry
        $pushOut = & git push 2>&1
    }
    if ($LASTEXITCODE -ne 0) {
        $pushOut | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        Write-Host "[X] Push failed. Your commit is saved locally; run 'git push' once the problem is fixed." -ForegroundColor Red
        exit 1
    }
    $ErrorActionPreference = "Stop"
    Set-LastSyncCommit "HEAD"
    Write-Host "[OK] Pushed to remote." -ForegroundColor Green
}

if ($backupExit -eq 3) {
    Write-Host "`n[!] Finished, but some secrets still need to be stored in Bitwarden (see above)." -ForegroundColor Yellow
    exit 3
}
Write-Host "`nAll operations completed successfully on $hostName!`n" -ForegroundColor Green
exit 0
