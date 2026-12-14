# vmdock

Docker Engine on Windows inside a VMware Workstation VM that powers on by itself when you need it. No Docker Desktop, no WSL2, no Hyper-V.

[Español](README.es.md)

![The vmdock panel](docs/img/panel-menu.png)

*The panel is in Spanish: elegir = select, procesos = processes, consumo = usage, detalles = details, actualizar = refresh, apagar = shut down, volver = back, en marcha = running.*

## Why

Docker Desktop needs the Windows hypervisor (WSL2 or Hyper-V). Once the hypervisor is loaded, all of Windows runs virtualized whether you are using Docker or not: it costs performance in games and gets in the way of other virtualization software. This project puts the Docker engine in a VMware VM that only runs while you use it.

- **The usual commands.** `docker`, `docker compose` and `docker buildx` from any Windows terminal.
- **On demand.** The VM powers on with the first `docker` command (about 15 s on the machine it was tested on) and never starts with Windows. Powered off, it uses no CPU or memory; only its disk remains.
- **You always know when it is running.** A panel appears minimized in the taskbar when the VM starts. Closing it shuts the VM down.
- **It does not interrupt you.** The panel opens minimized without taking focus. Measured with a game in the foreground: no focus change.
- **`host.docker.internal`** works inside containers and, optionally, from Windows.
- **Scripted.** One script builds the VM from the official Ubuntu LTS image (the latest supported one) and lets it configure itself on first boot (cloud-init).
- **It maintains itself.** The VM updates its system and Docker once a week, the panel tells you when there is a new version of this project, and a script moves the VM to the next Ubuntu LTS with a way back.

> Inside Windows the pieces are called `docker-vm` (the VM, the SSH alias, the Docker context, the panel). The panel and the script messages are in Spanish for now. Script and parameter names are Spanish too (`instalar.ps1`, `-CarpetaVm`). This README lists the commands you need. A few prompts are in Spanish: the uninstaller asks you to type `BORRAR` (delete) to remove the VM, the scripts ask `(s/N)` where `s` means yes, and in the panel `S` means yes and `N` means no.

## Requirements

- 64-bit Windows 11. Windows 10 should work but is untested.
- [VMware Workstation Pro](https://www.vmware.com/products/desktop-hypervisor/workstation-and-fusion). It is free, including for commercial use; the download asks for a Broadcom account. Tested with version 26.
- VMware's NAT network (VMnet8) with its Windows adapter, which is how VMware installs. If you removed it, the installer tells you how to bring it back.
- .NET 10 SDK, to build the panel: `winget install Microsoft.DotNet.SDK.10`
- Git, to clone the repository: `winget install Git.Git`
- OpenSSH client and `curl`, both included in Windows 10 and 11.
- The Docker client (`docker.exe`). If you do not have it, the installer sets it up for you with `-InstalarCliente`.

Administrator rights are not needed to install. Only two optional steps ask for them: using `host.docker.internal` from Windows, and re-creating the VMnet8 adapter if you had removed it.

By default the VM uses 4 processors, 8 GB of memory while it runs and up to 60 GB of disk. The machine needs virtualization enabled in the BIOS, and internet access during installation.

For this to be worth it, the Windows hypervisor must not be loaded. Check with `(Get-CimInstance Win32_ComputerSystem).HypervisorPresent`, which should print `False`. If it prints `True` (Hyper-V, WSL2, core isolation), VMware still works, but the advantage of this project is lost.

## Install

```powershell
git clone https://github.com/Giaanc/vmdock.git
cd vmdock
powershell -ExecutionPolicy Bypass -File .\instalar.ps1
```

If you do not have the Docker client, add `-InstalarCliente`: it installs `docker`, `buildx` and `compose` with winget for your user only, without Docker Desktop.

The installer builds the panel on your machine (the repository ships no executables), downloads the Ubuntu image (550 to 800 MB), creates the VM, waits for Docker to be installed inside it and wires Windows to it. With the image already downloaded it took about 5 minutes on the test machine. It ends by running `docker version` as a test: if it answers with the engine version and the "docker-vm" panel shows up in the taskbar, it is installed.

What it changes on your machine: it creates the VM, a dedicated SSH key (`~\.ssh\docker-vm_ed25519`), a marked block at the top of `~\.ssh\config` (a copy is kept as `config.docker-vm.bak`), the Docker context `docker-vm`, which becomes the active one, a scheduled task for your user and the folder `%LOCALAPPDATA%\docker-vm`. `desinstalar.ps1` removes all of it.

| Parameter | Default | Meaning |
|---|---|---|
| `-CarpetaVm` | `Virtual Machines`, in your user folder | Folder the VM is created in (it ends up in `<folder>\docker-vm\`). Do not use a folder synced by OneDrive |
| `-Cpus` | `4` | VM processors |
| `-MemoriaMb` | `8192` | VM memory |
| `-DiscoGb` | `60` | Maximum disk size (it grows as needed) |
| `-Ip` | `.10` of the NAT network | Fixed IP of the VM |
| `-Ubuntu` | the latest LTS | Ubuntu LTS version for the VM, for example `24.04` |
| `-VmxExistente` | | Wire Windows to a VM this installer created earlier, without creating another one |
| `-InstalarCliente` | | Install the Docker client (CLI, buildx, compose) with winget, without Docker Desktop |
| `-AccesosDirectos` | | Create "Docker VM - Encender / Apagar / Estado" (start / stop / status) desktop shortcuts |
| `-NoActivarContexto` | | Create the `docker-vm` context but do not make it the active one. Also skips the final test. Remembered across reinstalls and updates; `-ActivarContexto` undoes it |
| `-SinAvisoDeVersiones` | | The panel does not check online for a new version of this project |
| `-SinPrueba` | | Skip the final test, which powers the VM on and leaves the panel open |

It is safe to run again, for example after a `git pull` or after moving the repository folder (which is the installation): with the panel closed, a plain `instalar.ps1` reuses the VM that is already installed and only redoes the Windows side. If an earlier attempt failed halfway and left the VM folder behind, delete that folder before trying again. Changes under `cloud-init\` only apply to VMs created afterwards.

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

After that, `docker run -p 8080:80 nginx` is at `http://host.docker.internal:8080`. Without that step, use the VM's IP, which `scripts\docker-vm.ps1 estado` prints.

### The panel

It opens minimized when the VM starts. Its icon carries a status dot: green running, amber shutting down, grey off.

| Key | Action |
|---|---|
| `↑` `↓` (`PgUp` `PgDn`, `Home`, `End`) | Select a container |
| `Enter` (or `L`, `→`) | Live log. `↑` `↓` `PgUp` `PgDn` scroll, `Home` jumps to the start and `End` returns to live |
| `P` | Processes (running containers only) |
| `R` | CPU, memory, network and disk usage (running containers only) |
| `D` | Details (environment variables are not shown) |
| `A` | Refresh the list. Inside processes, usage and details, `Enter` or `A` refreshes |
| `Esc` (or `Q`, `Backspace`, `←`) | Back to the menu |
| `Ctrl+C` | In the menu: shut the VM down; if containers are running it asks first (`S` yes, `N` no). In the other views: back |
| Close the window | Shut the VM down without asking |

The window remembers its position, size and monitor. To use your own icons, put three files named `docker-vm-encendida.ico`, `docker-vm-apagando.ico` and `docker-vm-apagada.ico` (running, shutting down, off) in `%LOCALAPPDATA%\docker-vm\iconos\`.

![Live log of a container](docs/img/panel-log.png)

### By hand

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\docker-vm.ps1 estado    # or encender / apagar (status / start / stop)
```

## Maintenance

### Updates to this project

At most once a day, the panel reads the `VERSION` file published on GitHub (one request to `raw.githubusercontent.com`, sending no data) and compares it with the installed one. If there is a new version it says so at the top and the `U` key appears, which opens the update. You can also run it by hand:

```powershell
powershell -ExecutionPolicy Bypass -File .\actualizar.ps1                 # shows the changes and asks
powershell -ExecutionPolicy Bypass -File .\actualizar.ps1 -SoloComprobar  # only says whether there is a new version
```

It never updates without your consent. When you accept, it runs `git pull` (only if you have not modified files in the repository), rebuilds, reinstalls and reopens the panel, without shutting the VM down. If the installation fails halfway, running `actualizar.ps1` again finishes it. To stop the panel from checking: `instalar.ps1 -SinAvisoDeVersiones`, or `"buscarActualizaciones": false` in `%LOCALAPPDATA%\docker-vm\config.json`.

### System updates inside the VM

Three minutes after powering on, and at most once every 7 days, the VM runs `apt-get update` and `upgrade`. Docker is updated automatically too, but never while the VM is in use, because updating it restarts the engine and would cut short whatever you are doing: that run only downloads the new version, which is installed the next time the VM powers on, before Docker starts (that power-on takes a few seconds longer). If you shut the VM down in the middle of a run, the shutdown waits up to 2 minutes for it to finish. The interval is in `/etc/docker-vm-actualizar.conf` inside the VM (`DIAS=0` turns it off) and the log is `/var/log/docker-vm-actualizar.log`. To update everything right away, without waiting for the next power-on (it restarts the engine and its containers): `ssh docker-vm sudo /usr/local/sbin/docker-vm-actualizar ahora`.

### Moving to a newer Ubuntu LTS

The installer picks the latest LTS when it creates the VM. An existing VM stays on its own release, which has years of support, until you decide to move it:

```powershell
powershell -ExecutionPolicy Bypass -File .\migrar-ubuntu.ps1 -SoloComprobar   # says whether a newer LTS exists
powershell -ExecutionPolicy Bypass -File .\migrar-ubuntu.ps1                  # migrates, with a way back
```

Before touching anything it takes a VMware snapshot. Then it upgrades Ubuntu, reboots and checks that Docker works and that every image, container and volume is still there. If anything fails, or if you interrupt the script with `Ctrl+C`, it reverts to the snapshot and the VM is left as it was. While it runs, `docker` commands do not power the VM on. If it succeeds, the snapshot is kept until you delete it with `migrar-ubuntu.ps1 -BorrarInstantanea`. It takes 15 to 45 minutes.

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

`docker` talks to the VM over SSH (context `docker-vm` → `ssh://docker-vm`). Before each connection, SSH runs a script that powers the VM on if it is off. The panel is started by a scheduled task so that it does not depend on the process that powered the VM on.

The details, and what had to be measured so the panel does not steal focus and startup does not take a minute, are in the [technical notes](docs/technical-notes.md).

## Security notes

- **Exposure.** The VM is on VMware's NAT network (VMnet8). The Docker engine is reachable only through SSH, and SSH accepts only the key the installer creates (no passwords). Ports published by containers can be reached from Windows and from other VMs on VMnet8, not from your LAN, unless you add port forwarding in VMware's Virtual Network Editor.
- **The SSH key has no passphrase** (`~\.ssh\docker-vm_ed25519`) so that `docker` works unattended. Any program running as you can use it to get root in the VM (user `dvm` is in the `docker` group and has passwordless `sudo`), which is what access to `docker` already means. It gives no access to Windows files.
- **What runs on Windows.** The installer adds a marked block at the top of `~\.ssh\config` (the previous version is kept as `config.docker-vm.bak`); its `Match … exec` line runs `scripts\docker-vm.ps1` before each connection, and a scheduled task starts the panel from this folder. Keep the folder where only your user can write (under your profile, not `C:\docker-vm`).
- **Downloads.** The Ubuntu image is checked against `SHA256SUMS` fetched over HTTPS from the same server, without verifying its GPG signature; `-Ova` skips the check. Docker comes from Docker's apt repository, and `-InstalarCliente` installs Docker's packages from winget. The VM updates its own system and Docker by itself (see [Maintenance](#system-updates-inside-the-vm)).
- `hosts-docker.ps1` is optional and needs administrator rights; it only changes the `host.docker.internal` and `gateway.docker.internal` lines. `desinstalar.ps1 -BorrarVm` permanently deletes the VM with all its images, containers and volumes.

## Troubleshooting

- **`docker` answers `unknown command` for `compose` or `buildx`.** The client does not know where those plugins are: run `scripts\instalar-cliente-docker.ps1`.
- **`docker` fails right away with a line that starts with `docker-vm:`.** The script that powers the VM on could not do it or decided not to (VMware or the `.vmx` is missing, Windows is ending the session, an Ubuntu migration is running). The line says which.
- **`docker` cannot connect.** Try `ssh docker-vm true`. If it fails, check `scripts\docker-vm.ps1 estado` and that `%LOCALAPPDATA%\docker-vm\config.json` exists; running `instalar.ps1 -VmxExistente <path to the .vmx>` again rebuilds it.
- **The first `docker` takes more than a minute.** It happens with VMs created before the announce service existed; see the [technical notes](docs/technical-notes.md#the-one-minute-wait-at-startup-arp).
- **The panel does not appear.** Check that the scheduled task "docker-vm - ventana indicadora" exists and look at `%LOCALAPPDATA%\docker-vm\panel.log`.
- **"No existe el adaptador VMware Network Adapter VMnet8"** (the adapter is missing). In PowerShell as administrator: `& 'C:\Program Files\VMware\VMware Workstation\vnetlib.exe' -- add adapter vmnet8`.
- **The install stopped while waiting for the VM.** The VM is left running so you can inspect it; the error message includes the command to read the cloud-init log. To start over, shut it down, delete its folder and run again.

## Tests

```powershell
powershell -ExecutionPolicy Bypass -File .\pruebas\todas.ps1
```

They cover the code that modifies your own files (`~\.ssh\config`, `~\.docker\config.json` and the `hosts` file) and only work on temporary files. They pass on Windows PowerShell 5.1 and PowerShell 7.

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\desinstalar.ps1
```

It asks whether you also want to delete the VM; by default it keeps it, and to delete it you have to type `BORRAR`. To skip the question: `-ConservarVm` (keep) or `-BorrarVm` (delete). `-BorrarClave` deletes the SSH key even if the VM is kept (which then becomes unreachable; it asks for confirmation).

It shuts the VM down if it is running and removes the scheduled task, the console appearance, the block in `~\.ssh\config`, the Docker context (`default` becomes active), the shortcuts and its own files in `%LOCALAPPDATA%\docker-vm`. If the VM is deleted, its SSH key is deleted too. It does not touch the repository folder (including `descargas\`, which holds the Ubuntu image) or the lines in the `hosts` file, which you have to remove by hand as administrator if you used `hosts-docker.ps1`.

## Alternatives

I did not find another maintained project that combines VMware Workstation on Windows, a Docker SSH context, on-demand power-on and a status panel. The closest options, as of December 2026:

- **[Docker Desktop](https://www.docker.com/products/docker-desktop/), [Rancher Desktop](https://github.com/rancher-sandbox/rancher-desktop) and [Podman Desktop](https://github.com/podman-desktop/podman-desktop).** Maintained and far more complete, but on Windows they need WSL2 or Hyper-V.
- **[docker-machine-vmwareworkstation](https://github.com/pecigonzalo/docker-machine-vmwareworkstation).** A docker-machine driver for VMware Workstation on Windows, with recent changes. It follows the docker-machine workflow (`docker-machine env`) and defaults to the boot2docker image, which is archived.
- **[Vagrant](https://github.com/hashicorp/vagrant) with [vagrant-vmware-desktop](https://github.com/hashicorp/vagrant-vmware-desktop).** Maintained. Good for building an equivalent VM by hand, without on-demand power-on or a panel.
- **[minikube](https://minikube.sigs.k8s.io/docs/drivers/)** lists a VMware Workstation driver on Windows, aimed at Kubernetes.
- **[Lima](https://github.com/lima-vm/lima), [Colima](https://github.com/abiosoft/colima) and [Multipass](https://github.com/canonical/multipass)** do not use VMware Workstation on Windows.

## License

[MIT](LICENSE).

Docker and the Docker logo are trademarks or registered trademarks of Docker, Inc. in the United States and/or other countries. VMware is a trademark of Broadcom. This project is independent: it is not affiliated with, sponsored by or endorsed by Docker, Inc. or Broadcom, and the names are used only to say what it works with.
