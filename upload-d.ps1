<#
.SYNOPSIS
  Copy D:\ to Google Drive with rclone, built to keep going on a USB drive that disconnects
  every hour or two.

.DESCRIPTION
  Works in cycles. Each cycle:
    1. Lists every local file to back up (rclone lsf, with the filters below). The list is saved
       in state\local.txt and reused by later cycles, so the flaky drive is scanned once, not
       every cycle. A scan cut short by a dropout is retried; a partial list is still used.
    2. Lists what is already on Drive (rclone lsf --fast-list). This only talks to Google.
    3. Uploads what is missing (same path and size = already there):
       - first, the new files in the -First folders (default: Backup). Everything else waits
         until a cycle finds none of them missing, or until a cycle makes no progress on them
         (files that can't be read), so unreadable files there can't hold up the rest.
       - new files in one rclone run limited to those files (--files-from-raw; rclone lists only
         the folders that hold them, folder by folder, and starts uploading right away) that
         doesn't re-check Drive (--no-check-dest, so --retries 1: a retry would upload twice).
         Not --no-traverse: it stats every listed file one by one (~78/s on this drive) and builds
         the whole list before the first upload, about 4.5 h for 1.27 M files.
         A dropout fails only the files being read at that moment; the run carries on.
         --order-by size,mixed,75 gives 3 of 4 upload slots to the smallest files and 1 to the
         largest (within rclone's backlog of 10,000 queued files; no --check-first, which would
         stat and hold all ~1.3 M files before the first upload), so big files get most of the
         bandwidth and finish sooner.
       - files whose size changed since they were uploaded in a normal checking run (replaces them).
       - files over -SplitAboveMiB as pieces of -PartSizeMiB (<name>.part0001-of-0044, ...):
         rclone can't resume an interrupted Drive upload, so a 40 GiB file (~4.5 h at 2.6 MiB/s)
         would almost never finish between dropouts; a 1 GiB piece takes ~7 min. Each piece's MD5
         is checked against the MD5 Drive reports. Restore with: copy /b <name>.part* <name>
         (or `cat <name>.part* > <name>`; the zero-padded numbers sort in order).
    4. When nothing is missing: one ordinary full `rclone copy` (scans everything, compares size
       and modification time) to catch files added or changed since the list was made.
       Exit 0 there means everything is on Drive.
  After errors it doesn't wait a fixed time: it waits until D:\ answers again, then 1 minute.
  A cycle that leaves as much to do as the one before triggers a rescan (files may have been
  deleted or renamed); after -MaxStuckCycles such cycles in a row (for example files that can't
  be read at all) it stops and prints the last ERROR lines.
  `copy` and `rcat` never delete anything on Drive; the only deletion is of a piece this script
  just uploaded whose MD5 didn't match.

  Sources:
    rclone copy / lsf / rcat ........ https://rclone.org/commands/rclone_copy/
                                      https://rclone.org/commands/rclone_lsf/
                                      https://rclone.org/commands/rclone_rcat/
    --order-by, --check-first, --no-check-dest, --retries, --no-traverse:
                                      https://rclone.org/docs/
    --files-from-raw, filters ....... https://rclone.org/filtering/
    Drive flags and the 750 GiB/day . https://rclone.org/drive/  (--drive-stop-on-upload-limit,
                                      --drive-chunk-size, --fast-list; "about 2 files per second")
    "Received upload limit error" is the line rclone's Drive backend logs when
    --drive-stop-on-upload-limit fires:
      https://github.com/rclone/rclone/blob/v1.76.0/backend/drive/drive.go  (lines 960-971)
    No resume of interrupted Drive uploads: https://forum.rclone.org/t/can-rclone-resume-google-drive-uploads/2931

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\upload-d.ps1
#>
param(
    # Local folder to back up. Single-quoted so PowerShell passes D:\ to rclone unchanged.
    [string]$Source = 'D:\',
    # rclone remote:path that receives the copy (remote "drive" from `rclone listremotes`).
    [string]$Destination = 'drive:Backups/D-drive-2026-12-19',
    # Files larger than this are uploaded in pieces (10 GiB ~ 66 min at 2.6 MiB/s).
    [long]$SplitAboveMiB = 10240,
    # Piece size for those files (1 GiB ~ 7 min at 2.6 MiB/s).
    [long]$PartSizeMiB = 1024,
    # Google's upload quota is a rolling 24 h window; retry this often after hitting it.
    [int]$LimitWaitHours = 6,
    # Stop after this many cycles in a row that leave as much to do as the cycle before.
    [int]$MaxStuckCycles = 3,
    # Top-level folders (relative to -Source) whose files are all uploaded before anything else.
    [string[]]$First = @('Backup'),
    # Folder for the file lists (kept between runs, so a restart doesn't re-scan the drive).
    [string]$StateDir = (Join-Path $PSScriptRoot 'state'),
    # Folder for loop.log and the per-cycle rclone logs.
    [string]$LogDir = (Join-Path $PSScriptRoot 'logs'),
    # Print the rclone commands, then exit without copying.
    [switch]$WhatIf
)

$excludes  = Join-Path $PSScriptRoot 'excludes.txt'
$loopLog   = Join-Path $LogDir 'loop.log'
$localList = Join-Path $StateDir 'local.txt'     # "size;path" of every local file to back up
$localOk   = Join-Path $StateDir 'local.ok'      # exists when that scan finished without errors
$todoNew   = Join-Path $StateDir 'todo-new.txt'
$todoFirst = Join-Path $StateDir 'todo-first.txt'
# "Backup" -> "Backup/", the form paths take in the file lists.
$firstPrefixes = @($First | Where-Object { $_ } | ForEach-Object { ($_ -replace '\\', '/').Trim('/') + '/' })
$todoChg   = Join-Path $StateDir 'todo-changed.txt'
$splitBytes = $SplitAboveMiB * 1MB
$partBytes  = $PartSizeMiB * 1MB
$utf8 = New-Object System.Text.UTF8Encoding $false   # UTF-8 without BOM: rclone reads list files as UTF-8
# Decode rclone's stdout as UTF-8, so non-ASCII file names in `rclone lsf` output survive.
try { [Console]::OutputEncoding = $utf8 } catch { }   # throws when there is no console window

# Skip system folders, caches and environments (see excludes.txt), and any folder that marks
# itself as a Python virtual environment (pyvenv.cfg, PEP 405: https://peps.python.org/pep-0405/)
# or a regenerable cache (CACHEDIR.TAG, https://bford.info/cachedir/), whatever its name.
# No --links: symlinks are skipped with a NOTICE; WSL-created ones can't be read from Windows.
$filterArgs = @('--exclude-from', $excludes, '--exclude-if-present', 'pyvenv.cfg', '--exclude-if-present', 'CACHEDIR.TAG')
# Make Google's daily-quota error fatal so the loop can wait it out; 64 MiB chunks (default 8).
$uploadArgs = @('--drive-stop-on-upload-limit', '--drive-chunk-size', '64M', '--log-level', 'INFO')
$progressArgs = @('--progress', '--stats-one-line-date')
$lsfArgs = @('lsf', '-R', '--files-only', '--format', 'sp', '--separator', ';')

function Write-LoopLog([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $loopLog -Value $line -Encoding UTF8
}

# Write lines with LF endings and no BOM: --files-from-raw keeps every character, so a CR
# would become part of the file name.
function Save-Lines([string]$Path, [string[]]$Lines) {
    [System.IO.File]::WriteAllText($Path, (($Lines -join "`n") + "`n"), $utf8)
}

# Run rclone and return its stdout lines (UTF-8) and exit code. Its log goes to --log-file.
function Invoke-RcloneList([string[]]$ArgList) {
    $out = & rclone @ArgList
    $code = $LASTEXITCODE
    return @{ Lines = [string[]]@($out | Where-Object { $_ }); Code = $code }
}

function Test-Source {
    try { $null = Get-ChildItem -LiteralPath $Source -Force -ErrorAction Stop | Select-Object -First 1; return $true }
    catch { return $false }
}

# Block until the source drive answers again (after a USB dropout or while it is unplugged).
function Wait-Source {
    if (Test-Source) { return }
    Write-LoopLog ('{0} is not readable (drive disconnected?). Waiting for it to come back.' -f $Source)
    while (-not (Test-Source)) { Start-Sleep -Seconds 60 }
    Write-LoopLog ('{0} is back.' -f $Source)
}

function Test-UploadLimit([string]$Log) {
    (Test-Path $Log) -and (Select-String -Path $Log -Pattern 'Received upload limit error' -SimpleMatch -Quiet)
}

# The pieces a big file is stored as: <path>.part0001-of-0044 and so on.
function Get-Parts([long]$Size, [string]$Path) {
    $n = [long][Math]::Ceiling($Size / $partBytes)
    for ($k = 1; $k -le $n; $k++) {
        $offset = ($k - 1) * $partBytes
        [pscustomobject]@{
            Offset = $offset
            Length = [Math]::Min($partBytes, $Size - $offset)
            Path   = '{0}.part{1:D4}-of-{2:D4}' -f $Path, $k, $n
        }
    }
}

# Stream one byte range of a local file into `rclone rcat`, then compare the MD5 of what was
# sent with the MD5 Drive reports for the uploaded piece. Returns $true if the piece is good.
# https://learn.microsoft.com/dotnet/api/system.diagnostics.processstartinfo
function Send-Part([string]$LocalPath, $Part, [string]$Log) {
    $remote = '{0}/{1}' -f $Destination, $Part.Path
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command rclone).Source
    # Windows file names can't contain '"', so quoting the remote path is enough.
    $psi.Arguments = 'rcat --size {0} --drive-stop-on-upload-limit --drive-chunk-size 64M --log-level INFO --log-file "{1}" "{2}"' -f $Part.Length, $Log, $remote
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $fs = $null; $p = $null
    try {
        $fs = New-Object System.IO.FileStream($LocalPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read, 8MB)
        $null = $fs.Seek($Part.Offset, [System.IO.SeekOrigin]::Begin)
        $p = [System.Diagnostics.Process]::Start($psi)
        $stdin = $p.StandardInput.BaseStream
        $buf = New-Object byte[] (8MB)
        $left = $Part.Length
        while ($left -gt 0) {
            $n = $fs.Read($buf, 0, [int][Math]::Min([long]$buf.Length, $left))
            if ($n -le 0) { throw 'file ended early' }
            $null = $md5.TransformBlock($buf, 0, $n, $null, 0)
            $stdin.Write($buf, 0, $n)
            $left -= $n
        }
        $null = $md5.TransformFinalBlock($buf, 0, 0)
        $stdin.Close()
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) { return $false }
        $want = ([BitConverter]::ToString($md5.Hash) -replace '-', '').ToLowerInvariant()
        $got = (& rclone lsf --format h --hash MD5 --log-file $Log $remote | Select-Object -First 1)
        if ($got -eq $want) { return $true }
        Write-LoopLog ('  MD5 mismatch on {0} (sent {1}, Drive has {2}); deleting that piece.' -f $Part.Path, $want, $got)
        & rclone deletefile --log-file $Log $remote
        return $false
    }
    catch {
        Write-LoopLog ('  Piece {0} failed: {1}' -f $Part.Path, $_.Exception.Message)
        if ($p -and -not $p.HasExited) { $p.Kill() }   # an unfinished upload leaves no file on Drive
        return $false
    }
    finally {
        if ($fs) { $fs.Dispose() }
        $md5.Dispose()
    }
}

if (-not (Get-Command rclone -ErrorAction SilentlyContinue)) { throw 'rclone is not on PATH. Install it with: winget install Rclone.Rclone' }
if (-not (Test-Path $excludes)) { throw "Exclude list not found: $excludes" }
New-Item -ItemType Directory -Force -Path $LogDir, $StateDir | Out-Null

function Get-CopyNewArgs([string]$List) {
    @('copy', $Source, $Destination, '--files-from-raw', $List, '--no-check-dest',
      '--retries', '1', '--order-by', 'size,mixed,75', '--transfers', '4', '--checkers', '4') + $uploadArgs + $progressArgs
}
$copyFirstArgs = Get-CopyNewArgs $todoFirst
$copyNewArgs   = Get-CopyNewArgs $todoNew
$copyChgArgs = @('copy', $Source, $Destination, '--files-from-raw', $todoChg,
                 '--transfers', '4', '--checkers', '4') + $uploadArgs + $progressArgs
$finalArgs   = @('copy', $Source, $Destination) + $filterArgs + @('--max-size', ('{0}M' -f $SplitAboveMiB), '--fast-list',
                 '--transfers', '4', '--checkers', '4') + $uploadArgs + $progressArgs

if ($WhatIf) {
    Write-Host ('scan:    rclone {0}' -f (($lsfArgs + $Source + $filterArgs + @('--checkers', '4')) -join ' '))
    Write-Host ('drive:   rclone {0}' -f (($lsfArgs + '--fast-list' + $Destination) -join ' '))
    Write-Host ('first:   rclone {0}   (new files in: {1})' -f ($copyFirstArgs -join ' '), ($firstPrefixes -join ' '))
    Write-Host ('new:     rclone {0}' -f ($copyNewArgs -join ' '))
    Write-Host ('changed: rclone {0}' -f ($copyChgArgs -join ' '))
    Write-Host ('big:     rclone rcat --size <n> ... "{0}/<path>.partNNNN-of-NNNN"  (files over {1} MiB, {2} MiB pieces)' -f $Destination, $SplitAboveMiB, $PartSizeMiB)
    Write-Host ('final:   rclone {0}' -f ($finalArgs -join ' '))
    exit 0
}

# Single-instance guard: two loops would upload the same files at once, and Drive allows
# duplicate names. A named mutex is released automatically when this process exits.
# https://learn.microsoft.com/dotnet/api/system.threading.mutex
$mutex = New-Object System.Threading.Mutex($false, 'Local\rclone-d-backup-upload')
try { $owned = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
if (-not $owned) {
    Write-Host 'Another upload-d.ps1 is already running (check your other windows). Not starting a second one.'
    exit 2
}

$lastLeft = [long]::MaxValue
$lastFirst = [long]::MaxValue
$stuck = 0
for ($cycle = 1; ; $cycle++) {
    $log = Join-Path $LogDir ('cycle-{0:D3}-{1}.log' -f $cycle, (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Wait-Source

    # 1. Local file list (reused until a full check finds changes).
    if (-not ((Test-Path $localOk) -and (Test-Path $localList))) {
        for ($scan = 1; $scan -le 3; $scan++) {
            Write-LoopLog ('Cycle {0}: scanning {1} (attempt {2} of 3; log: {3})' -f $cycle, $Source, $scan, $log)
            $r = Invoke-RcloneList ($lsfArgs + $Source + $filterArgs + @('--checkers', '4', '--log-file', $log))
            Save-Lines $localList $r.Lines
            if ($r.Code -eq 0) { Save-Lines $localOk @('scan finished without errors'); break }
            Write-LoopLog ('  Scan incomplete (exit {0}, {1} files listed).' -f $r.Code, $r.Lines.Count)
            Wait-Source
        }
    }
    $local = [System.IO.File]::ReadAllLines($localList, $utf8)

    # 2. What is on Drive already.
    $r = Invoke-RcloneList ($lsfArgs + @('--fast-list', $Destination, '--log-file', $log))
    if ($r.Code -eq 3) { $r.Lines = [string[]]@() }   # exit 3 = directory not found: nothing uploaded yet
    elseif ($r.Code -ne 0) {
        Write-LoopLog ('Cycle {0}: listing Drive failed (exit {1}); trying again in 5 min.' -f $cycle, $r.Code)
        Start-Sleep -Seconds 300
        continue
    }
    $onDrive = [System.Collections.Generic.HashSet[string]]::new([string[]]$r.Lines)
    $onDrivePaths = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($line in $r.Lines) { $null = $onDrivePaths.Add($line.Substring($line.IndexOf(';') + 1)) }

    # 3. What is missing: new files, files whose size changed, and pieces of big files.
    $new = New-Object System.Collections.Generic.List[string]
    $newFirst = New-Object System.Collections.Generic.List[string]
    $changed = New-Object System.Collections.Generic.List[string]
    $big = New-Object System.Collections.Generic.List[object]
    $leftBytes = [long]0; $leftParts = 0
    foreach ($line in $local) {
        $i = $line.IndexOf(';')
        if ($i -lt 1) { continue }
        $size = [long]$line.Substring(0, $i)
        $path = $line.Substring($i + 1)
        if ($size -gt $splitBytes) {
            if ($onDrive.Contains($line)) { continue }   # already on Drive as one whole file (uploaded earlier)
            $parts = @(Get-Parts $size $path | Where-Object { -not $onDrive.Contains(('{0};{1}' -f $_.Length, $_.Path)) })
            if ($parts.Count) {
                $big.Add([pscustomobject]@{ Path = $path; Parts = $parts })
                $leftParts += $parts.Count
                foreach ($pt in $parts) { $leftBytes += $pt.Length }
            }
        }
        elseif (-not $onDrive.Contains($line)) {
            if ($onDrivePaths.Contains($path)) { $changed.Add($path) }
            else {
                $isFirst = $false
                foreach ($fp in $firstPrefixes) { if ($path.StartsWith($fp, [System.StringComparison]::Ordinal)) { $isFirst = $true; break } }
                if ($isFirst) { $newFirst.Add($path) } else { $new.Add($path) }
            }
            $leftBytes += $size
        }
    }
    $nFirst = $newFirst.Count; $nNew = $new.Count; $nChg = $changed.Count
    if ($nFirst) { Save-Lines $todoFirst $newFirst.ToArray() }
    if ($nNew) { Save-Lines $todoNew $new.ToArray() }
    if ($nChg) { Save-Lines $todoChg $changed.ToArray() }
    $onDriveCount = $onDrive.Count; $localCount = $local.Count
    $local = $null; $onDrive = $null; $onDrivePaths = $null; $new = $null; $newFirst = $null; $changed = $null; $r = $null
    [GC]::Collect()   # these lists hold ~1 GB for ~1.3 million files; rclone needs the RAM more
    $left = $nFirst + $nNew + $nChg + $leftParts
    $scanState = if (Test-Path $localOk) { 'complete' } else { 'INCOMPLETE, rescanning next cycle' }
    Write-LoopLog ('Cycle {0}: {1} files on Drive; left: {2} new in {3} + {4} other new, {5} changed, {6} pieces of {7} big files = {8:N1} GiB (local list: {9} files, {10}).' -f `
        $cycle, $onDriveCount, $nFirst, ($First -join ', '), $nNew, $nChg, $leftParts, $big.Count, ($leftBytes / 1GB), $localCount, $scanState)

    # 4. Nothing missing: one full checking copy catches anything added or changed since the scan.
    if ($left -eq 0) {
        if (-not (Test-Path $localOk)) { continue }
        Write-LoopLog ('Cycle {0}: everything listed is on Drive; final full check-and-copy (log: {1}).' -f $cycle, $log)
        & rclone @finalArgs --log-file $log
        $code = $LASTEXITCODE
        if ($code -eq 0) {
            Write-LoopLog ('Finished: everything in {0} is on {1}.' -f $Source, $Destination)
            exit 0
        }
        Write-LoopLog ('  Final copy ended with errors (exit {0}); rescanning and trying again.' -f $code)
        Remove-Item -LiteralPath $localOk -ErrorAction SilentlyContinue
        Wait-Source; Start-Sleep -Seconds 60
        continue
    }

    # Stop only when cycles stop making progress (e.g. files that can't be read at all).
    if ($left -ge $lastLeft) { $stuck++ } else { $stuck = 0 }
    $lastLeft = $left
    # No progress: rescan before giving up, in case listed files were deleted or renamed since.
    if ($stuck -ge 1) { Remove-Item -LiteralPath $localOk -ErrorAction SilentlyContinue }
    if ($stuck -ge $MaxStuckCycles) {
        Write-LoopLog ('Stopping: {0} cycles in a row left {1} items to do. Last ERROR lines:' -f $stuck, $left)
        Get-ChildItem (Join-Path $LogDir 'cycle-*.log') | Sort-Object LastWriteTime | Select-Object -Last 2 |
            Select-String -Pattern 'ERROR' -SimpleMatch | Select-Object -Last 30 | ForEach-Object { Write-LoopLog $_.Line }
        exit 1
    }

    # The -First folders go first. If that run had errors and still made progress since the last
    # cycle, the rest waits for a retry; with no progress (unreadable files) the rest goes ahead.
    $failed = $false
    if ($nFirst) {
        Write-LoopLog ('Cycle {0}: uploading {1} new files in {2} first (log: {3}).' -f $cycle, $nFirst, ($First -join ', '), $log)
        & rclone @copyFirstArgs --log-file $log
        if ($LASTEXITCODE -ne 0) { $failed = $true }
    }
    $holdRest = $failed -and ($nFirst -lt $lastFirst)
    $lastFirst = $nFirst
    $restFailed = $false
    if ($nNew -and -not $holdRest -and -not (Test-UploadLimit $log)) {
        Write-LoopLog ('Cycle {0}: uploading {1} new files (log: {2}).' -f $cycle, $nNew, $log)
        & rclone @copyNewArgs --log-file $log
        if ($LASTEXITCODE -ne 0) { $restFailed = $true }
    }
    if ($nChg -and -not $holdRest -and -not (Test-UploadLimit $log)) {
        Write-LoopLog ('Cycle {0}: re-uploading {1} files that changed size.' -f $cycle, $nChg)
        & rclone @copyChgArgs --log-file $log
        if ($LASTEXITCODE -ne 0) { $restFailed = $true }
    }
    foreach ($file in $big) {
        if ($holdRest -or $restFailed -or (Test-UploadLimit $log)) { break }
        Write-LoopLog ('Cycle {0}: uploading {1} pieces of {2}' -f $cycle, $file.Parts.Count, $file.Path)
        $localPath = Join-Path $Source ($file.Path -replace '/', '\')
        foreach ($part in $file.Parts) {
            if (-not (Send-Part $localPath $part $log)) { $restFailed = $true; break }
            Write-LoopLog ('  {0} done' -f $part.Path)
        }
    }
    if ($restFailed) { $failed = $true }

    if (Test-UploadLimit $log) {
        Write-LoopLog ('Cycle {0}: Google''s daily upload limit reached. Waiting {1} h.' -f $cycle, $LimitWaitHours)
        $lastLeft = [long]::MaxValue   # waiting for the quota isn't "no progress"
        $lastFirst = [long]::MaxValue
        Start-Sleep -Seconds ($LimitWaitHours * 3600)
    }
    elseif ($failed) {
        $errs = @(Select-String -Path $log -Pattern 'ERROR' -SimpleMatch).Count
        Write-LoopLog ('Cycle {0}: ended with {1} ERROR lines (dropouts or unreadable files); starting over when {2} answers.' -f $cycle, $errs, $Source)
        Wait-Source
        Start-Sleep -Seconds 60
    }
}
