# rclone-d-backup

Copies a whole Windows drive (`D:\`) into one Google Drive folder (`Backups/D-drive-2026-12-19`) with [rclone](https://rclone.org/). A multi-day upload is unattended: the script waits out Google's daily upload limit and resumes on its own.

**Why it takes days.** Google Drive accepts about **750 GiB of uploads per user per day**. Google doesn't publish this limit, but rclone documents it under [`--drive-stop-on-upload-limit`](https://rclone.org/drive/). Drive also creates only **about 2 new files per second** ([rclone Drive limitations](https://rclone.org/drive/#limitations)). A large drive is therefore limited both by bytes per day and by file count. To cut the file count, re-creatable caches and environments are excluded.

**How it works.** [`upload-d.ps1`](upload-d.ps1) runs [`rclone copy`](https://rclone.org/commands/rclone_copy/) in rounds:

| rclone round ends with | what the script does |
|---|---|
| exit 0 | done, stops |
| `Received upload limit error` in the log (printed by rclone's Drive backend, [drive.go](https://github.com/rclone/rclone/blob/v1.76.0/backend/drive/drive.go)) | waits 6 h, runs again |
| any other error (e.g. a file locked by another program) | waits 30 min and retries; after 3 such rounds in a row it stops and prints the last `ERROR` lines |

`copy` never deletes anything on Drive. Each round skips files already uploaded with the same size and modification time, so re-running the script, for example after a reboot, picks up where it stopped.

## Files

- [`upload-d.ps1`](upload-d.ps1): the retry loop. Parameters: `-Source`, `-Destination`, `-MaxRounds` (15), `-LimitWaitHours` (6), `-ErrorWaitMinutes` (30), `-MaxErrorRounds` (3), and `-WhatIf`, which prints the rclone command and exits.
- [`excludes.txt`](excludes.txt): [rclone filter patterns](https://rclone.org/filtering/). A leading `/` anchors a pattern at the drive root; without one, it matches a folder of that name at any depth. Excluded:
  - system and recycle folders, at any depth (a folder used as a volume mount point has its own unreadable `System Volume Information`)
  - `SteamLibrary`
  - Hugging Face download caches (`hf_cache`, `hf-cache`, `huggingface` and `hf-xet-cache` folders at any depth). Only the downloads are skipped (`hub`, `xet`, `datasets`, `models--*`, `blobs`); small files next to them and `trackio` logs are kept.
  - package and compiler caches at any depth: `uv-cache*`/`uv_cache*`, `torch-cache`, `triton-cache`, `unsloth-cache*`, and the pip, npm and conda download caches in the Linux home backups
  - `.venv`, `venv`, `node_modules`, `__pycache__` and lint/test caches
  - in `upload-d.ps1`, not this file: any folder holding `pyvenv.cfg` (a Python virtual environment under any name, [PEP 405](https://peps.python.org/pep-0405/)) or `CACHEDIR.TAG` (a regenerable cache, [Cache Directory Tagging spec](https://bford.info/cachedir/)), via [`--exclude-if-present`](https://rclone.org/filtering/#exclude-if-present)
  - one unreadable entry in an old Linux backup (`share` next to `Share`, which Linux allows and Windows doesn't; both are the same 42-byte file, and `Share` is still uploaded)
  - symlinks (rclone logs a `NOTICE` for each). WSL-created symlinks can't be read from Windows, and with `--links` they would fail every round.
- [`start-upload.cmd`](start-upload.cmd): double-click launcher that runs `upload-d.ps1` in its own window.
- [`privacy.md`](privacy.md): privacy policy for the personal OAuth client, served at <https://burnycoder.github.io/rclone-d-backup/privacy.html>. Google requires it before **Publish app** can be clicked.
- `logs/`: not committed. Holds `loop.log` (one line per loop event) and `round-NN-<time>.log` (rclone's own log, every copied file and every error).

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
rclone check "D:\" "drive:Backups/D-drive-2026-12-19" --exclude-from excludes.txt --exclude-if-present pyvenv.cfg --exclude-if-present CACHEDIR.TAG --one-way
```

[`rclone check`](https://rclone.org/commands/rclone_check/) compares the MD5 hash of every local file with the hash Drive stores, and lists anything missing or different. It reads the whole drive once, so expect it to take hours.

## To do

- [x] Switch the `drive` remote to your own client ID (above).
- [x] Test-copy a small folder and `rclone check` it.
- [x] Measure the file count and size after exclusions. 2026-12-19: at least 228,780 files and 1,062 GiB (about 4 days at the observed ~3 MiB/s). A lower bound: the listing stopped early when the USB drive dropped out. `rclone size` prints no total if any folder fails, so list with `rclone lsf -R --files-only --format sp` and add up the sizes.
- [ ] Check the health of the USB drive behind `D:\` (SMART data, e.g. with CrystalDiskInfo). Windows' System log shows disk controller errors (event 11) on it since November and paging errors (event 51) since 2026-12-11, growing in number. Don't run `chkdsk /r` on it before the backup is done.
- [ ] Run `start-upload.cmd` until the loop exits 0.
- [ ] Run the `rclone check` above and fix any differences.
