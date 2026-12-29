# VirtualDockerLab

Docker Engine on Windows inside a VMware Workstation VM that powers on by itself when you need it. No Docker Desktop, no WSL2, no Hyper-V.

[Español](README.es.md)

![The VirtualDockerLab panel](docs/img/panel-menu.png)

## Why

Docker Desktop needs the Windows hypervisor (WSL2 or Hyper-V). Once the hypervisor is loaded, all of Windows runs virtualized whether you are using Docker or not: it costs performance in games and gets in the way of other virtualization software. This project puts the Docker engine in a VMware VM that only runs while you use it.

- **The usual commands.** `docker`, `docker compose` and `docker buildx` from any Windows terminal.
- **On demand.** The VM powers on with the first `docker` command (about 15 s on the machine it was tested on) and never starts with Windows. Powered off, it uses no CPU or memory; only its disk remains.
- **You always know when it is running.** A panel appears minimized in the taskbar when the VM starts. Closing it shuts the VM down.
- **It does not interrupt you.** The panel opens minimized without taking focus. Measured with a game in the foreground: no focus change.
- **`host.docker.internal`** works inside containers and, optionally, from Windows.
- **Scripted.** One script builds the VM from the official Ubuntu LTS image (the latest supported one) and lets it configure itself on first boot (cloud-init).
- **It maintains itself.** The VM updates its system and Docker once a week, the panel tells you when there is a new version of this project, and a script moves the VM to the next Ubuntu LTS with a way back.

> Inside Windows the pieces are called `docker-vm` (the VM, the SSH alias, the Docker context, the panel).

## Requirements

- 64-bit Windows 11. Windows 10 should work but is untested.
- [VMware Workstation Pro](https://www.vmware.com/products/desktop-hypervisor/workstation-and-fusion). It is free, including for commercial use; the download asks for a Broadcom account. Tested with version 26.
- VMware's NAT network (VMnet8) with its Windows adapter, which is how VMware installs. If you removed it, the installer tells you how to bring it back.
- .NET 10 SDK, to build the panel: `winget install Microsoft.DotNet.SDK.10`
- Git, to clone the repository: `winget install Git.Git`
- OpenSSH client and `curl`, both included in Windows 10 and 11.
- The Docker client (`docker.exe`). If you do not have it, the installer sets it up for you with `-InstallClient`.

Administrator rights are not needed to install. Only two optional steps ask for them: using `host.docker.internal` from Windows, and re-creating the VMnet8 adapter if you had removed it.

By default the VM uses 4 processors, 8 GB of memory while it runs and up to 60 GB of disk. The machine needs virtualization enabled in the BIOS, and internet access during installation.

For this to be worth it, the Windows hypervisor must not be loaded. Check with `(Get-CimInstance Win32_ComputerSystem).HypervisorPresent`, which should print `False`. If it prints `True` (Hyper-V, WSL2, core isolation), VMware still works, but the advantage of this project is lost.

## Install

```powershell
git clone https://github.com/Giaanc/VirtualDockerLab.git
cd VirtualDockerLab
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

If you do not have the Docker client, add `-InstallClient`: it installs `docker`, `buildx` and `compose` with winget for your user only, without Docker Desktop.

The installer builds the panel on your machine (the repository ships no executables), downloads the Ubuntu image (550 to 800 MB), creates the VM, waits for Docker to be installed inside it and wires Windows to it. With the image already downloaded it took about 5 minutes on the test machine. It ends by running `docker version` as a test: if it answers with the engine version and the "docker-vm" panel shows up in the taskbar, it is installed.

What it changes on your machine: it creates the VM, a dedicated SSH key (`~\.ssh\docker-vm_ed25519`), a marked block at the top of `~\.ssh\config` (a copy is kept as `config.docker-vm.bak`), the Docker context `docker-vm`, which becomes the active one, a scheduled task for your user and the folder `%LOCALAPPDATA%\docker-vm`. `uninstall.ps1` removes all of it.

| Parameter | Default | Meaning |
|---|---|---|
| `-VmFolder` | `Virtual Machines`, in your user folder | Folder the VM is created in (it ends up in `<folder>\docker-vm\`). Do not use a folder synced by OneDrive |
| `-Cpus` | `4` | VM processors |
| `-MemoryMb` | `8192` | VM memory |
| `-DiskGb` | `60` | Maximum disk size (it grows as needed) |
| `-Ip` | `.10` of the NAT network | Fixed IP of the VM |
| `-Ubuntu` | the latest LTS | Ubuntu LTS version for the VM, for example `24.04` |
| `-ExistingVmx` | | Wire Windows to a VM this installer created earlier, without creating another one |
| `-InstallClient` | | Install the Docker client (CLI, buildx, compose) with winget, without Docker Desktop |
| `-Shortcuts` | | Create "Docker VM - Start / Stop / Status" desktop shortcuts |
| `-NoActivateContext` | | Create the `docker-vm` context but do not make it the active one. Also skips the final test. Remembered across reinstalls and updates; `-ActivateContext` undoes it |
| `-NoUpdateCheck` | | The panel does not check online for a new version of this project |
| `-Language` | English | Language of the panel and the scripts, for example `es`. Remembered across reinstalls and updates; it can also be changed from the panel with `F2` (see [Languages](#languages)) |
| `-SkipTest` | | Skip the final test, which powers the VM on and leaves the panel open |

It is safe to run again, for example after a `git pull` or after moving the repository folder (which is the installation): with the panel closed, a plain `install.ps1` reuses the VM that is already installed and only redoes the Windows side. If an earlier attempt failed halfway and left the VM folder behind, delete that folder before trying again. Changes to what `cloud-init\user-data.yaml` sets up inside the VM (files, packages and commands) reach a VM that already exists too, through the panel (see [Keeping an existing VM up to date](#keeping-an-existing-vm-up-to-date)); Docker is not restarted and two files are never overwritten.

## Use

```powershell
docker run --rm hello-world
docker compose up -d
```

If you have another Docker engine, switch with `docker context use default` and `docker context use docker-vm`.

### Ports

Ports published by containers are on the VM's IP, not on `localhost`. To use the name `host.docker.internal` from Windows, run this script once as administrator; it adds `host.docker.internal` and `gateway.docker.internal` to the Windows `hosts` file:

```powershell
# in PowerShell as administrator, from the repository folder
powershell -ExecutionPolicy Bypass -File .\scripts\hosts-docker.ps1
```

After that, `docker run -p 8080:80 nginx` is at `http://host.docker.internal:8080`. Without that step, use the VM's IP, which `scripts\docker-vm.ps1 status` prints.

### The panel

It opens minimized when the VM starts. Its icon carries a status dot: green running, amber shutting down, grey off.

| Key | Action |
|---|---|
| `↑` `↓` (`PgUp` `PgDn`, `Home`, `End`) | Select a container |
| `Enter` (or `L`, `→`) | Log of the container: it opens with the last 500 lines and follows live. `↑` `↓` `PgUp` `PgDn` scroll; scrolling up to the first loaded line, or `Home`, loads everything the container wrote before that, up to 200,000 lines (for a longer log it says so, and `docker logs` gives the rest). `End` returns to the live tail |
| `P` | Processes (running containers only) |
| `R` | CPU, memory, network and disk usage (running containers only) |
| `D` | Details (environment variables are not shown) |
| `A` | Refresh the list. Inside processes, usage and details, `Enter` or `A` refreshes |
| `F1` | About: the project, who makes it and links. There, `1` to `4` open the author's web site, GitHub profile, Ko-fi page and the project page in the browser, and `Esc` goes back |
| `F2` | Language: the list of available languages, each by its own name. `↑` `↓` select, `Enter` applies, `Esc` goes back (see [Languages](#languages)) |
| `Esc` (or `Q`, `Backspace`, `←`) | Back to the menu |
| `Ctrl+C` | In the menu: shut the VM down; if containers are running it asks first (`Y` yes, `N` no). In the other views: back |
| Close the window | Shut the VM down without asking |

`F1` and `F2` are shown on a second line at the bottom of the main menu.

If the container is removed while you are looking at its log, the lines already loaded stay on screen.

The window remembers its position, size and monitor. To use your own icons, put three files named `docker-vm-running.ico`, `docker-vm-stopping.ico` and `docker-vm-stopped.ico` (running, shutting down, off) in `%LOCALAPPDATA%\docker-vm\icons\`.

![Live log of a container](docs/img/panel-log.png)

### By hand

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\docker-vm.ps1 status    # or start / stop
```

## Languages

The panel and the scripts are available in English, Spanish, Portuguese, French and German. English is the default, whatever the Windows display language is.

To change it, press `F2` in the panel's main menu: it opens the list of available languages, each shown by its own name. `↑` `↓` select, `Enter` applies and `Esc` goes back. The change takes effect at once and is remembered (it is saved as `"language"` in `%LOCALAPPDATA%\docker-vm\config.json`); the scripts use that language too. At install time, `install.ps1 -Language es` does the same, and it is remembered across reinstalls and updates like the other choices. The environment variable `VDL_LANG` (for example `es`) forces a language for one console session or one command, and takes precedence over the saved choice.

To add a language, copy `lang\es.json` to `lang\<code>.json` and translate the values; the keys are the English texts and must not be changed. An entry that is missing simply shows the English text. The new language then appears in the panel's list by itself. Chinese, Japanese and Korean are not offered yet because the panel's console font has no glyphs for them.

## Maintenance

### Updates to this project

At most once a day, the panel reads the `VERSION` file published on GitHub (one request to `raw.githubusercontent.com`, sending no data) and compares it with the installed one. If there is a new version it says so at the top and the `U` key appears, which opens the update. You can also run it by hand:

```powershell
powershell -ExecutionPolicy Bypass -File .\update.ps1             # shows the changes and asks
powershell -ExecutionPolicy Bypass -File .\update.ps1 -CheckOnly  # only says whether there is a new version
```

It never updates without your consent. When you accept, it runs `git pull` (only if you have not modified files in the repository), rebuilds, reinstalls and reopens the panel, without shutting the VM down. The reopened panel then brings the VM up to date if the new version changed what is inside it: files, packages or commands (see [Keeping an existing VM up to date](#keeping-an-existing-vm-up-to-date)). If the installation fails halfway, running `update.ps1` again finishes it. To stop the panel from checking: `install.ps1 -NoUpdateCheck`, or `"checkForUpdates": false` in `%LOCALAPPDATA%\docker-vm\config.json`.

### System updates inside the VM

Three minutes after powering on, and at most once every 7 days, the VM runs `apt-get update` and `upgrade`. Docker is updated automatically too, but never while the VM is in use, because updating it restarts the engine and would cut short whatever you are doing: that run only downloads the new version, which is installed the next time the VM powers on, before Docker starts (that power-on takes a few seconds longer). If you shut the VM down in the middle of a run, the shutdown waits up to 2 minutes for it to finish. The interval is in `/etc/docker-vm-update.conf` inside the VM (`DAYS=0` turns it off) and the log is `/var/log/docker-vm-update.log`. To update everything right away, without waiting for the next power-on (it restarts the engine and its containers): `ssh docker-vm sudo /usr/local/sbin/docker-vm-update now`.

### Keeping an existing VM up to date

cloud-init configures the VM only once, on its first boot, so what this project keeps inside it would stay as it was when the VM was created: its files (the systemd units, the updater `/usr/local/sbin/docker-vm-update` and the `dnsmasq` configuration), the packages and the commands that install them. To avoid that, the panel runs `scripts\sync-vm.ps1 -IfNeeded -Quiet` by itself about 8 seconds after it opens: every time the VM powers on, and also after `update.ps1` reopens the panel. It compares a signature kept inside the VM (`/var/lib/docker-vm/files-signature`) with the one of the installed version; if they match, that is all (one short SSH connection in the background). If not, it does two things, both from the same template a new VM uses (`cloud-init\user-data.yaml`): it writes again every file whose content or permissions differ, and it runs the setup script `/usr/local/sbin/docker-vm-setup`, which is one of those files. The panel then shows a short notice and writes a line to `panel.log`.

The setup script installs the base packages (`ca-certificates`, `curl`, `dnsmasq`, `netcat-openbsd`), sets up Docker's apt repository, installs Docker's packages (`docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`, `docker-compose-plugin`) and enables the services. A new VM runs it on its first boot and an existing one runs it from here, so there is a single source: a package or a command that a later version adds to the script reaches every VM. Every step checks before it acts (it installs only what is missing, and it writes the repository only if no file already points to it), so it can be run any number of times. To add a package or a command, edit the script inside `cloud-init\user-data.yaml`: the `BASE` or `DOCKER` list, or a new step that checks before acting. It only adds: a package that a later version stops listing is not removed from existing VMs.

What it does not touch: Docker is not restarted, so running containers keep running, even if one of Docker's own packages has to be installed (no service is started or restarted during that installation); and `/etc/docker/daemon.json` and `/etc/docker-vm-update.conf`, which you may have edited, are never overwritten (they are written only if missing). `dnsmasq` is restarted only if its configuration changed, or if Docker was not running (the setup script then starts Docker and restarts `dnsmasq`, as on a first boot).

If the setup fails (a package that cannot be downloaded, for example), `sync-vm.ps1` reports the error and exits with code 1, the VM is not marked as up to date, and the panel tries again: a few times, two minutes apart, and then every time it opens. A VM that is still starting is retried the same way. The panel waits up to 10 minutes for the whole synchronization, because downloading a package can take a while; if that is not enough, the installation goes on inside the VM and the next attempt finds it done. The setup log is `/var/log/docker-vm-setup.log`, inside the VM.

A VM created by version 1.0.0 is also moved to the English names the first time: its old units and files (`docker-vm-actualizar*`, `docker-vm-anunciar.service`) are removed, and what they held (the update interval, the date of the last system update, a Docker update that was already downloaded and the update log) is carried over.

By hand, which is rarely needed, with the VM running (it says what it wrote and removed; if packages have to be installed it takes as long as they do):

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\sync-vm.ps1
```

`-IfNeeded` does nothing if the VM is already up to date, `-Quiet` prints one line for programs, and `-Vmx` and `-Ip` point it at a VM other than the installed one. Exit codes: 0 already up to date, 3 just brought up to date, 2 the VM is not running, 1 error (a setup that failed included). Inside the VM it needs Python 3 with PyYAML, which Ubuntu's cloud images already have because cloud-init needs it.

### Moving to a newer Ubuntu LTS

The installer picks the latest LTS when it creates the VM. An existing VM stays on its own release, which has years of support, until you decide to move it:

```powershell
powershell -ExecutionPolicy Bypass -File .\upgrade-ubuntu.ps1 -CheckOnly   # says whether a newer LTS exists
powershell -ExecutionPolicy Bypass -File .\upgrade-ubuntu.ps1              # migrates, with a way back
```

Before touching anything it takes a VMware snapshot. Then it upgrades Ubuntu, reboots and checks that Docker works and that every image, container and volume is still there. If anything fails, or if you interrupt the script with `Ctrl+C`, it reverts to the snapshot and the VM is left as it was. While it runs, `docker` commands do not power the VM on. If it succeeds, the snapshot is kept until you delete it with `upgrade-ubuntu.ps1 -DeleteSnapshot`; deleting it needs the VM shut down, so if it is running the script asks before shutting it down (`-Yes` skips the question). It takes 15 to 45 minutes.

## Limits

- **Windows folders cannot be bind-mounted** (`-v C:\project:/app`). `docker build` works, because it sends the context to the engine. For everything else: `docker cp` or named volumes.
- Ports are not on `localhost`, and they can only be reached from this machine, not from the local network.
- Linux 64-bit (amd64) containers only, with no access to the graphics card.
- One VM per user.
- It does not shut down by itself: it stays on until you close the panel. Any program that runs `docker` (editor extensions included) powers it on.
- It assumes VMware's NAT network is a /24 with Windows on `.1`, which is the default. No proxy support.
- Tested on a single machine: Windows 11 and VMware Workstation 26, with Ubuntu 24.04 and 26.04.
- When Windows shuts down or restarts with the VM on, the panel requests an orderly VM shutdown and makes Windows wait until it is off (normally a second or two). If you cancel the Windows shutdown, the VM stays on. Tested by sending it the end-of-session notices, not with a real Windows shutdown.
- If the VM's network link drops while it is running (for example when a VPN connects), Windows can take about a minute to reach it again.

## How it works

`docker` talks to the VM over SSH (context `docker-vm` → `ssh://docker-vm`). Before each connection, SSH runs a script that powers the VM on if it is off. The panel is started by a scheduled task so that it does not depend on the process that powered the VM on, and it is the panel that brings what is inside the VM up to date after each power-on (see [Keeping an existing VM up to date](#keeping-an-existing-vm-up-to-date)).

The details, and what had to be measured so the panel does not steal focus and startup does not take a minute, are in the [technical notes](docs/technical-notes.md).

## Security notes

- **Exposure.** The VM is on VMware's NAT network (VMnet8). The Docker engine is reachable only through SSH, and SSH accepts only the key the installer creates (no passwords). Ports published by containers can be reached from Windows and from other VMs on VMnet8, not from your LAN, unless you add port forwarding in VMware's Virtual Network Editor.
- **The SSH key has no passphrase** (`~\.ssh\docker-vm_ed25519`) so that `docker` works unattended. Any program running as you can use it to get root in the VM (user `dvm` is in the `docker` group and has passwordless `sudo`), which is what access to `docker` already means. It gives no access to Windows files.
- **What runs on Windows.** The installer adds a marked block at the top of `~\.ssh\config` (the previous version is kept as `config.docker-vm.bak`); its `Match … exec` line runs `bin\check-running.exe` before each connection (built on your machine; it calls `scripts\docker-vm.ps1` unless the VM is already running), and a scheduled task starts the panel from this folder; the panel, in turn, sends `cloud-init\guest-sync.py` to the VM over SSH and runs it there as root: it writes the template's files and starts the setup script, which installs packages (see [Keeping an existing VM up to date](#keeping-an-existing-vm-up-to-date)). Keep the folder where only your user can write (under your profile, not `C:\docker-vm`).
- **Downloads.** The Ubuntu image is checked against `SHA256SUMS` fetched over HTTPS from the same server, without verifying its GPG signature; `-Ova` skips the check. Docker comes from Docker's apt repository, and `-InstallClient` installs Docker's packages from winget. The VM updates its own system and Docker by itself (see [Maintenance](#system-updates-inside-the-vm)).
- `hosts-docker.ps1` is optional and needs administrator rights; it only changes the `host.docker.internal` and `gateway.docker.internal` lines. `uninstall.ps1 -DeleteVm` permanently deletes the VM with all its images, containers and volumes; it does so without asking only for a VM created by the installer (see [Uninstall](#uninstall)).

## Troubleshooting

- **`docker` answers `unknown command` for `compose` or `buildx`.** The client does not know where those plugins are: run `scripts\install-docker-client.ps1`.
- **`docker` fails right away with a line that starts with `docker-vm:`.** The script that powers the VM on could not do it or decided not to (VMware or the `.vmx` is missing, Windows is ending the session, an Ubuntu migration is running). The line says which.
- **`docker` cannot connect.** Try `ssh docker-vm true`. If it fails, check `scripts\docker-vm.ps1 status` and that `%LOCALAPPDATA%\docker-vm\config.json` exists; running `install.ps1 -ExistingVmx <path to the .vmx>` again rebuilds it.
- **The first `docker` takes more than a minute.** It happens with VMs created before the announce service existed; see the [technical notes](docs/technical-notes.md#the-one-minute-wait-at-startup-arp).
- **The panel does not appear.** Check that the scheduled task "docker-vm - panel" exists and look at `%LOCALAPPDATA%\docker-vm\panel.log`.
- **The "VMware Network Adapter VMnet8" adapter, which Windows uses to talk to the VM, does not exist.** In PowerShell as administrator: `& 'C:\Program Files\VMware\VMware Workstation\vnetlib.exe' -- add adapter vmnet8`.
- **The install stopped while waiting for the VM.** The VM is left running so you can inspect it; the error message includes the command to read the cloud-init log. To start over, shut it down, delete its folder and run again.

## Tests

```powershell
powershell -ExecutionPolicy Bypass -File .\tests\all.ps1
```

They cover the code that modifies your own files (`~\.ssh\config`, `~\.docker\config.json` and the `hosts` file) and the check that runs before every `docker` command, and only work on temporary files. They pass on Windows PowerShell 5.1 and PowerShell 7.

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
```

It asks whether you also want to delete the VM; by default it keeps it, and to delete it you have to type `DELETE`. To skip the question: `-KeepVm` (keep) or `-DeleteVm` (delete). `-DeleteVm` deletes without asking only a VM the installer created, which it recognizes by the file `created-by-docker-vm.txt` it leaves in the VM's folder: a VM without that file (one made some other way and connected with `-ExistingVmx`, for example) still has to be confirmed by typing `DELETE`, and in a session that cannot ask (`-NonInteractive`) it is kept. A VM whose `.vmx` cannot be found is never deleted. `-DeleteKey` deletes the SSH key even if the VM is kept (which then becomes unreachable; it asks for confirmation).

It shuts the VM down if it is running and removes the scheduled task, the console appearance, the block in `~\.ssh\config`, the Docker context (`default` becomes active), the shortcuts and its own files in `%LOCALAPPDATA%\docker-vm`. If the VM is deleted, its SSH key is deleted too. It does not touch the repository folder (including `downloads\`, which holds the Ubuntu image) or the lines in the `hosts` file, which you have to remove by hand as administrator if you used `hosts-docker.ps1`.

## Alternatives

I did not find another maintained project that combines VMware Workstation on Windows, a Docker SSH context, on-demand power-on and a status panel. The closest options, as of December 2026:

- **[Docker Desktop](https://www.docker.com/products/docker-desktop/), [Rancher Desktop](https://github.com/rancher-sandbox/rancher-desktop) and [Podman Desktop](https://github.com/podman-desktop/podman-desktop).** Maintained and far more complete, but on Windows they need WSL2 or Hyper-V.
- **[docker-machine-vmwareworkstation](https://github.com/pecigonzalo/docker-machine-vmwareworkstation).** A docker-machine driver for VMware Workstation on Windows, with recent changes. It follows the docker-machine workflow (`docker-machine env`) and defaults to the boot2docker image, which is archived.
- **[Vagrant](https://github.com/hashicorp/vagrant) with [vagrant-vmware-desktop](https://github.com/hashicorp/vagrant-vmware-desktop).** Maintained. Good for building an equivalent VM by hand, without on-demand power-on or a panel.
- **[minikube](https://minikube.sigs.k8s.io/docs/drivers/)** lists a VMware Workstation driver on Windows, aimed at Kubernetes.
- **[Lima](https://github.com/lima-vm/lima), [Colima](https://github.com/abiosoft/colima) and [Multipass](https://github.com/canonical/multipass)** do not use VMware Workstation on Windows.

## About

VirtualDockerLab is made by Giaanc.

> I've been a software engineer for over 9 years and I'm passionate about programming and drinking coffee/tea while solving the world's problems!

- Web: https://giaanc.cl/
- GitHub: https://github.com/Giaanc
- Ko-fi, for whoever wants to support the project: https://ko-fi.com/giaanc
- Contact: contacto@giaanc.cl

## License

[MIT](LICENSE).

Docker and the Docker logo are trademarks or registered trademarks of Docker, Inc. in the United States and/or other countries. VMware is a trademark of Broadcom. This project is independent: it is not affiliated with, sponsored by or endorsed by Docker, Inc. or Broadcom, and the names are used only to say what it works with.
