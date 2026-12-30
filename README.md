# Bear

<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Bear Icon">
</p>

<h3 align="center">Bear</h3>

<p align="center">
  <strong>Schedule scripts and manage background processes on macOS.</strong><br>
  Run commands on demand or on a schedule, check logs, and get notified when a task fails.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B-blue?style=flat-square" alt="Platform">
  <a href="https://www.gnu.org/licenses/gpl-3.0.html"><img src="https://img.shields.io/badge/license-GPL--3.0-blue?style=flat-square" alt="License"></a>
</p>

<p align="center">
  <a href="https://bear.babudiu.com/en/"><strong>Website</strong></a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#script-notifications">Script notifications</a> ·
  <a href="https://github.com/iuxt/Bear/releases">Releases</a> ·
  <a href="README_zh.md">中文文档</a>
</p>

---

<p align="center">
  <a href="docs/screenshots/en.png"><img src="docs/screenshots/en.png" width="900" alt="Bear showing the daily project backup schedule, script, recent runs, and output"></a>
</p>

## Features

- **Menu Bar Resident** — runs in background, always accessible from menu bar
- **Flexible Scheduling** — run a script once, at regular intervals, or on a cron schedule
- **Script Execution** — inline scripts or local files (.sh, .py, .rb, .js)
- **Execution Logs** — stdout/stderr capture, exit codes, duration tracking
- **Background Programs** — start processes at login, restart them on exit, and rotate logs by size
- **Notifications** — macOS system notifications on success/failure (per task)
- **Crontab Import** — import from system crontab with one click
- **Languages** — follow the system language or choose from 11 options in the app
- **macOS 26 Ready** — liquid glass effects on supported systems

## User guide

### Local database

Release builds store tasks and run history in `~/Library/Application Support/iuxt.bear/default.store`. Bear upgrades older databases on a temporary copy and checks task and run IDs before replacing the store. It keeps the original in a sibling `recovery-original-<UUID>/` folder. Protect these copies because they can contain scripts, environment variables and output. Use **Export All Records** for routine backups.

### Import and export

Choose **Export All Records** in **Settings → Import & Export** or the **File** menu to save tasks, run counts, retained history and associated output files in one `.bearrecords` file. Keep it safe. The file is unencrypted and may contain scripts, environment variables and sensitive output. Move external scripts, standalone streaming logs and app preferences separately.

Choose **Import & Restore** and review the task and run counts. Confirming stops running scripts and replaces all records. Runs in progress at export appear as cancelled. Only import trusted files because enabled tasks can run automatically.

Crontab import skips entries that require unsupported behavior, including unescaped % for standard input and the @AppleNotOnBattery condition. Bear leaves these entries intact. Bear leaves `@reboot` unchecked by default. If you select it, the task runs every time Bear opens and the original system startup entry stays active. Only verified, saved tasks can replace entries in the system crontab. Crontab import is disabled during database recovery.

### Background programs

After creating a background process, configure its restart policy, log path, maximum file size, and retained files under the editor’s Settings tab.

Repeated exits use exponential restart backoff: the configured restart delay doubles after each short-lived run, up to 5 minutes (or the configured delay if longer). A run lasting at least 1 minute resets the delay. Stop remains available while waiting for a restart and cancels it; a manual start begins a fresh backoff sequence.

Use **Start at Login** in the detail view or context menu to launch a background process when you log in. Enabling it also enables Bear’s login item. Turning off either the process setting or Bear’s login item prevents the process from starting automatically, even when you open Bear manually. Turning it off leaves the current process running; use Run and Stop to control it. The editor’s Basic tab has the same auto-start setting.

Run supervised programs in the foreground. A shell script can use `exec` to replace itself with the program. When the launcher exits, Bear cleans up remaining children in the same process group. Programs that detach into their own process groups may escape supervision. For a custom log, choose a new path or a file this service previously created.

### Log files

Each scheduled execution creates a separate `.log` file under `~/Library/Logs/Bear/iuxt.bear/<task name>/`, matching its Recent Runs entry. Open the log folder from the task detail view or reveal an individual execution's file in Finder. Characters that cannot be used in folder names are replaced with `-`. Each execution file is capped at 10 MiB and ends with a truncation notice when it reaches the limit. Recent Runs keeps a bounded tail of the execution output.

For new scheduled runs, Bear caches up to the last 8 KiB of each large stream that it can locate exactly in the run file. Details and exports verify the saved range before using it. If the file disappears or the range changes, the cached tail remains available. Manual runs, failed file writes and unmatched streams retain the existing 512 KiB limit per stream.

**Clear Logs** deletes completed scheduled executions' `.log` files and Recent Runs records, and clears the displayed output. The execution count used by scheduling is preserved. An active execution keeps its current record and its file is emptied in place so it can continue writing new output. Manual tasks and background processes empty their files in place, including rotation archives. Deleting execution records or cleaning up expired history also removes their files.

A log retention period of 0 days keeps logs indefinitely. Automatic cleanup and Clear Logs preserve the execution count. Deleting individual completed run records returns only those runs to the task’s remaining allowance.

### Script notifications

To send a notification from a running script, print `@bear:notify` followed by a JSON object on one line of standard output. Include a `title` and an optional `body`.

```bash
echo '@bear:notify {"title":"Backup complete","body":"42 files copied"}'
```

Bear removes the directive from logs. The global notification setting applies, with a limit of 20 script notifications per run.

## Requirements

- macOS 14 (Sonoma) or later
- Apple Silicon or Intel Mac

## Install

### Download

Choose the matching `.dmg` from [Releases](https://github.com/iuxt/Bear/releases) when available. If there are no releases, build from source below.

| File | Architecture |
|------|-------------|
| `Bear-<version>-arm64.dmg` | Apple Silicon (M1/M2/M3/M4) |
| `Bear-<version>-x86_64.dmg` | Intel Mac |
| `Bear-<version>-universal.dmg` | Apple Silicon and Intel Macs |

New release tags and DMG filenames use the `major.minor.patch` version in
[`VERSION`](VERSION).

Apple Development builds use a consistent signing identity across updates. They are not notarized, and Gatekeeper may block them.

When a release is marked **Signed & Notarized**, drag Bear to Applications
and open it normally. Ad-hoc releases built without an Apple Developer
certificate may require **Right-click Bear.app → Open → Open**, or:

```bash
xattr -cr /Applications/Bear.app
```

### Automatic updates

If you use 1.0.0, install a release with Sparkle manually once. Bear then checks daily, downloads updates for the installed architecture, and installs them when you quit. Use **Settings → About** to change the interval or turn off automatic downloads. Choose **Bear → Check for Updates** to check immediately.

When an update is available, the update window shows up to 100 commit titles from the GitHub Release. Choose **View All Commits** for the full history or **View Release on GitHub** for installation instructions and any additional notes.

### Build from Source

```bash
git clone https://github.com/iuxt/Bear.git
cd Bear
./build.sh
```

Use Xcode or Command Line Tools with the macOS 26 SDK or newer. The app still runs on macOS 14 and later.

The script builds a Release app for this Mac, quits the running Bear instance, installs the new app to `/Applications/Bear.app`, and launches it. It requests an administrator password if the installation directory is not writable.

To keep a consistent signing identity across local builds, run `security find-identity -v -p codesigning` and copy the 40-character fingerprint of your Apple Development certificate into `.dev-build/signing-identity`. Create the directory with `mkdir -p .dev-build` first. Git ignores this file. The `BEAR_LOCAL_SIGN_IDENTITY` environment variable takes precedence. Without either setting, `./build.sh` uses ad hoc signing. Switching identities may require granting permissions again.

Once configured, run `python3 scripts/build.py --local-dmg` to create a signed DMG for this Mac in `.dev-build/` while leaving the installed and running app untouched. This local development image is not notarized.

## Website development

The official website uses Hugo and deploys automatically to GitHub Pages.
See [website development and deployment](docs/WEBSITE.md) for local preview,
content editing, and build instructions.

## License

GPL-3.0 © [iuxt](https://github.com/iuxt)
