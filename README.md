# rclone-d-backup

Copies a whole Windows drive (`D:\`) into one Google Drive folder (`Backups/D-drive-2026-12-19`) with [rclone](https://rclone.org/). A multi-day upload is unattended: the script keeps going through USB drive dropouts and Google's daily upload limit.

**Why it takes days.** Google Drive accepts about **750 GiB of uploads per user per day**. Google doesn't publish this limit, but rclone documents it under [`--drive-stop-on-upload-limit`](https://rclone.org/drive/). Drive also creates only **about 2 new files per second** ([rclone Drive limitations](https://rclone.org/drive/#limitations)). A large drive is therefore limited both by bytes per day and by file count. To cut the file count, re-creatable caches and environments are excluded.

**Why it's built around dropouts.** The USB drive behind `D:\` disconnects for a moment every hour or two (Windows System log, disk events 11 and 51; see To do). rclone can't resume an interrupted Google Drive upload; a file starts over from zero ([rclone forum](https://forum.rclone.org/t/can-rclone-resume-google-drive-uploads/2931)). A plain `rclone copy` of the whole drive also re-scans every folder on every retry, and a dropout during that scan fails thousands of folders at once.

**How it works.** [`upload-d.ps1`](upload-d.ps1) works in cycles:

1. **Scan once.** It lists every local file to back up ([`rclone lsf`](https://rclone.org/commands/rclone_lsf/) with the filters below) into `state\local.txt`. Later cycles reuse the list instead of re-scanning the drive. A scan cut short by a dropout is retried.
2. **Ask Drive what it has** (`rclone lsf --fast-list`). This only talks to Google, not to `D:\`.
3. **Upload what's missing** (a file with the same path and size counts as done):
   - New files in the `-First` folders (default `Backup`) go first. Everything else waits until none of them is missing, or until a cycle makes no progress on them (files that can't be read), so an unreadable file there can't hold up the rest.
   - New files go in one run limited to those files (`--files-from-raw`: rclone lists only the folders holding them and starts uploading right away) that doesn't re-check Drive (`--no-check-dest`, so `--retries 1`, since a retry would upload twice; see [rclone docs](https://rclone.org/docs/#no-check-dest)). A dropout fails only the few files being read at that moment, and the run carries on. `--order-by size,mixed,75` gives 3 of the 4 upload slots to the smallest files and 1 to the largest, so big files get most of the bandwidth and finish sooner.
   - Files whose size changed since they were uploaded go through a normal checking `rclone copy`, which replaces them rather than adding a duplicate.
   - Files over 10 GiB are uploaded as 1 GiB pieces, `<name>.part0001-of-0044` and so on, with [`rclone rcat`](https://rclone.org/commands/rclone_rcat/). A 40 GiB file needs about 4.5 h at 2.6 MiB/s and would almost never finish between dropouts; a 1 GiB piece takes about 7 minutes. The script checks each piece's MD5 against the MD5 Drive reports. See *Restore a split file* below.
4. **Finish with a full check.** When nothing is missing, one ordinary `rclone copy` scans everything and compares size and modification time, catching files added or changed since the scan. Exit 0 there means done.

After an error it doesn't wait a fixed time: it waits until `D:\` answers again, then one minute. If Google's daily upload limit is hit (`Received upload limit error` in the log, printed by rclone's Drive backend, [drive.go](https://github.com/rclone/rclone/blob/v1.76.0/backend/drive/drive.go)), it waits 6 h. A cycle that leaves as much to do as the one before triggers a rescan. After 3 such cycles in a row, for example files that can't be read at all, it stops and prints the last `ERROR` lines. Nothing on Drive is deleted, except a piece the script just uploaded whose MD5 didn't match.

## Files

- [`upload-d.ps1`](upload-d.ps1): the loop. Parameters: `-Source`, `-Destination`, `-First` (`Backup`), `-SplitAboveMiB` (10240), `-PartSizeMiB` (1024), `-LimitWaitHours` (6), `-MaxStuckCycles` (3), `-StateDir`, `-LogDir`, and `-WhatIf`, which prints the rclone commands and exits.
- [`excludes.txt`](excludes.txt): [rclone filter patterns](https://rclone.org/filtering/). A leading `/` anchors a pattern at the drive root; without one, it matches a folder of that name at any depth. Excluded:
  - system and recycle folders, at any depth (a folder used as a volume mount point has its own unreadable `System Volume Information`)
  - `SteamLibrary`
  - Hugging Face download caches (`hf_cache`, `hf-cache`, `huggingface` and `hf-xet-cache` folders at any depth). Only the downloads are skipped (`hub`, `xet`, `datasets`, `models--*`, `blobs`); small files next to them and `trackio` logs are kept.
  - package and compiler caches at any depth: `uv-cache*`/`uv_cache*`, `torch-cache`, `triton-cache`, `unsloth-cache*`, and the pip, npm and conda download caches in the Linux home backups
  - `.venv`, `venv`, `node_modules`, `__pycache__` and lint/test caches
  - in `upload-d.ps1`, not this file: any folder holding `pyvenv.cfg` (a Python virtual environment under any name, [PEP 405](https://peps.python.org/pep-0405/)) or `CACHEDIR.TAG` (a regenerable cache, [Cache Directory Tagging spec](https://bford.info/cachedir/)), via [`--exclude-if-present`](https://rclone.org/filtering/#exclude-if-present)
  - one unreadable entry in an old Linux backup (`share` next to `Share`, which Linux allows and Windows doesn't; both are the same 42-byte file, and `Share` is still uploaded)
  - symlinks (rclone logs a `NOTICE` for each). WSL-created symlinks can't be read from Windows, and with `--links` they would fail every run.
- [`start-upload.cmd`](start-upload.cmd): double-click launcher that runs `upload-d.ps1` in its own window.
- [`privacy.md`](privacy.md): privacy policy for the personal OAuth client, served at <https://burnycoder.github.io/rclone-d-backup/privacy.html>. Google requires it before **Publish app** can be clicked.
- `logs/`: not committed. Holds `loop.log` (one line per loop event, including how much is left) and `cycle-NNN-<time>.log` (rclone's own log: every copied file and every error). `round-NN-*.log` files are from the earlier version of the loop.
- `state/`: not committed. `local.txt` is the scanned file list (`size;path`); `local.ok` marks that scan as complete. Delete `local.ok` to force a rescan.

## Setup

1. Install rclone: `winget install Rclone.Rclone`.
2. Have a Google Drive remote called `drive` (`rclone config`, type `drive`, scope `drive`).
3. Give that remote **your own OAuth client ID**. rclone's built-in shared client ID "will stop working during 2026" ([rclone docs](https://rclone.org/drive/#making-your-own-client-id)). The click-by-click steps are below.

### Your own Google Drive client ID (about 10 minutes)

These steps follow [rclone's guide](https://rclone.org/drive/#making-your-own-client-id) and use the Google Cloud console labels as of late 2026.

1. Open <https://console.cloud.google.com/projectcreate>. For **Project name**, type `rclone` and click **Create**. When it finishes, make sure the project picker at the top left shows **rclone**. If it doesn't, click it and pick `rclone`.
2. Open <https://console.cloud.google.com/apis/library/drive.googleapis.com> and click **Enable**.
3. Open <https://console.cloud.google.com/auth/overview> and click **Get started**:
   - App Information: **App name** `rclone`, **User support email** your address. Click **Next**.
   - Audience: choose **External** and click **Next**.
   - Contact Information: type your address and click **Next**.
   - Finish: tick *I agree to the Google API Services: User Data Policy*, then click **Continue** and **Create**.
4. In the left menu, click **Data Access**, then **Add or remove scopes**. Scroll to **Manually add scopes** and paste:
   ```
   https://www.googleapis.com/auth/docs,https://www.googleapis.com/auth/drive,https://www.googleapis.com/auth/drive.metadata.readonly
   ```
   Click **Add to table**, then **Update**, then **Save** at the bottom of the page.
5. In the left menu, click **Audience**. Under **Test users**, click **+ Add users**, enter your address and click **Save**. Then, under **Publishing status**, click **Publish app** and **Confirm**. In "Testing" status, Google expires the login after 7 days, which would break a multi-day upload. If **Publish app** is greyed out, Google wants a home page URL and a privacy policy URL under **Branding** first (rclone's guide, step 9).
6. In the left menu, click **Clients**, then **+ Create client**. Set **Application type** to **Desktop app** and **Name** to `rclone`, then click **Create**.
7. A dialog shows the **Client ID** and **Client secret**. Copy both right away, or click **Download JSON**, because the secret may not be shown again.
8. In PowerShell, run:
   ```
   rclone config update drive client_id YOUR_CLIENT_ID client_secret YOUR_CLIENT_SECRET scope drive
   ```
   A browser opens:
   - Pick the Google account that owns the Drive.
   - On *Google hasn't verified this app*, click **Advanced**, then **Go to rclone (unsafe)**. This screen is normal for a personal client.
   - Tick **Select all** or the Drive checkbox, then click **Continue**.
   - When the page says *Success*, the command finishes. If no browser opens, run `rclone config reconnect drive:`.
9. Check it: `rclone about drive:` should print quota numbers *without* the "shared client_id is being retired" NOTICE.

The remote keeps `scope = drive`, so all your existing Drive files stay visible after the switch.

## Run

```powershell
# See the exact rclone command without copying anything
powershell -ExecutionPolicy Bypass -File .\upload-d.ps1 -WhatIf

# Small real test first: a 2-file folder into a scratch Drive folder
rclone copy "D:\Untitled Folder" "drive:Backups/rclone-test" --progress
rclone check "D:\Untitled Folder" "drive:Backups/rclone-test" --one-way

# Full run: double-click start-upload.cmd, or start it from a terminal via Explorer:
explorer.exe C:\Users\Happy\rclone-d-backup\start-upload.cmd
```

`start-upload.cmd` opens its own window titled *D:\ to Google Drive upload*. Leave that window open. After a reboot, or if the window was closed, double-click the file again and it resumes. Only one copy of the loop runs at a time: a second one exits with code 2.

Start it through Explorer or a double-click, not from an editor's or app's built-in terminal. Those terminals kill every process started from them, including new windows, when the tab or app closes. That is how the first run of this upload died.

## Verify when it's done

```powershell
rclone check "D:\" "drive:Backups/D-drive-2026-12-19" --exclude-from excludes.txt --exclude-if-present pyvenv.cfg --exclude-if-present CACHEDIR.TAG --max-size 10240M --one-way
rclone dedupe --dedupe-mode list "drive:Backups/D-drive-2026-12-19"
```

[`rclone check`](https://rclone.org/commands/rclone_check/) compares the MD5 of every local file with the MD5 Drive stores, and lists anything missing or different. It reads the whole drive once, so expect it to take hours. `--max-size 10240M` leaves out the files stored in pieces, whose pieces were already MD5-checked on upload. Drive allows two files with the same name in one folder, so [`rclone dedupe --dedupe-mode list`](https://rclone.org/commands/rclone_dedupe/) only lists any duplicates; it doesn't change anything.

### Restore a split file

Download the pieces and join them in order (the zero-padded numbers sort correctly):

```powershell
rclone copy "drive:Backups/D-drive-2026-12-19/AI/some/folder" .\restore --include "embeddings.npy.part*"
cmd /c copy /b ".\restore\embeddings.npy.part*" ".\embeddings.npy"
```

Tested on a 25 MiB file in 4 MiB pieces: the joined file had the same MD5 as the original.

## To do

- [x] Switch the `drive` remote to your own client ID (above).
- [x] Test-copy a small folder and `rclone check` it.
- [x] Measure the file count and size after exclusions. 2026-12-19: at least 228,780 files and 1,062 GiB (about 4 days at the observed ~3 MiB/s). A lower bound: the listing stopped early when the USB drive dropped out. `rclone size` prints no total if any folder fails, so list with `rclone lsf -R --files-only --format sp` and add up the sizes.
- [ ] Check the health of the USB drive behind `D:\` (SMART data, e.g. with CrystalDiskInfo). Windows' System log shows disk controller errors (event 11) on it since November and paging errors (event 51) since 2026-12-11, growing in number. Don't run `chkdsk /r` on it before the backup is done.
- [ ] Run `start-upload.cmd` until the loop exits 0. After a reboot, start it again; it doesn't start by itself.
- [ ] Run the `rclone check` and `rclone dedupe --dedupe-mode list` above and fix any differences.
