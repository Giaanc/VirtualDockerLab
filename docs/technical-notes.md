# VirtualDockerLab technical notes

What you cannot see by reading the code: why each piece is built the way it is, and what was measured to decide it. If you are going to change something, read the section that covers it first.

[Versión en español](technical-notes.es.md)

## Pieces

| Piece | What it does |
|---|---|
| `cloud-init/` | Templates the VM uses to configure itself on first boot: user `dvm` (SSH key only), the services and `docker-vm-setup`, the script that installs the packages (Docker Engine from the official repository, `dnsmasq`) and enables the services. `guest-sync.py` is not a template: it is the script that writes those same files again into a VM that already exists and starts that setup script. |
| `scripts/create-vm.ps1` | Downloads the Ubuntu image, imports it with `ovftool`, adjusts the `.vmx` and waits for cloud-init to finish. |
| `scripts/configure-windows.ps1` | SSH aliases, Docker context, scheduled task and the look of the panel's console. |
| `scripts/docker-vm.ps1` | `start`, `stop`, `status`. SSH runs it before every connection to power the VM on if needed. |
| `scripts/sync-vm.ps1` | Brings an existing VM up to date, files, packages and commands: compares a signature kept in the VM and, if it differs, sends `cloud-init/guest-sync.py` through SSH, which writes the files and starts the setup. The panel runs it every time it opens; it can also be run by hand. |
| `scripts/build.ps1`, `scripts/common.ps1`, `scripts/hosts-docker.ps1`, `scripts/install-docker-client.ps1` | Build, shared functions, the Windows `hosts` file and the Docker client without Docker Desktop. |
| `install.ps1`, `uninstall.ps1`, `update.ps1`, `upgrade-ubuntu.ps1` | What you run by hand: install, remove, fetch a new version of the project and move the VM to another Ubuntu LTS. |
| `tests/` | Tests for the code that modifies the user's own files (`~/.ssh/config`, `~/.docker/config.json`, `hosts`), for `check-running.exe` and for the translations. They only use temporary files. |
| `launcher/start-minimized.cs` | Opens the panel minimized without taking focus. |
| `launcher/check-running.cs` | What SSH runs before every `docker` command: returns at once if the VM is already running, and calls `docker-vm.ps1` for everything else. |
| `panel/` | The panel: a C# console application built with Spectre.Console. |

Per-machine data lives in `%LOCALAPPDATA%\docker-vm\`: `config.json` (paths to `vmrun.exe` and the `.vmx`, IP), `panel.log`, `window.txt` (window position) and `panel-launched.txt` (a marker so the panel is not requested twice in a row).

- **Language.** The translations are the files in `lang\`. English is the default, whatever the Windows display language is; the order is the environment variable `VDL_LANG`, then `language` in `config.json`, then English. The panel applies a change of language (`F2`) without restarting: it reloads the translation table. It writes `config.json` by replacing the file, not by editing it in place, because the check SSH runs before every `docker` command reads that file at any moment and must never find it half written.

## How `docker` reaches the VM

The Docker context `docker-vm` points to `ssh://docker-vm`. Every `docker` command opens an SSH connection and, before connecting, SSH evaluates this line of `~/.ssh/config`:

```
Match originalhost docker-vm !exec "<install folder>/bin/check-running.exe"
    ProxyCommand powershell ... -Command exit 1
```

`check-running.exe` answers the usual case by itself: the VM is running (VMware's `.lck` is there), port 22 answers, the panel is open and there is no marker of a shutdown, an upgrade or a session that is ending. In any other case it runs `docker-vm.ps1 start` and returns its exit code: the script starts the VM with `vmrun start ... nogui` and waits for port 22, or opens the panel, or refuses.

- **Why a program and not the script.** Until 2.3.3 the line called PowerShell every time. Starting PowerShell only to see that the VM was already running was most of what a `docker` command cost. Measured with `ssh docker-vm true`, 20 runs each: 364 ms of CPU and 408 ms of waiting with the script, 70 ms and 205 ms with the program. `docker` opens one connection per command, and tools that call it many times (test suites, `docker compose`) kept several cores busy with it: Task Manager shows them as short-lived processes.
- **It must decide the same as the script.** The conditions are repeated in both places. If the fast path of `docker-vm.ps1 start` changes, `check-running.cs` has to change with it (`tests\check-running.tests.ps1` covers each condition).
- **Why not a connection that stays open.** It would be faster still, but the Windows SSH client cannot share a connection (`ControlMaster`), and a tunnel would leave Docker's API, which amounts to root in the VM, on a `localhost` port with no password.
- **When the folder's path needs quotes.** The line then calls PowerShell directly, as before 2.3.4: `powershell ... -EncodedCommand <base64>`, by its full path (with a bare `powershell`, `cmd.exe` would first run a `powershell.cmd` sitting in the folder `docker` is used from). It works the same, only slower. To get the fast check, keep the project in a path with only plain letters, digits, `.`, `_` and `-`.
- **Why it is encoded in that case.** The Windows SSH client runs `exec` through `cmd.exe` and the one shipped with Git for Windows through `sh`. There is no way to quote a path with spaces that works for both (four variants were tried). `-EncodedCommand` is a single word with no quotes. `-OutputFormat Text` and `$ProgressPreference = 'SilentlyContinue'` keep PowerShell from writing `#< CLIXML` to the error output of every command.
- **Why it is negated (`!exec`).** If the script does not power the VM on (it could not, Windows is ending the session, a migration is running), SSH would still try to connect to a VM that is off, and `docker` passes `ConnectTimeout=30` and retries: 66 s measured before the error shows. With the condition negated, the block only applies when the command fails, and its `ProxyCommand` cuts the connection on the spot: `docker` reports in about 2 s, with the script's message. When the command succeeds the block does not apply and the connection is the normal one.
- **`Match all` at the end of the block.** A `Match` line opens a condition that lasts until the next `Host` or `Match`; without closing it, any general options the user had right after would only apply to `docker-vm`.
- **Two aliases.** `docker-vm-panel` is identical but does not go through `Match`: the panel uses it, and the panel only exists while the VM is on. It saves the check on every query.

## The one-minute wait at startup (ARP)

Symptom: some power-ons took 57–71 s instead of about 13 s, although the VM itself booted in 10 s.

Cause, measured: if Windows fails to resolve the VM's address through ARP (because it is still booting), **it does not try again until about 60 s later**, even while packets keep being sent to it. Probing a free address on the same network, the neighbor entry stays about 63 s in the `Incomplete` state before retrying. On a loaded machine the VM boots 2–3 s slower and loses that race.

What does **not** work: retrying the connection, or calling `SendARP` (it also just waits).

Fix: the VM announces itself. `docker-vm-announce.service` pings the Windows address a few times as soon as the network is up; to do so the VM sends an ARP request for Windows, and from that request Windows learns the VM's address. The same test before and after: 65.6 s → 13.8 s.

The service only acts at boot. If the VM's network link drops while it is running (for example when a VPN connects and resets VMware's adapters), the one-minute wait can happen again.

## The panel opens without taking focus

Requirement: opening it must not pull anyone out of a full-screen game.

- **Scheduled task.** The panel cannot be a child of the process that powered the VM on (some `docker` command), because it would die with it. `docker-vm.ps1` runs the task `docker-vm - panel`, which starts the panel in the user's session.
- **Own launcher.** `CreateProcess` with `SW_SHOWMINNOACTIVE` makes the console start minimized, without the flash of creating it and minimizing it afterwards.
- **The launcher must stay alive for about 3 s** (`/return-focus:3000`). If it exits at once, the new console ends up with keyboard focus even though it is minimized and invisible: whatever you type goes to the panel. Measured four times, alternating: 1.4 s of stolen focus when it exits at once, no focus change when it stays alive. During those seconds it also watches: if the new console did end up with focus while minimized, it hands it back to the previous window. In the measurements that hand-back was never needed.
- **Classic console (`conhost`), not Windows Terminal.** Terminal ignores the request to start minimized and, since all its windows share one process, it takes focus.
- **One request only.** `docker` sometimes opens two SSH connections almost at once; a timestamp keeps the panel from being requested twice within 5 s, and the panel uses a mutex so it never runs twice.

## Console appearance

`conhost` reads its settings from `HKCU\Console\<initial title>`; the launcher sets that title with `/title:docker-vm`.

- **Consolas, not Cascadia.** In the classic console, Cascadia Mono leaves box-drawing lines dashed at any size; Consolas joins them.
- **Symbols.** With Consolas, a symbol the font lacks is drawn as an empty box when it sits alone in its own colour run (it happened with `❯`, `▶` and `↻`). The panel only uses symbols Consolas has or that draw correctly even on their own: `► » ● ○ ◆ ■ ✚ ✖ ♥ ‖ → ↑ ↓` and the blocks `█ ▁▂▃▄▅▆▇` used for bars.
- **Last column left free.** Writing up to the right edge and then clearing the rest of the line eats the last character; the panel draws one column short.

## Closing the window shuts the VM down

The panel registers a console control handler. When the window is closed, the user logs off or Windows shuts down, it requests `vmrun stop ... soft` and waits 2.5 s, within the roughly 5 s Windows allows before ending the process; the shutdown carries on inside VMware. `Ctrl+C` is read as an ordinary key: in the menu it shuts down (asking first if containers are running) and in the other views it goes back.

The `.vmx` carries `powerType.powerOff = "soft"` so that powering off from VMware is orderly as well.

### Shutting Windows down or logging off

The console handler is no use here: Windows does not deliver `CTRL_LOGOFF_EVENT` or `CTRL_SHUTDOWN_EVENT` to a console program that loads `user32.dll`, and the panel does (icon, window position). So it creates a window of its own, top-level and never visible, that receives `WM_QUERYENDSESSION` and `WM_ENDSESSION`.

- `WM_QUERYENDSESSION` only asks, and the user can still cancel: the panel shuts nothing down, it just records the reason for the wait with `ShutdownBlockReasonCreate`.
- `WM_ENDSESSION` with the session really ending: it requests the shutdown and does not return until the VM is off (up to 150 s), which is what makes Windows wait. If it arrives with the session end cancelled, it only removes the reason.
- If the one asking is an installer that wants to close programs (`ENDSESSION_CLOSEAPP`, the Restart Manager), the VM is left alone.
- When the session ends it leaves the marker `session-ending.txt`: for 2 minutes `docker-vm.ps1` refuses to power the VM on, so that a program that keeps calling `docker` does not revive it on the way out.

Tested by sending those messages to the window: cancelled, the VM stays on; installer, it stays on; real end, off in 1.2 s and a later `docker ps` does not power it back on. Not tested with a real Windows shutdown.

### The panel must not be wrong about whether the VM is on

- It only considers the VM off if `vmrun list` answered correctly twice in a row without listing it. If `vmrun` fails or does not answer, the VM is assumed to be on: one panel too many is better than a running VM with no panel.
- After requesting a shutdown it checks that the VM really went off; if not (up to 150 s), it returns to the menu and says so.
- While it shows "off" it keeps looking: if someone powers the VM on again in those seconds, the panel does not close.
- The `.vmx` path is compared case-insensitively and with non-ASCII runs collapsed, because `vmrun` does not write in the console's encoding.

### Using `docker` right after closing the panel

When a shutdown is requested, the marker `stopping.txt` is written. If `docker-vm.ps1 start` finds it fresh, it does not trust that the VM still answers: it waits until VMware reports it off and powers it on again. Measured: `docker ps` immediately after closing the panel answers in about 15 s, with the VM and the panel back up.

## Window position

It is saved when the window is moved and when it is closed, and restored on start without leaving the minimized state (`SetWindowPlacement`). While visible, the window's real position is used, because `GetWindowPlacement` does not reflect a window snapped to half the screen and, for a maximized one, returns the previous position. If the saved monitor is not connected nothing is restored, and the position is kept in case it comes back.

## The log view

The log opens with the last 500 lines, which come from `docker logs --tail 500 -f` and keep following live. When the user scrolls up to the first loaded line, or presses `Home`, the earlier part is requested with `docker logs --until <timestamp of the first loaded line>`, up to 200,000 lines in total; for a longer log the panel says so. Lines are ordered by Docker's own timestamps (`--timestamps`) and not by arrival, because stdout and stderr reach the panel through different pipes and their relative order would be lost. If the container is removed while its log is open, the lines already loaded stay on screen.

## Network and names

- VMware's NAT network (VMnet8) uses a different subnet on every installation. The installer derives it from the Windows address on that adapter (`.1`); the gateway is `.2` and the VM uses `.10` by default, outside the range VMware hands out over DHCP (from `.128`).
- Inside the VM, Docker uses `10.209.0.0/24` and `10.210.0.0/16`, away from `172.16.0.0/12`, where company networks and VPNs usually live.
- `host.docker.internal` inside containers is resolved by `dnsmasq` in the VM. A single DNS server in `daemon.json`: with two, Alpine (musl) images query both and the name fails intermittently.

## Installer pitfalls found while testing

- `vmrun upgradevm` finishes the upgrade in a couple of seconds but sometimes never returns (seen on Workstation 26). `create-vm.ps1` waits for the hardware version in the `.vmx` to change and then closes `vmrun`.
- In Windows PowerShell 5.1 with `$ErrorActionPreference = 'Stop'`, redirecting a native program's error output (`2>&1` or `2>$null`) turns anything it writes there into a terminating error. External programs are called through `Invoke-Native` in `scripts/common.ps1`.
- Passing an empty string to `ssh-keygen -N` is lost or becomes literal quotes depending on the PowerShell version; the key is created through `Start-Process` with the whole argument line.

- `Read-Host` fails in a `-NonInteractive` session, but with the input redirected and used up it returns nothing instead; and for `-notmatch` nothing is not a "no" (`$null -notmatch '^y'` is false), so a "(y/N)" question went ahead as if answered yes. The answer is compared as a string (`"$r" -notmatch ...`); where going ahead stops containers (`upgrade-ubuntu.ps1 -DeleteSnapshot` with the VM running) a missing answer is an error.
- `config.json` stores the path of the `.vmx`, and `install.ps1 -ExistingVmx` accepts any path, so that file alone does not prove the VM is one of ours. `create-vm.ps1` leaves `created-by-docker-vm.txt` in the folder of a VM once it has finished creating it, and `uninstall.ps1 -DeleteVm` deletes without asking only a VM that has it (`Test-VmMarker` in `scripts/common.ps1`; the name 1.0.0 gave the file counts too). Without the file, `-DeleteVm` falls back to the typed confirmation, and in a session that cannot ask the VM is kept. A `.vmx` that cannot be seen (a disk that is not connected) is never deleted, because nothing can be checked about it and it could come back into view while the uninstall runs; and the SSH key goes only with a VM that was really deleted, so a VM that VMware could not delete does not end up unreachable as well. Tested by running `uninstall.ps1` against test folders with a stand-in `vmrun` that only records what it is asked: until 2.3.1 it asked for a VM without the file to be deleted.

## Versions and updates

- **Ubuntu.** `create-vm.ps1` queries `https://changelogs.ubuntu.com/meta-release-lts`, Canonical's list of LTS releases, and picks the latest supported one; `-Ubuntu` pins another. The Docker repository line uses the codename the system itself reports (`VERSION_CODENAME`), so the cloud-init template does not depend on the release.
- **The VM's system.** `docker-vm-update` (a systemd timer, 3 minutes after boot, at most every `DAYS` days). It is a `simple` service with an `ExecStop` that waits for its process, so shutting the VM down does not cut a package installation in half. During the run the Docker packages are held with `apt-mark hold`, because updating them restarts the engine and would cut a build or freshly started containers short; a marker lets the hold be undone if the run is interrupted.
- **Docker.** At the end of that run the new Docker version, if there is one, is downloaded and the marker `docker-pending` is left. On the next boot, `docker-vm-update-docker.service` installs it before `sockets.target`: SSH and Docker are socket-activated, so until it finishes nobody can be using Docker, and Windows, which is waiting for port 22, just waits a little longer. Measured by downgrading Docker from 29.10.2 to 29.10.1 in test VMs: 14.2 s to SSH against 9.2 s for a normal boot on Ubuntu 24.04, and 14.0 s against 11.6 s on 26.04; containers with a restart policy start only once, already on the new version. Three things were needed to install that early in the boot:
  - A temporary `policy-rc.d`, so the installation does not try to start services: Docker starts afterwards, in its normal order.
  - Removing from apt everything that goes through the system bus (D-Bus): the PackageKit notification in `DPkg::Post-Invoke` and the shutdown and sleep inhibitors (`DPkg::Inhibit-Shutdown`, plus `DPkg::Inhibit-Sleep` in apt 3). The bus waits for `basic.target`, which waits for this service, so those calls never returned and the service ran out of time. `DBUS_SYSTEM_BUS_ADDRESS` is also pointed at an address that does not exist, so that a new call added by a future version fails at once instead of waiting.
  - Announcing the VM to Windows from the script itself, because the announce service also waits for `basic.target`.

  There is a single attempt per download: if the installation fails (tested by emptying the package cache: a 12.5 s boot), Docker starts with the version it had and the next run prepares it again. The service has a 75 s limit and an `ExecStopPost` that removes the `policy-rc.d` no matter what; with the installation hung on purpose, the VM was reachable after 85 s, within the 90 s Windows waits. `docker-vm-update now` updates everything on the spot.
- **This project.** The `VERSION` file is what gets compared: the GitHub releases are only for people reading the repository, and `.github/workflows/release.yml` creates the release of a version when `VERSION` changes on `main`, with that version's section of `CHANGELOG.md` as its notes. The panel reads it from `raw.githubusercontent.com` at most once a day (it caches the result in `update-check.json`) and only notifies. `update.ps1` uses `git merge --ff-only`, so it never overwrites local changes, and it ends the panel process without going through its normal close so the VM is not shut down. `config.json` stores the version that ended up installed: if the installation fails after the download, the code is ahead of what is installed, and running `update.ps1` again finishes it. It also stores whether the Docker context should be left active (`-NoActivateContext`), so that an update does not change it.
- **Files, packages and commands inside the VM.** cloud-init runs once, so a new version of the project did not reach a VM that already existed: until 2.1.0 not even its files, and until 2.2.0 not its packages or commands. `scripts/sync-vm.ps1` renders `user-data.yaml` for the installed VM and sends `cloud-init/guest-sync.py`, with the rendered template inside it, through SSH; the script, run as root in the VM, writes again every file of the template's `write_files` section whose content or permissions differ. It reads the template instead of keeping a second list of files, so a file added to the template reaches existing VMs without anything else being touched. Then it runs `systemctl daemon-reload`, starts the setup service (below), starts the update timer (restarting it if its file changed) and restarts `dnsmasq` only if its configuration changed. The decisions:
  - **How it decides.** By a signature: the project version plus a hash of exactly what would be written (the rendered template) and of the script that writes it, so a change to either makes it run again. The signature is kept in the VM (`/var/lib/docker-vm/files-signature`) and not on Windows, so that a VM restored from an old VMware snapshot is noticed too: a record on Windows would go on saying "up to date" about a VM whose files went back in time. Comparing costs one short SSH connection that reads that file. It goes straight to the VM (`-F none`), without the user's SSH configuration, which includes the line that powers the VM on: nothing in this process can start the VM or depends on it. A VM just created has no signature yet; the first run finds no file to change and nothing missing, and only records it.
  - **Why the panel triggers it.** The panel is the piece that lives for as long as the VM is on. The command that powers the VM on belongs to some `docker` invocation, and whatever it starts dies with it (the reason the panel itself is started by a scheduled task, see [The panel opens without taking focus](#the-panel-opens-without-taking-focus)). The panel runs `sync-vm.ps1 -IfNeeded -Quiet` 8 s after it opens, which covers every power-on and also the moment `update.ps1` reopens it, which is when a new version arrives. If it fails (the VM still starting, SSH not answering yet, the setup failing) it tries again every 2 minutes, up to four attempts in all, each with a limit of 10 minutes so that downloading and installing a package fits (if the limit runs out, the panel ends its process but the installation goes on inside the VM, see below); after the fourth it waits for the next time the panel opens. The script's exit code is what the panel reads (0 current, 3 updated, 2 the VM is not running, 1 error); a change or a failure leaves a line in `panel.log`.
  - **Why the script is sent every time.** Nothing new has to be installed in the VM: it only needs Python 3 and PyYAML, which cloud-init already requires, so Ubuntu's cloud images have them. The script that runs is always the one in the installed project, and since the signature covers it, a fix to it reaches the VM too. And there is no copy inside the VM that would itself have to be brought up to date. It goes through standard input because it does not fit on a command line.
  - **Atomic replacement.** Each file is written next to its destination and renamed over it: a program that is reading the old one (the updater may be running) keeps the one it opened, and nobody sees half a file. Content and permissions are compared, and the permissions are set on the new file before the rename.
  - **One idempotent script, for the first boot and for existing VMs.** Before 2.2.0 the template held the packages in a `packages:` list and the rest in `runcmd`: Docker's repository, its packages, the services. Running `runcmd` again in an existing VM was ruled out: it was written to run once (it would reinstall Docker and repeat its restarts). So the same steps are now a script that is itself a file of the template, `/usr/local/sbin/docker-vm-setup`, written to be run any number of times: it installs only the packages of its two lists (`BASE` and `DOCKER`) that `dpkg-query` reports as missing, downloads Docker's key only if it is not there, writes the repository only if no file in `/etc/apt/sources.list.d/` already points to `download.docker.com` (an Ubuntu release upgrade rewrites it in its own form, and a second line would duplicate it) and enables the services, which is harmless to repeat. On the first boot cloud-init only runs `systemctl start docker-vm-setup.service`; in an existing VM `guest-sync.py` writes the script like any other file and starts the same service. That is why a package or a command added later reaches every VM: it is added to the script (to a list, or as a new step that checks before acting) and nothing else changes. Two consequences. It runs whenever the signature differs, which is with every new version of the project and not only when the script changed; with nothing missing it only checks and ends. And it only adds: a package that a later version stops listing is not removed from existing VMs, which would need a step of its own.
  - **Why it runs as a service.** `docker-vm-setup.service` is a `oneshot` that is started on demand (it is not enabled) with a 30-minute limit. Running the script straight through the SSH connection would tie it to that connection, and an installation of packages cut in the middle leaves them half installed: the panel ends its process after 10 minutes and a connection can drop. As a service it finishes even if the session that asked for it ends, and a second request (the panel's next attempt, or a manual `sync-vm.ps1`) waits for the run in progress instead of starting another on top of it.
  - **How Docker is protected.** At the start the script notes whether Docker is running; if it is, the VM is in use and nothing may restart it. The base packages do not touch it. If one of Docker's own packages has to be installed (a plugin removed by hand, or one that a later version adds), a temporary `policy-rc.d` that answers 101 keeps the installation from starting or restarting any service: the same device the Docker update at boot uses (only that part of it, since the D-Bus workarounds are for the early boot). The file carries the mark `docker-vm-setup`, it is removed as soon as the installation ends, and a run that finds one left by an interrupted run removes it before anything else. When Docker is not running (on the first boot, or in a VM where it was stopped by hand) nobody is using it, so the script does start it and restarts `dnsmasq`, which listens on Docker's bridge and so needs the engine up.
  - **When it fails.** A step that fails does not stop the script: it goes on to the next one and ends with exit code 1. The service then ends as failed, `guest-sync.py` prints `vdl-sync: error docker-vm-setup failed` and returns 1 before writing the signature, `sync-vm.ps1` reports the error and exits with 1, and the panel tries again as described above. The old signature is removed as soon as a run starts and the new one is the last thing written, so a VM is marked as up to date only after a complete run (a run that fails halfway does not leave the new files under the old signature, which would also fool the previous version of the project if you went back to it), and the check finds a mismatch again at every power-on, which is what keeps the retry going. The files already written stay written and the next attempt finds them right. The log is `/var/log/docker-vm-setup.log` in the VM (the script's own lines and apt's output).
  - **What it leaves out on purpose.** Docker is not restarted: it would cut short the containers and builds in use, the same reason the updater only downloads Docker's new version while the VM is on. And `/etc/docker/daemon.json` and `/etc/docker-vm-update.conf` are written only if missing, because the user may have changed them (registry mirrors, the update interval).
  - **VMs created by 1.0.0.** The first run also moves them to the English names: it stops and disables the old units (`docker-vm-actualizar*`, `docker-vm-anunciar.service`), removes them together with `/usr/local/sbin/docker-vm-actualizar` and `/etc/docker-vm-actualizar.conf`, and carries over what they held: the interval (`DIAS` becomes `DAYS`), the date of the last system update (the file is renamed, which keeps its modification date, and that is what the updater looks at), the marks of a Docker update held or already downloaded, and the update log.

  Tested on real VMs: one created by 2.1.1 received the setup script and ran it with Docker untouched; a simulated later version that added a package the image does not have (`figlet`) and a one-time command was applied to that VM in about 5 s without restarting Docker; a version with a package that does not exist failed and left the VM without a signature, and the next run repaired it, even when it was the version the VM had before; a Docker plugin removed by hand was installed again with Docker running and not restarted; a new VM was created through `create-vm.ps1` on Ubuntu 24.04 and 26.04 (47 and 52 s); and one created by 1.0.0 was brought to the current state with Docker and its container untouched.
- **Moving LTS.** `upgrade-ubuntu.ps1` relies on a VMware snapshot taken with the VM powered off. The upgrade runs inside the VM as a transient systemd unit (it does not depend on the SSH connection, which may drop during the process) and leaves its exit code in a file the script polls. It runs in two phases with a reboot in between (`dist-upgrade`, reboot, `do-release-upgrade`), because `do-release-upgrade` refuses to start with a reboot pending. The revert to the snapshot sits in a `finally`, so it also happens on `Ctrl+C`; the `exit 1` of a failed run sits inside that block too, because on `Ctrl+C` PowerShell runs the `finally` and nothing after it (with the exit after the block, an interrupted upgrade ended with exit code 0; inside it, the code is 1 and a console where the script was typed stays open, which `$Host.SetShouldExit` would close); and the script does not start if it finds a snapshot from an earlier migration. While it runs the marker `upgrading.txt` exists, holding the id of the migrating process; as long as that process is alive, `docker-vm.ps1` refuses to power the VM on.

## Known limits

- No Windows folders are mounted in the VM: `-v C:\...:/path` does not work. `docker build` does, because it sends the context to the engine. Alternatives: `docker cp`, named volumes.
- Published ports are on the VM's IP (`host.docker.internal` if you ran `hosts-docker.ps1`), not on `localhost`.
- One VM per user: the names (aliases, context, task) are fixed.
- Untested: a real Windows shutdown with the VM on (only the simulated notices); panel window maximized or snapped; the Ubuntu image download done by the installer itself (in the tests the image was already downloaded and only its SHA-256 was verified).
