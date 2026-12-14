# VirtualDockerLab changelog

## 2.0.0

- The project is now called VirtualDockerLab (it was vmdock); the repository moved to `Giaanc/VirtualDockerLab`, and the old address redirects.
- Everything is in English now: script names, parameters, sub-commands, config keys, the names used inside the VM, and the code itself. This is a breaking change for anyone who scripted the 1.0.0 names.
- Translations: English (default), Spanish, Portuguese, French and German.
- Panel: the whole log of a container can be reviewed (earlier lines are loaded on demand).
- Upgrading from 1.0.0: `git pull`, then run `install.ps1` once with the panel closed (the old `instalar.ps1` is kept for one version as a forwarder, so the panel's `U` key in 1.0.0 still works). A VM created by 1.0.0 keeps working; inside it the old names remain (for example `docker-vm-actualizar ahora` instead of `docker-vm-update now`), because the in-VM files are only written when a VM is created.

## 1.0.0

First published version.

- Installer (`install.ps1`): creates the VM from the cloud image of the latest Ubuntu LTS, installs Docker Engine with cloud-init and wires Windows to it (SSH alias, Docker context, panel).
- On-demand power-on with the first `docker` command; the panel opens minimized without taking focus, and closing it shuts the VM down.
- Panel: containers, activity, live log, processes, usage and details; it remembers position and monitor; orderly shutdown also when logging off or shutting Windows down.
- Maintenance: weekly update of the VM's system and of Docker (the latter is installed the next time the VM powers on, before Docker starts), notice of a new version of the project (`update.ps1`) and migration to the next Ubuntu LTS with a snapshot (`upgrade-ubuntu.ps1`).
- Uninstaller that asks whether to delete the VM.
