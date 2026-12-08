#!/usr/bin/env python3
"""Build a private /sys view that presents the GPU-P device as a real NVIDIA GPU.

Why this exists
---------------
CUDA/NVML working is not the same as an application seeing a GPU.  fnOS's
libhwinfo (system monitor) and mediasrv (media server) enumerate GPUs with
libpci over /sys/bus/pci/devices and only accept PCI class 0x0300 / 0x0302 /
0x0380.  Under GPU-P the only PCI device is Microsoft 1414:008e (class
0x030200, driver dxgkrnl), so they report zero GPUs while nvidia-smi is
perfectly happy.

This script writes a directory tree that is bind-mounted over
/sys/bus/pci/devices and /sys/class/drm inside ONE service's mount namespace.
The real /sys is never modified, so nothing else on the box changes.

It also creates the /dev/dri pieces those apps need:
  * a card node with the dxg card's major/minor (mediasrv realpath()s the
    by-path links, so the node has to exist, not just the symlink)
  * /dev/dri/by-path/pci-<slot>-{card,render}

Nothing here is fnOS-version specific: the slot and device id come from
nvidia-smi, and the DRM card is found by matching the dxg VMBus device.

usage: prepare_gpu_view.py <viewdir>
"""
import fcntl
import json
import os
import re
import shutil
import stat
import subprocess
import sys

NVIDIA_SMI = os.environ.get("NVIDIA_SMI", "/usr/lib/wsl/lib/nvidia-smi")
LOCK_PATH = "/run/fnos-gpup-dev-dri.lock"


def die(msg):
    sys.stderr.write("prepare_gpu_view: %s\n" % msg)
    sys.exit(1)


def nvidia_gpu():
    """Return (slot, device_id, name) for the single NVIDIA GPU, or die."""
    try:
        out = subprocess.check_output(
            [NVIDIA_SMI, "--query-gpu=pci.bus_id,pci.device_id,name",
             "--format=csv,noheader"],
            text=True, stderr=subprocess.STDOUT)
    except (OSError, subprocess.CalledProcessError) as exc:
        die("nvidia-smi failed: %s" % exc)
    rows = [r for r in out.strip().splitlines() if r.strip()]
    if len(rows) != 1:
        die("expected exactly 1 NVIDIA GPU, got %d" % len(rows))
    bus, devid, name = [f.strip() for f in rows[0].split(",", 2)]
    m = re.match(r"^([0-9a-fA-F]{4,8}):([0-9a-fA-F]{2}):([0-9a-fA-F]{2})\.([0-7])$",
                 bus)
    if not m:
        die("unparsable pci.bus_id %r" % bus)
    slot = "0000:%s:%s.%s" % (m.group(2).lower(), m.group(3).lower(), m.group(4))
    # nvidia-smi reports pci.device_id as 0x<device><vendor>
    dev = (int(devid, 16) >> 16) & 0xFFFF
    return slot, dev, name


def dxg_card():
    """The /dev/dri/cardN node that belongs to the dxg (GPU-P) device."""
    for entry in sorted(os.listdir("/sys/class/drm")):
        if not re.match(r"^card\d+$", entry):
            continue
        dev = os.path.realpath("/sys/class/drm/%s/device" % entry)
        # dxgkrnl hangs off VMBus, so the device path contains VMBUS (or the
        # dxg channel GUID on kernels that name it that way).
        if "VMBUS" in dev or "5620e0c7" in dev:
            node = "/dev/dri/" + entry
            if os.path.exists(node):
                return node
    return None


def first_render():
    """First renderD* node.  dxg exposes no render node of its own."""
    for entry in sorted(os.listdir("/sys/class/drm")):
        if re.match(r"^renderD\d+$", entry) and os.path.exists("/dev/dri/" + entry):
            return entry
    return None


def pci_config(vendor, device):
    """Minimal 256-byte type-0 config space so libpci can fill BARs."""
    cfg = bytearray(256)
    cfg[0:2] = vendor.to_bytes(2, "little")
    cfg[2:4] = device.to_bytes(2, "little")
    cfg[4:6] = (0x0007).to_bytes(2, "little")      # command: io|mem|busmaster
    cfg[6:8] = (0x0010).to_bytes(2, "little")      # status: cap list
    cfg[8] = 0xA1                                   # revision
    cfg[9:12] = bytes((0x00, 0x00, 0x03))           # prog-if, subclass, class
    cfg[0x0C] = 0x10                                # cache line
    cfg[0x0E] = 0x00                                # header type: normal
    cfg[0x10:0x14] = (0xFA000000).to_bytes(4, "little")  # BAR0: 16 MiB mem
    cfg[0x2C:0x2E] = vendor.to_bytes(2, "little")   # subsystem vendor
    cfg[0x2E:0x30] = (0x0000).to_bytes(2, "little")
    cfg[0x3C] = 0xFF                                # irq line
    cfg[0x3D] = 0x01                                # irq pin
    return bytes(cfg)


def write(path, text):
    with open(path, "w") as fh:
        fh.write(text)


def build(view, slot, device, name):
    if os.path.exists(view):
        shutil.rmtree(view)
    os.makedirs(view)

    # --- /sys/bus/pci/devices replacement -------------------------------
    devs = os.path.join(view, "sys-bus-pci-devices")
    os.makedirs(devs)
    real = "/sys/bus/pci/devices"
    for entry in os.listdir(real):
        os.symlink(os.path.realpath(os.path.join(real, entry)),
                   os.path.join(devs, entry))

    fake = os.path.join(devs, slot)
    os.makedirs(fake)
    write(os.path.join(fake, "vendor"), "0x%04x\n" % 0x10DE)
    write(os.path.join(fake, "device"), "0x%04x\n" % device)
    write(os.path.join(fake, "class"), "0x030000\n")
    write(os.path.join(fake, "revision"), "0xa1\n")
    write(os.path.join(fake, "subsystem_vendor"), "0x10de\n")
    write(os.path.join(fake, "subsystem_device"), "0x0000\n")
    write(os.path.join(fake, "irq"), "255\n")
    write(os.path.join(fake, "modalias"),
          "pci:v000010DEd%08Xsv000010DEsd00000000bc03sc00i00\n" % device)
    write(os.path.join(fake, "uevent"),
          "DRIVER=nvidia\nPCI_CLASS=30000\nPCI_ID=10DE:%04X\n"
          "PCI_SUBSYS_ID=10DE:0000\nPCI_SLOT_NAME=%s\nMODALIAS=pci:v000010DEd%08X"
          "sv000010DEsd00000000bc03sc00i00\n" % (device, slot, device))
    with open(os.path.join(fake, "config"), "wb") as fh:
        fh.write(pci_config(0x10DE, device))

    # driver symlink: libpci reports the basename as the driver name
    drvdir = os.path.join(view, "drivers", "nvidia")
    os.makedirs(drvdir)
    os.symlink(drvdir, os.path.join(fake, "driver"))

    # --- /sys/class/drm replacement -------------------------------------
    drm = os.path.join(view, "sys-class-drm")
    os.makedirs(drm)
    used = set()
    for entry in os.listdir("/sys/class/drm"):
        used.add(entry)
        os.symlink(os.path.realpath(os.path.join("/sys/class/drm", entry)),
                   os.path.join(drm, entry))

    idx = 0
    while "card%d" % idx in used:
        idx += 1
    card = "card%d" % idx
    os.makedirs(os.path.join(drm, card))
    os.symlink("/sys/bus/pci/devices/" + slot, os.path.join(drm, card, "device"))
    write(os.path.join(drm, card, "uevent"), "DEVTYPE=drm_minor\n")

    # --- /dev/dri --------------------------------------------------------
    # Needs root (devtmpfs); an unprivileged dry run skips this part.
    # resmon and mediasrv start together at boot and both run this script, so
    # the shared /dev/dri edits are serialised with a lock.
    src_card = dxg_card()
    src_render = first_render()
    links = {}
    lock = None
    try:
        lock = open(LOCK_PATH, "w")
        fcntl.flock(lock, fcntl.LOCK_EX)
    except OSError:
        pass    # unprivileged dry run
    try:
        if src_card:
            node = "/dev/dri/" + card
            try:
                if not os.path.exists(node):
                    st = os.stat(src_card)
                    os.mknod(node, 0o660 | stat.S_IFCHR, st.st_rdev)
                    os.chown(node, 0, st.st_gid)
                    os.chmod(node, 0o660)   # mknod honours umask
            except OSError as exc:
                sys.stderr.write("prepare_gpu_view: mknod %s skipped (%s)\n"
                                 % (node, exc))
        try:
            bypath = "/dev/dri/by-path"
            os.makedirs(bypath, exist_ok=True)
            for suffix, target in (("card", card), ("render", src_render)):
                if not target:
                    continue
                link = os.path.join(bypath, "pci-%s-%s" % (slot, suffix))
                if os.path.islink(link) or os.path.exists(link):
                    os.unlink(link)
                os.symlink("../" + target, link)
                links[suffix] = link
        except OSError as exc:
            sys.stderr.write("prepare_gpu_view: by-path skipped (%s)\n" % exc)
    finally:
        if lock:
            fcntl.flock(lock, fcntl.LOCK_UN)
            lock.close()

    return {"slot": slot, "card": card, "name": name,
            "devices": devs, "drm": drm, "links": links}


def main():
    if len(sys.argv) != 2:
        die("usage: prepare_gpu_view.py <viewdir>")
    view = os.path.abspath(sys.argv[1])
    slot, device, name = nvidia_gpu()
    print(json.dumps(build(view, slot, device, name), indent=2))


if __name__ == "__main__":
    main()
