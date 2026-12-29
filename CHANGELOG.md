# VirtualDockerLab changelog

## 2.3.4

- Every `docker` command uses much less CPU and answers sooner while the VM is running. Before each connection SSH started PowerShell only to check that the VM was on; now a small program does it (`bin\check-running.exe`, built on your machine like the rest) and PowerShell only runs when there is something to do: start the VM, open the panel or wait for a shutdown. Measured on one connection: from 364 to 70 ms of CPU, and from 0.41 to 0.21 s. It shows most with tools that call `docker` many times in a row, such as test suites.
- If the path of the project's folder has spaces, accented letters or symbols, the check still goes through PowerShell, as before.

## 2.3.3

- `upgrade-ubuntu.ps1 -DeleteSnapshot` no longer shuts a running VM down without asking: it asks first, because that stops its containers (`-Yes` skips the question). In a session that cannot ask it stops with an error instead of shutting the VM down. It also ends with exit code 1 if a snapshot could not be deleted.
- Fixed: an Ubuntu upgrade interrupted with `Ctrl+C` went back to the snapshot, as it should, but ended with exit code 0, as if it had worked. It now ends with exit code 1.
- Fixed: with the input redirected and already used up (a scheduled task, `< NUL`), `upgrade-ubuntu.ps1` and `update.ps1` took the missing answer to their "(y/N)" question as a yes and went ahead. Now nothing happens without an answer.
- Fixed: `uninstall.ps1` stopped halfway with an error when the user's profile has no Desktop folder.
- New screenshots in the README, taken from the current panel: in English in `README.md` and in Spanish in `README.es.md`.

## 2.3.2

- Fixed: `uninstall.ps1 -DeleteVm` deleted whatever VM `config.json` pointed at without asking, including one the installer had not created (a VM made some other way and connected with `install.ps1 -ExistingVmx`, for example). It now deletes without asking only a VM that has the file the installer leaves in the ones it creates (`created-by-docker-vm.txt`); for any other it asks for the typed confirmation, and keeps the VM in a session that cannot ask. A VM whose `.vmx` cannot be found is never deleted, and with `-DeleteVm -DeleteKey` the SSH key is kept if VMware could not delete the VM.
- Every version published from now on gets its GitHub release by itself: a workflow creates it when `VERSION` changes on `main`, with that version's section of this file as its notes. Installations are not affected: they compare `VERSION`, not the releases.

## 2.3.1

- The Activity list of the panel reads like a log: what happened first is on top and the newest line is at the bottom (it was the other way round). When the lines do not all fit, the oldest ones go out of sight.

## 2.3.0

- English is now the default language, whatever the Windows display language is (until 2.2.0 the panel and the scripts followed it). The panel has a language selector (`F2` in the main menu): the change takes effect at once, is remembered in `config.json` and is the language the scripts use too. The installer accepts `-Language`, and the environment variable `VDL_LANG` still forces a language for one session and takes precedence over the saved choice. Note for people updating: an installation that showed another language because of Windows now shows English until a language is chosen.
- An "About" view in the panel (`F1`) and an "About" section in the README, with the author's links.

## 2.2.0

- Packages and commands now reach an existing VM too, not only files. What the template ran once on the first boot (install the base packages, set up Docker's repository, install Docker, enable the services) is now a script inside the VM, `/usr/local/sbin/docker-vm-setup`, run by `docker-vm-setup.service`. A new VM runs it on its first boot and an existing one runs it when the panel brings it up to date, so there is a single source for both: a package or a command that a later version adds to the script reaches every VM. Every step checks before it acts, so it can run any number of times. It never restarts Docker, not even when one of Docker's packages has to be installed.
- A setup that fails (a package that cannot be downloaded, for example) is retried instead of leaving the VM marked as up to date: `sync-vm.ps1` reports the error and exits with code 1, and the panel tries again, a few times two minutes apart and then every time it opens. The log is `/var/log/docker-vm-setup.log` inside the VM. The panel now waits up to 10 minutes for the synchronization (it was 2).

## 2.1.1

- Fixed: an update or reinstall started within a few seconds of the panel opening failed with "Could not compile the launcher", because the launcher that had just opened the panel was still running and its file could not be overwritten. The installer now waits for it.

## 2.1.0

- Files inside an existing VM are now brought up to date: when a new version of the project is installed, the panel runs `scripts\sync-vm.ps1` by itself and writes again the services, the updater and the `dnsmasq` configuration that differ. Docker is not restarted, and `/etc/docker/daemon.json` and `/etc/docker-vm-update.conf` are never overwritten. It can also be run by hand.
- A VM created by 1.0.0 is moved to the English names inside it (`docker-vm-update` instead of `docker-vm-actualizar`), keeping its update interval, the date of the last update, a Docker update already downloaded and its log.

## 2.0.0

- The project is now called VirtualDockerLab (it was vmdock); the repository moved to `Giaanc/VirtualDockerLab`, and the old address redirects.
- Everything is in English now: script names, parameters, sub-commands, config keys, the names used inside the VM, and the code itself. This is a breaking change for anyone who scripted the 1.0.0 names.
- Translations: English (default), Spanish, Portuguese, French and German.
- Panel: the whole log of a container can be reviewed (earlier lines are loaded on demand).
- Upgrading from 1.0.0: `git pull`, then run `install.ps1` once with the panel closed (the old `instalar.ps1` is kept for one version as a forwarder, so the panel's `U` key in 1.0.0 still works). A VM created by 1.0.0 keeps working; in 2.0.0 the old names remain inside it (for example `docker-vm-actualizar ahora` instead of `docker-vm-update now`), because the in-VM files were only written when a VM was created. 2.1.0 moves them to the new names.

## 1.0.0

First published version.

- Installer (`install.ps1`): creates the VM from the cloud image of the latest Ubuntu LTS, installs Docker Engine with cloud-init and wires Windows to it (SSH alias, Docker context, panel).
- On-demand power-on with the first `docker` command; the panel opens minimized without taking focus, and closing it shuts the VM down.
- Panel: containers, activity, live log, processes, usage and details; it remembers position and monitor; orderly shutdown also when logging off or shutting Windows down.
- Maintenance: weekly update of the VM's system and of Docker (the latter is installed the next time the VM powers on, before Docker starts), notice of a new version of the project (`update.ps1`) and migration to the next Ubuntu LTS with a snapshot (`upgrade-ubuntu.ps1`).
- Uninstaller that asks whether to delete the VM.
