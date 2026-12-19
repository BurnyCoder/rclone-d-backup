<#
.SYNOPSIS
  Copy D:\ to Google Drive with rclone, resuming across Google's ~750 GiB/day upload limit.

.DESCRIPTION
  Runs `rclone copy` in rounds. Every round re-checks all files and uploads only what is
  missing or changed (same size + modification time = skipped), so re-running this script
  at any time (for example after a reboot) resumes where it stopped. `copy` never deletes
  anything on Drive.

  How each round ends:
    exit code 0                      -> everything is on Drive; stop.
    log has "Received upload limit"  -> Google's daily upload quota was hit; wait, run again.
    any other non-zero exit code     -> ordinary errors (e.g. a file locked by another program, or
                                        the USB drive dropping out for a moment); wait and retry.
                                        Stop only after a few such rounds in a row that copied
                                        nothing, and print the last ERROR lines.

  Sources:
    rclone copy ..................... https://rclone.org/commands/rclone_copy/
    Drive flags and the 750 GiB/day . https://rclone.org/drive/  (--drive-stop-on-upload-limit,
                                      --drive-chunk-size; "about 2 files per second")
    The "Received upload limit error" log line is printed by rclone's Drive backend when
    --drive-stop-on-upload-limit fires:
      https://github.com/rclone/rclone/blob/v1.76.0/backend/drive/drive.go  (lines 960-971)
    Filter file syntax .............. https://rclone.org/filtering/
    Exit codes ...................... https://rclone.org/docs/#exit-code

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\upload-d.ps1
#>
param(
    # Local folder to back up. Single-quoted so PowerShell passes D:\ to rclone unchanged.
    [string]$Source = 'D:\',
    # rclone remote:path that receives the copy (remote "drive" from `rclone listremotes`).
    [string]$Destination = 'drive:Backups/D-drive-2026-12-19',
    # Hard cap on rounds so a persistent problem can't loop forever.
    [int]$MaxRounds = 15,
    # Google's upload quota is a rolling 24 h window, so retrying every few hours is cheap:
    # a round that hits the limit again ends within seconds.
    [int]$LimitWaitHours = 6,
    # Pause after a round that ended with ordinary errors (locked or changing files).
    [int]$ErrorWaitMinutes = 30,
    # Stop after this many ordinary-error rounds in a row that copied nothing, and show the errors.
    # A round that copied at least one file resets the count, so brief drive dropouts can't stop it.
    [int]$MaxErrorRounds = 3,
    # Print the rclone command each round would run, then exit without copying.
    [switch]$WhatIf
)

# Paths next to this script, so it works wherever the folder is cloned.
$excludes = Join-Path $PSScriptRoot 'excludes.txt'
$logDir   = Join-Path $PSScriptRoot 'logs'
$loopLog  = Join-Path $logDir 'loop.log'

# Write a timestamped line to the terminal and to logs\loop.log (one line per loop event).
function Write-LoopLog([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $loopLog -Value $line
}

if (-not (Get-Command rclone -ErrorAction SilentlyContinue)) { throw 'rclone is not on PATH. Install it with: winget install Rclone.Rclone' }
if (-not (Test-Path $excludes)) { throw "Exclude list not found: $excludes" }
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

# rclone arguments shared by every round (the per-round --log-file is added below).
$rcloneArgs = @(
    'copy', $Source, $Destination,
    '--exclude-from', $excludes,        # skip system folders, caches, envs (see excludes.txt)
    # Skip any folder that marks itself as a Python virtual environment or as a cache, whatever its
    # name (e.g. "myenv"): every venv has pyvenv.cfg at its root (PEP 405, https://peps.python.org/pep-0405/),
    # and CACHEDIR.TAG marks regenerable caches (https://bford.info/cachedir/; uv, pytest, ruff, mypy and
    # cargo write it; restic/borg/tar --exclude-caches honour it). https://rclone.org/filtering/#exclude-if-present
    '--exclude-if-present', 'pyvenv.cfg',
    '--exclude-if-present', 'CACHEDIR.TAG',
    # No --links: symlinks are skipped with a NOTICE ("Can't follow symlink without -L").
    # With --links, WSL-created symlinks (reparse tag 0xA000001D), which Windows can't read,
    # fail with ERROR "Failed to read link size" and would end every round with an error.
    '--drive-stop-on-upload-limit',     # make the daily-quota error fatal so this loop can wait it out
    '--drive-chunk-size', '64M',        # bigger upload chunks than the 8 MiB default; RAM ~ transfers x 64 MB
    '--transfers', '4',                 # parallel file uploads (rclone default)
    '--checkers', '4',                  # parallel size/modtime checks (default 8); fewer = less random I/O on the
                                        # USB disk, which has logged controller/paging errors (System log, disk 11/51)
    '--progress', '--stats-one-line-date', # live one-line progress in the terminal
    '--log-level', 'INFO'               # log every copied file, plus all errors, to the round's log file
)

if ($WhatIf) {
    Write-Host ('rclone {0} --log-file <logs\round-NN-<time>.log>' -f ($rcloneArgs -join ' '))
    exit 0
}

# Single-instance guard: two loops would upload the same files at once, wasting the daily
# quota, and Drive allows duplicate names, so concurrent copies can leave duplicate files.
# A named mutex is released automatically when this process exits, even if it is killed.
# https://learn.microsoft.com/dotnet/api/system.threading.mutex
$mutex = New-Object System.Threading.Mutex($false, 'Local\rclone-d-backup-upload')
try { $owned = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) {
    Write-Host 'Another upload-d.ps1 is already running (check your other windows). Not starting a second one.'
    exit 2
}

$errorRounds = 0
for ($round = 1; $round -le $MaxRounds; $round++) {
    $log = Join-Path $logDir ('round-{0:D2}-{1}.log' -f $round, (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Write-LoopLog ('Round {0} of {1}: copying {2} -> {3}  (log: {4})' -f $round, $MaxRounds, $Source, $Destination, $log)

    & rclone @rcloneArgs --log-file $log
    $code = $LASTEXITCODE

    if ($code -eq 0) {
        Write-LoopLog ('Round {0} finished cleanly (exit 0). Everything is copied to {1}.' -f $round, $Destination)
        exit 0
    }

    # rclone prints exactly this line when --drive-stop-on-upload-limit stops the run.
    $hitLimit = (Test-Path $log) -and (Select-String -Path $log -Pattern 'Received upload limit error' -SimpleMatch -Quiet)
    if ($hitLimit) {
        $errorRounds = 0
        Write-LoopLog ('Round {0} stopped at Google''s daily upload limit (exit {1}). Waiting {2} h, then resuming.' -f $round, $code, $LimitWaitHours)
        Start-Sleep -Seconds ($LimitWaitHours * 3600)
        continue
    }

    # Count files this round uploaded (rclone logs "<path>: Copied (new)" or "Copied (replaced existing)" at INFO).
    $copied = 0
    if (Test-Path $log) { $copied = @(Select-String -Path $log -Pattern ': Copied (' -SimpleMatch).Count }
    if ($copied -gt 0) { $errorRounds = 0 }   # progress was made, so the errors were not blocking
    $errorRounds++
    Write-LoopLog ('Round {0} ended with errors (exit {1}) after copying {2} files; {3} of {4} error rounds in a row.' -f $round, $code, $copied, $errorRounds, $MaxErrorRounds)
    if ($errorRounds -ge $MaxErrorRounds) {
        Write-LoopLog 'Stopping. Last ERROR lines from this round:'
        if (Test-Path $log) {
            Select-String -Path $log -Pattern 'ERROR' -SimpleMatch | Select-Object -Last 30 | ForEach-Object { Write-LoopLog $_.Line }
        }
        exit $code
    }
    Write-LoopLog ('Waiting {0} min before retrying.' -f $ErrorWaitMinutes)
    Start-Sleep -Seconds ($ErrorWaitMinutes * 60)
}

Write-LoopLog ('Reached {0} rounds without a clean finish. Run this script again to continue.' -f $MaxRounds)
exit 1
