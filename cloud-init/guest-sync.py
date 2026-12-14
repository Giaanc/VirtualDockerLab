#!/usr/bin/env python3
# guest-sync.py (VirtualDockerLab) - Brings the files this project keeps inside the VM up to date.
#
# cloud-init writes those files only once, when the VM is created. This script writes them again from the same
# template (the write_files section of user-data.yaml) whenever the installed version of the project changes, so a
# VM created by an older version ends up with the same files as a new one. scripts\sync-vm.ps1 fills in the two
# values below, sends the script to the VM through SSH and runs it there as root.
#
# What it does not do: it does not restart Docker, and it never overwrites the files the user may have edited
# (KEEP_IF_PRESENT).
#
# Packages and commands are covered too: one of those files is the setup script (docker-vm-setup), which this
# script runs after writing the files. A package or a command that a later version adds there reaches the VM.
#
# It can be run any number of times: a second run finds nothing to change.
import base64
import os
import re
import subprocess
import sys
import tempfile

USER_DATA = "@@USER_DATA@@"    # user-data.yaml with its placeholders replaced, in base64
SIGNATURE = "@@SIGNATURE@@"    # identifies this version of the files; kept in SIGNATURE_FILE

# Tests point this at an empty folder: every path is then taken inside it and systemd is left alone.
ROOT = os.environ.get("VDL_SYNC_ROOT", "/")

SIGNATURE_FILE = "/var/lib/docker-vm/files-signature"
SETUP_UNIT = "/etc/systemd/system/docker-vm-setup.service"

# Written only if missing: the user may have changed them (registry mirrors, the update interval).
KEEP_IF_PRESENT = ("/etc/docker/daemon.json", "/etc/docker-vm-update.conf")

# What a VM created by version 1.0.0 has under its Spanish names.
LEGACY_UNITS = ("docker-vm-actualizar.timer", "docker-vm-actualizar.service",
                "docker-vm-actualizar-docker.service", "docker-vm-anunciar.service")
LEGACY_FILES = tuple("/etc/systemd/system/" + unit for unit in LEGACY_UNITS) + (
    "/usr/local/sbin/docker-vm-actualizar", "/etc/docker-vm-actualizar.conf")
# State that is carried over under its new name: the date of the last update, a Docker update that was held or
# already downloaded, and the log.
LEGACY_MOVES = (("/var/lib/docker-vm/ultima-actualizacion", "/var/lib/docker-vm/last-update"),
                ("/var/lib/docker-vm/docker-retenido", "/var/lib/docker-vm/docker-held"),
                ("/var/lib/docker-vm/docker-pendiente", "/var/lib/docker-vm/docker-pending"),
                ("/var/log/docker-vm-actualizar.log", "/var/log/docker-vm-update.log"))
LEGACY_CONF = "/etc/docker-vm-actualizar.conf"
NEW_CONF = "/etc/docker-vm-update.conf"


def real(path):
    return path if ROOT == "/" else os.path.join(ROOT, path.lstrip("/"))


def systemctl(*args):
    if ROOT != "/":
        return 0
    return subprocess.run(("systemctl",) + args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode


def read(path):
    try:
        with open(real(path), encoding="utf-8", newline="") as handle:
            return handle.read()
    except (OSError, UnicodeDecodeError):
        return None


def write(path, content, mode):
    # Written next to the target and renamed over it: a program that is reading the old file (the updater may be
    # running) keeps the one it opened, and nobody ever sees half a file.
    target = real(path)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(dir=os.path.dirname(target))
    with os.fdopen(descriptor, "w", encoding="utf-8", newline="") as handle:
        handle.write(content)
    os.chmod(temporary, mode)
    os.replace(temporary, target)


def mode_of(path):
    try:
        return os.stat(real(path)).st_mode & 0o777
    except OSError:
        return None


def main():
    try:
        import yaml
    except ImportError:
        print("vdl-sync: error python3-yaml is missing in the VM")
        return 1
    data = yaml.safe_load(base64.b64decode(USER_DATA).decode("utf-8")) or {}

    # From here until the end the VM is in between two versions, so it stops counting as up to date: a run that
    # fails halfway would otherwise leave the new files under the old signature, and going back to the old version
    # of the project would then find the signature it expects and change nothing.
    try:
        os.remove(real(SIGNATURE_FILE))
    except OSError:
        pass

    # The interval the user had set in a 1.0.0 VM, read before its file is removed.
    legacy_days = None
    match = re.search(r"^DIAS=(\d+)\s*$", read(LEGACY_CONF) or "", re.M)
    if match:
        legacy_days = match.group(1)

    written = []
    for entry in data.get("write_files") or []:
        path = entry["path"]
        content = entry.get("content", "")
        mode = int(str(entry.get("permissions", "0644")), 8)
        if path in KEEP_IF_PRESENT and read(path) is not None:
            continue
        # On Windows (tests only) the permission bits are not kept, so only the content is compared there.
        same_mode = os.name == "nt" or mode_of(path) == mode
        if read(path) == content and same_mode:
            continue
        write(path, content, mode)
        written.append(path)
    if legacy_days is not None and NEW_CONF in written:
        write(NEW_CONF, re.sub(r"(?m)^DAYS=.*$", "DAYS=" + legacy_days, read(NEW_CONF)), 0o644)

    removed = []
    for unit in LEGACY_UNITS:
        if os.path.exists(real("/etc/systemd/system/" + unit)):
            systemctl("disable", "--now", unit)
    for old, new in LEGACY_MOVES:
        if os.path.exists(real(old)):
            if os.path.exists(real(new)):
                os.remove(real(old))
            else:
                os.replace(real(old), real(new))    # keeps the date of the file, which is what the updater looks at
            removed.append(old)
    for path in LEGACY_FILES:
        if os.path.exists(real(path)):
            os.remove(real(path))
            removed.append(path)

    if ROOT == "/":
        systemctl("daemon-reload")
        for unit in LEGACY_UNITS:
            systemctl("reset-failed", unit)

    # Packages and commands. One of the files above is the setup script, which installs and enables whatever is
    # missing; it is run through its service, so it finishes even if this SSH session ends and a run already in
    # progress is waited for. If it fails the signature is not written, and the whole thing is tried again later.
    if ROOT == "/" and os.path.exists(SETUP_UNIT):
        if systemctl("start", "docker-vm-setup.service") != 0:
            print("vdl-sync: error docker-vm-setup failed, see /var/log/docker-vm-setup.log in the VM")
            return 1

    # The setup script enables the timers but does not start them (on a first boot that would be too early).
    for entry in data.get("write_files") or []:
        unit = os.path.basename(entry["path"])
        if entry["path"].startswith("/etc/systemd/system/") and unit.endswith(".timer"):
            systemctl("restart" if entry["path"] in written else "start", unit)

    if any(p.startswith("/etc/dnsmasq.d/") or "/dnsmasq.service.d/" in p for p in written):
        systemctl("try-restart", "dnsmasq")

    write(SIGNATURE_FILE, SIGNATURE + "\n", 0o644)
    print("vdl-sync: ok written=%d removed=%d" % (len(written), len(removed)))
    for path in written:
        print("  + " + path)
    for path in removed:
        print("  - " + path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
