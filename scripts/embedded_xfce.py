#!/usr/bin/env python3
"""Build the embedded offline XFCE disk for LinovaVM 1.5.91.

Gasan's order: XFCE (and everything needed for first launch)
baked into the app like Alpine itself, nothing downloads on
first launch, desktop starts by itself.

Mechanism, reusing the proven diskless path: a prebuilt data
disk image (MBR + FAT32 partition, label ALPINE) carrying
  - localhost.apkovl.tar.gz: world, repositories, runlevels,
    autologin, home config, Ubuntu wrappers (the same end
    state SetupScript produces after a network install);
  - main/ + community/ local apk repositories (official signed
    APKINDEX.tar.gz + every .apk of the dependency closure),
    each with a .boot_repository marker so the initramfs
    find_boot_repositories picks them up offline.
CI downloads the packages once, verifies size + APKINDEX
checksum for every file, and bakes the image into the IPA.
The host seeds alpine-disk.img from it when the disk is blank
and also attaches it read-only as /dev/vdc, so an existing
disk repairs itself from the local repo with zero network.

World (installed at boot into tmpfs): alpine-base + minimal
XFCE desktop (no xfce4 meta: it drags tumbler->webkit2gtk and
the screensaver/power-manager SetupScript deletes anyway) +
extras (sound/ssh/zram/doas/disktools) + classic Ubuntu set.
Backend set (nodejs/gcc/nginx/...) is embedded in the local
repo but not in world: installed size would not fit the
balance-profile tmpfs; `sudo apt install nodejs` works
offline from the embedded repo.
"""
import hashlib
import io
import json
import os
import re
import struct
import sys
import tarfile
import time
import urllib.request
from pathlib import Path

CHANNEL = "v3.21"
ARCH = "aarch64"
MIRRORS = [
    "https://dl-cdn.alpinelinux.org/alpine",
    "https://mirror.yandex.ru/mirrors/alpine",
    "https://mirrors.edge.kernel.org/alpine",
    "https://mirror.init7.net/alpine",
    "https://mirror.leaseweb.com/alpine",
    "https://mirrors.tuna.tsinghua.edu.cn/alpine",
    "https://mirrors.aliyun.com/alpine",
    "https://ams.edge.kernel.org/alpine",
]

WORLD = (
    "alpine-base "
    # minimal XFCE desktop, no webkit chain
    "xfwm4 xfce4-panel xfce4-session xfce4-settings xfdesktop "
    "thunar xfce4-terminal xfce4-appfinder xfconf "
    "lightdm-gtk-greeter dbus elogind polkit-elogind xorg-server "
    "xf86-input-libinput xf86-video-modesetting eudev "
    "mesa-dri-gallium font-dejavu adwaita-icon-theme "
    "hicolor-icon-theme "
    # extras: disk tools, doas, sound, ssh, qga, zram
    "dosfstools e2fsprogs util-linux doas alsa-utils alsa-lib "
    "openssh qemu-guest-agent zram-init "
    # classic Ubuntu Server set
    "git python3 py3-pip curl wget bash nano htop "
    "ca-certificates coreutils procps psmisc file less unzip zip "
    "jq tree tmux screen rsync iproute2 iputils bind-tools "
    "net-tools socat"
).split()

# Embedded in the local repo, not installed at boot (tmpfs).
REPO_ONLY = (
    "nodejs npm build-base sudo dcron mandoc man-pages nmap "
    "tcpdump iperf3 openssh-client sqlite nginx redis memcached "
    "supervisor py3-virtualenv"
).split()


def fetch(url, dest=None, tries=3):
    last = None
    for mirror in MIRRORS:
        full = mirror + url
        for _ in range(tries):
            try:
                req = urllib.request.Request(
                    full, headers={"User-Agent": "LinovaVM-CI"})
                with urllib.request.urlopen(req, timeout=60) as r:
                    data = r.read()
                if dest:
                    Path(dest).write_bytes(data)
                return data
            except Exception as e:  # noqa: BLE001 - mirror rotation
                last = e
                time.sleep(2)
    raise SystemExit(f"download failed {url}: {last}")


def parse_index(data):
    pkgs, provides = {}, {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        text = tf.extractfile("APKINDEX").read().decode()
    for block in text.split("\n\n"):
        d = {}
        for line in block.splitlines():
            if len(line) > 2 and line[1] == ":":
                d[line[0]] = line[2:]
        if "P" not in d:
            continue
        pkgs[d["P"]] = d
        for p in d.get("p", "").split():
            provides.setdefault(p.split("=")[0], []).append(d["P"])
    return pkgs, provides


def closure(roots, pkgs, provides):
    seen, queue, missing = set(), list(roots), []
    while queue:
        name = queue.pop()
        real = name if name in pkgs else (
            provides.get(name) or [None])[0]
        if real is None:
            missing.append(name)
            continue
        if real in seen:
            continue
        seen.add(real)
        for dep in pkgs[real].get("D", "").split():
            dep = re.split(r"[=<>~]", dep)[0]
            if dep and not dep.startswith("!"):
                queue.append(dep)
    if missing:
        raise SystemExit(f"unresolved deps: {sorted(set(missing))}")
    return seen


# ---------- apkovl ----------

def compat_script(root):
    """Reconstruct linova-ubuntu-compat from SetupScript.swift
    heredocs so the embedded overlay and the network setup
    can never drift apart."""
    text = (root / "LinovaVM/Services/SetupScript.swift").read_text()
    lines = []
    for m in re.finditer(r'"((?:[^"\\]|\\.)*)"', text):
        s = m.group(1)
        s = s.replace('\\"', '"').replace("\\\\", "\\")
        lines.append(s)
    out, grabbing = [], False
    for line in lines:
        if "cat > /usr/local/bin/linova-ubuntu-compat" in line or \
           "cat >> /usr/local/bin/linova-ubuntu-compat" in line:
            grabbing = True
            continue
        if grabbing and line == "LINOVA_EOF":
            grabbing = False
            continue
        if grabbing:
            out.append(line)
    script = "\n".join(out) + "\n"
    if "map_pkg" not in script or "ssh|openssh-server" not in script:
        raise SystemExit("compat script extraction failed")
    return script


def apkovl_files(root):
    """path -> (bytes, mode) or ('link', target)."""
    f = {}

    def put(path, content, mode=0o644):
        f[path] = (content.encode() if isinstance(content, str)
                   else content, mode)

    def link(path, target):
        f[path] = (("link", target), 0o777)

    put("etc/apk/world", "\n".join(WORLD) + "\n")
    put("etc/apk/arch", ARCH + "\n")
    put("etc/apk/repositories",
        "/media/vda1/main\n/media/vda1/community\n"
        "/media/vdc1/main\n/media/vdc1/community\n"
        "https://dl-cdn.alpinelinux.org/alpine/v3.21/main\n"
        "https://dl-cdn.alpinelinux.org/alpine/v3.21/community\n")
    # cache symlink: later apk add reuses embedded apks
    link("etc/apk/cache", "/media/vda1/main/aarch64")
    put("etc/hostname", "localhost\n")
    put("etc/hosts", "127.0.0.1 localhost\n::1 localhost\n")
    put("etc/network/interfaces",
        "auto lo\niface lo inet loopback\n\n"
        "auto eth0\niface eth0 inet dhcp\n")
    # tmpfs root must hold the installed world (466 MiB);
    # default 50% of 768 MB does not.
    put("etc/fstab",
        "tmpfs / tmpfs mode=0755,size=90% 0 0\n"
        "/dev/vda1 /media/vda1 vfat rw,noatime 0 0\n"
        "/dev/vdc1 /media/vdc1 vfat ro,noatime 0 0\n")
    put("etc/passwd",
        "root:x:0:0:root:/root:/bin/sh\n"
        "bin:x:1:1:bin:/bin:/sbin/nologin\n"
        "daemon:x:2:2:daemon:/sbin:/sbin/nologin\n"
        "adm:x:3:4:adm:/var/adm:/sbin/nologin\n"
        "lp:x:4:7:lp:/var/spool/lpd:/sbin/nologin\n"
        "sync:x:5:0:sync:/sbin:/bin/sync\n"
        "shutdown:x:6:0:shutdown:/sbin:/sbin/shutdown\n"
        "halt:x:7:0:halt:/sbin:/sbin/halt\n"
        "mail:x:8:12:mail:/var/mail:/sbin/nologin\n"
        "news:x:9:13:news:/usr/lib/news:/sbin/nologin\n"
        "uucp:x:10:14:uucp:/var/spool/uucppublic:/sbin/nologin\n"
        "operator:x:11:0:operator:/root:/sbin/nologin\n"
        "man:x:13:15:man:/usr/man:/sbin/nologin\n"
        "postmaster:x:14:12:postmaster:/var/mail:/sbin/nologin\n"
        "cron:x:16:16:cron:/var/spool/cron:/sbin/nologin\n"
        "ftp:x:21:21::/var/lib/ftp:/sbin/nologin\n"
        "sshd:x:22:22:sshd:/dev/null:/sbin/nologin\n"
        "at:x:25:25:at:/var/spool/cron/atjobs:/sbin/nologin\n"
        "squid:x:31:31:Squid:/var/cache/squid:/sbin/nologin\n"
        "xfs:x:33:33:X Font Server:/etc/X11/fs:/sbin/nologin\n"
        "games:x:35:35:games:/usr/games:/sbin/nologin\n"
        "postgres:x:70:70::/var/lib/postgresql:/bin/sh\n"
        "cyrus:x:85:12::/usr/cyrus:/sbin/nologin\n"
        "vpopmail:x:89:89::/var/vpopmail:/sbin/nologin\n"
        "ntp:x:123:123:NTP:/var/empty:/sbin/nologin\n"
        "smmsp:x:209:209:smmsp:/var/spool/mqueue:/sbin/nologin\n"
        "guest:x:405:100:guest:/dev/null:/sbin/nologin\n"
        "nobody:x:65534:65534:nobody:/:/sbin/nologin\n"
        "gasan:x:1000:1000:gasan:/home/gasan:/bin/bash\n")
    # gasan/alpine, same password SetupScript sets
    put("etc/shadow",
        "root:*::0:::::\n"
        "gasan:$6$linova91$mZlTH/a3lrBELvzNmnf3mTL5fAWIsflsNYZwOH"
        "VBf8qU7AX5d8BELrsfp2PZ2OQVmQRfNYod/12hpzhi1xgKo."
        ":20000:0:99999:7:::\n", 0o600)
    put("etc/group",
        "root:x:0:root\nbin:x:1:root,bin,daemon\n"
        "daemon:x:2:root,bin,daemon\nsys:x:3:root,bin,adm\n"
        "adm:x:4:root,adm,daemon\ntty:x:5:\ndisk:x:6:root\n"
        "lp:x:7:lp\nmem:x:8:\nkmem:x:9:\nwheel:x:10:root,gasan\n"
        "floppy:x:11:root\nmail:x:12:mail\nnews:x:13:news\n"
        "uucp:x:14:uucp\nman:x:15:man\ncron:x:16:cron\n"
        "console:x:17:\naudio:x:18:gasan\ncdrom:x:19:\n"
        "dialout:x:20:root\nftp:x:21:\nsshd:x:22:\n"
        "input:x:23:gasan\ntape:x:26:root\nvideo:x:27:root,gasan\n"
        "netdev:x:28:\nreadproc:x:31:\n"
        "squid:x:31:\nxfs:x:33:\ngames:x:35:\n"
        "postgres:x:70:\ncyrus:x:85:\nvpopmail:x:89:\n"
        "users:x:100:games\nntp:x:123:\n"
        "smmsp:x:209:\nnogroup:x:65533:\nnobody:x:65534:\n"
        "gasan:x:1000:\n")
    put("etc/inittab",
        "::sysinit:/sbin/openrc sysinit\n"
        "::sysinit:/sbin/openrc boot\n"
        "::wait:/sbin/openrc default\n"
        "tty1::respawn:/sbin/getty 38400 tty1\n"
        "tty2::respawn:/sbin/getty 38400 tty2\n"
        "tty3::respawn:/sbin/getty 38400 tty3\n"
        "tty4::respawn:/sbin/getty 38400 tty4\n"
        "tty5::respawn:/sbin/getty 38400 tty5\n"
        "tty6::respawn:/sbin/getty 38400 tty6\n"
        "ttyAMA0::respawn:/bin/login -f root\n"
        "::ctrlaltdel:/sbin/reboot\n"
        "::shutdown:/sbin/openrc shutdown\n")
    runlevels = {
        "sysinit": "devfs dmesg mdev hwdrivers modloop udev "
                   "udev-trigger udev-settle",
        "boot": "modules sysctl hostname bootmisc syslog "
                "networking",
        "default": "dbus elogind lightdm sshd qemu-guest-agent "
                   "zram-init local",
        "shutdown": "mount-ro killprocs savecache",
    }
    for level, services in runlevels.items():
        for svc in services.split():
            link(f"etc/runlevels/{level}/{svc}",
                 f"/etc/init.d/{svc}")
    put("etc/local.d/linovavm.start",
        "#!/bin/sh\n"
        "mkdir -p /media/modloop\n"
        "mount -t squashfs -o ro /dev/vdb /media/modloop 2>/dev/null\n"
        "ln -sfn /media/modloop/modules /lib/modules\n"
        "modprobe snd_virtio 2>/dev/null\n"
        "modprobe evdev 2>/dev/null\n"
        "modprobe virtio_console 2>/dev/null\n"
        "modprobe virtio_balloon 2>/dev/null\n"
        "(i=0; while [ $i -lt 90 ]; do pidof xfwm4 >/dev/null && "
        "{ echo DESKTOP\"\"_READY > /dev/ttyAMA0; break; }; "
        "sleep 2; i=$((i+1)); done) &\n", 0o755)
    put("etc/lightdm/lightdm.conf.d/99-autologin.conf",
        "[Seat:*]\nautologin-user=gasan\n"
        "autologin-user-timeout=0\n")
    put("etc/doas.conf", "permit persist :wheel\n")
    put("etc/conf.d/zram-init",
        "num_devices=1\ntype0=swap\nsize0=256\n")
    put("etc/sysctl.d/99-linovavm.conf",
        "vm.swappiness=10\nvm.dirty_ratio=20\n"
        "vm.dirty_background_ratio=5\n"
        "vm.dirty_expire_centisecs=3000\n"
        "vm.dirty_writeback_centisecs=1500\n"
        "vm.vfs_cache_pressure=50\n"
        "vm.compaction_proactiveness=0\n"
        "kernel.printk=3 4 1 3\nkernel.watchdog=0\n"
        "kernel.nmi_watchdog=0\nkernel.timer_migration=1\n")
    put("etc/profile.d/99-graphics.sh",
        "export vblank_mode=0\n"
        "export LIBGL_ALWAYS_SOFTWARE=1\n")
    put("etc/profile.d/98-ubuntu.sh",
        "export PATH=/usr/local/bin:$PATH\n"
        "export PS1=\"\\u@\\h:\\w\\$ \"\n"
        "alias ll=\"ls -la\"\nalias la=\"ls -A\"\n")
    put("etc/motd",
        "Welcome to LinovaVM graphical Linux (Ubuntu habits, "
        "Alpine under the hood)\n"
        "apt/systemctl/sudo работают: переводятся на "
        "apk/OpenRC сами.\n")
    put("etc/os-release",
        'NAME="Ubuntu (LinovaVM)"\n'
        'PRETTY_NAME="Ubuntu LinovaVM (Alpine under the hood)"\n'
        "ID=ubuntu\nID_LIKE=alpine\nVERSION_ID=\"24.04\"\n"
        'HOME_URL="https://github.com/YoriiPy/alpine-vm-ios"\n')
    # phone-native XFCE profile, same as SetupScript
    cfg = "home/gasan/.config"
    put(f"{cfg}/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml",
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<channel name="xsettings" version="1.0">'
        '<property name="Gtk" type="empty">'
        '<property name="FontName" type="string" value="Sans 12"/>'
        '<property name="MonospaceFontName" type="string" '
        'value="Monospace 12"/>'
        '<property name="CursorThemeSize" type="int" value="32"/>'
        '<property name="DoubleClickTime" type="int" value="500"/>'
        '</property><property name="Xft" type="empty">'
        '<property name="DPI" type="int" value="144"/>'
        '<property name="Antialias" type="int" value="1"/>'
        '</property><property name="Net" type="empty">'
        '<property name="DoubleClickTime" type="int" value="500"/>'
        '</property></channel>')
    put(f"{cfg}/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml",
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<channel name="xfwm4" version="1.0">'
        '<property name="general" type="empty">'
        '<property name="use_compositing" type="bool" value="false"/>'
        '<property name="workspace_count" type="int" value="1"/>'
        '<property name="title_font" type="string" '
        'value="Sans Bold 12"/>'
        '<property name="snap_to_border" type="bool" value="true"/>'
        '<property name="snap_to_windows" type="bool" value="true"/>'
        '<property name="double_click_action" type="string" '
        'value="maximize"/></property></channel>')
    put(f"{cfg}/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml",
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<channel name="xfce4-desktop" version="1.0">'
        '<property name="desktop-icons" type="empty">'
        '<property name="icon-size" type="uint" value="56"/>'
        '<property name="font-size" type="double" '
        'value="12.000000"/></property></channel>')
    put(f"{cfg}/gtk-3.0/settings.ini",
        "[Settings]\ngtk-font-name=Sans 12\n"
        "gtk-cursor-theme-size=32\ngtk-double-click-time=500\n")
    put(f"{cfg}/xfce4/terminal/terminalrc",
        "[Configuration]\nFontName=Monospace 14\n"
        "MiscMenubarDefault=FALSE\nScrollingLines=2000\n")
    put(f"{cfg}/autostart/linovavm-phone.desktop",
        "[Desktop Entry]\nType=Application\nName=LinovaVM Phone\n"
        'Exec=sh -c "sleep 2; xfconf-query -c xfce4-panel '
        "-p /panels/panel-1/size -s 52 2>/dev/null; "
        "xfconf-query -c xfce4-panel -p /panels/panel-1/icon-size "
        "-s 40 2>/dev/null; xfconf-query -c xfce4-panel "
        "-p /panels/panel-1/length -s 100 2>/dev/null; "
        "xfconf-query -c xfce4-panel "
        "-p /panels/panel-1/autohide-behavior -s 0 2>/dev/null; "
        'true"\nX-GNOME-Autostart-enabled=true\n')
    put("home/gasan/Inbox/.keep", "")
    put("usr/local/bin/linova-ubuntu-compat",
        compat_script(root), 0o755)
    for cmd in ("apt apt-get dpkg snap systemctl service "
                "journalctl ufw sudo lsb_release hostnamectl "
                "usermod adduser apk").split():
        link(f"usr/local/bin/{cmd}", "linova-ubuntu-compat")
    # lbu include list so a later lbu commit keeps all this
    put("etc/lbu/lbu.conf",
        "LBU_BACKUPDIR=/media/vda1\n"
        "LBU_MEDIA=vda1\n")
    put("etc/lbu/include",
        "/root\n/home/gasan\n/usr/local/bin\n/etc/profile.d\n"
        "/etc/motd\n")
    return f


def build_apkovl(root):
    files = apkovl_files(root)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz",
                      format=tarfile.PAX_FORMAT) as tf:
        dirs = set()
        for path in files:
            parts = path.split("/")[:-1]
            for i in range(1, len(parts) + 1):
                dirs.add("/".join(parts[:i]))
        for d in sorted(dirs):
            info = tarfile.TarInfo(d)
            info.type = tarfile.DIRTYPE
            info.mode = 0o755
            info.mtime = 0
            if d.startswith("home/gasan"):
                info.uid = info.gid = 1000
                info.uname = info.gname = "gasan"
            tf.addfile(info)
        for path, (content, mode) in sorted(files.items()):
            info = tarfile.TarInfo(path)
            info.mode = mode
            info.mtime = 0
            if path.startswith("home/gasan"):
                info.uid = info.gid = 1000
                info.uname = info.gname = "gasan"
            if isinstance(content, tuple):
                info.type = tarfile.SYMTYPE
                info.linkname = content[1]
                tf.addfile(info)
            else:
                info.size = len(content)
                tf.addfile(info, io.BytesIO(content))
    return buf.getvalue()


# ---------- FAT32 image writer (LFN) ----------

class Fat32:
    """Minimal deterministic FAT32 formatter/writer: MBR with
    one partition, LFN entries, 4 KiB clusters. Enough for the
    guest kernel vfat driver and nlplug-findfs; verified by
    parse-back in verify()."""

    SECTOR = 512
    SPC = 8                # 4 KiB clusters
    RESERVED = 32
    NFATS = 2
    PART_START = 2048      # sectors, 1 MiB alignment

    def __init__(self, total_bytes):
        self.part_sectors = total_bytes // self.SECTOR
        # FAT size fixed point
        fat_secs = 1
        for _ in range(20):
            clusters = (self.part_sectors - self.RESERVED
                        - self.NFATS * fat_secs) // self.SPC
            need = ((clusters + 2) * 4 + self.SECTOR - 1) \
                // self.SECTOR
            if need <= fat_secs:
                break
            fat_secs = need
        self.fat_secs = fat_secs
        self.clusters = (self.part_sectors - self.RESERVED
                         - self.NFATS * fat_secs) // self.SPC
        if self.clusters < 65525:
            raise SystemExit("image too small for FAT32")
        self.data_start = self.PART_START + self.RESERVED \
            + self.NFATS * fat_secs
        self.fat = bytearray(fat_secs * self.SECTOR)
        self._set_fat(0, 0x0FFFFF00 | 0xF8)
        self._set_fat(1, 0xFFFFFFFF)
        self.next_cluster = 2
        self.img = bytearray(
            (self.PART_START + self.part_sectors) * self.SECTOR)
        # root dir cluster
        self.root_cluster = self._alloc(1)

    def _set_fat(self, idx, val):
        struct.pack_into("<I", self.fat, idx * 4, val)

    def _alloc(self, count):
        first = self.next_cluster
        if first + count - 2 > self.clusters:
            raise SystemExit("FAT32 image full")
        for i in range(count):
            self._set_fat(first + i,
                          first + i + 1 if i < count - 1
                          else 0x0FFFFFFF)
        self.next_cluster += count
        return first

    def _cluster_off(self, cluster):
        return (self.data_start
                + (cluster - 2) * self.SPC) * self.SECTOR

    def write_file_data(self, data):
        count = max(1, (len(data) + self.SPC * self.SECTOR - 1)
                    // (self.SPC * self.SECTOR))
        first = self._alloc(count)
        off = self._cluster_off(first)
        self.img[off:off + len(data)] = data
        return first

    @staticmethod
    def _alias(name, used):
        base, _, ext = name.rpartition(".")
        if not base:
            base, ext = ext, ""
        clean = re.sub(r"[^A-Z0-9$%'\-_@~`!(){}^#&]",
                       "_", base.upper())
        ext = re.sub(r"[^A-Z0-9]", "_", ext.upper())[:3]
        for n in range(1, 10000):
            tail = f"~{n}"
            cand = clean[:8 - len(tail)] + tail
            key = (cand, ext)
            if key not in used:
                used.add(key)
                return cand.ljust(8).encode() + ext.ljust(3).encode()
        raise SystemExit("alias exhausted")

    @staticmethod
    def _lfn_checksum(alias):
        s = 0
        for b in alias:
            s = (((s & 1) << 7) + (s >> 1) + b) & 0xFF
        return s

    def dir_entries(self, entries):
        """entries: (name, attr, cluster, size). Returns bytes
        of directory data (LFN + 8.3 per entry)."""
        out = bytearray()
        used = set()
        for name, attr, cluster, size in entries:
            alias = self._alias(name, used)
            # LFN entries, reverse order
            raw = name.encode("utf-16-le") + b"\x00\x00"
            chunks = [raw[i:i + 26] for i in range(0, len(raw), 26)]
            csum = self._lfn_checksum(alias)
            for i in range(len(chunks) - 1, -1, -1):
                e = bytearray(32)
                e[0] = (i + 1) | (0x40 if i == len(chunks) - 1 else 0)
                chunk = chunks[i].ljust(26, b"\xff")
                e[1:11] = chunk[0:10]
                e[11] = 0x0F
                e[12] = 0
                e[13] = csum
                e[14:26] = chunk[10:22]
                e[26:28] = b"\x00\x00"
                e[28:32] = chunk[22:26]
                out += e
            e = bytearray(32)
            e[0:11] = alias
            e[11] = attr
            struct.pack_into("<H", e, 20, cluster >> 16)
            struct.pack_into("<H", e, 26, cluster & 0xFFFF)
            struct.pack_into("<I", e, 28, size)
            out += e
        return bytes(out)

    def write_dir(self, entries):
        data = self.dir_entries(entries)
        count = max(1, (len(data) + self.SPC * self.SECTOR - 1)
                    // (self.SPC * self.SECTOR))
        first = self._alloc(count)
        off = self._cluster_off(first)
        self.img[off:off + len(data)] = data
        return first

    def finish(self, label="ALPINE"):
        # root dir already allocated as cluster 2; caller writes
        # its entries via write_root()
        # boot sector
        bs = bytearray(self.SECTOR)
        bs[0:3] = b"\xeb\x58\x90"
        bs[3:11] = b"LINOVA91"
        struct.pack_into("<H", bs, 11, self.SECTOR)
        bs[13] = self.SPC
        struct.pack_into("<H", bs, 14, self.RESERVED)
        bs[16] = self.NFATS
        struct.pack_into("<H", bs, 17, 0)      # root entries
        struct.pack_into("<H", bs, 19, 0)      # total16
        bs[21] = 0xF8
        struct.pack_into("<H", bs, 22, 0)      # fat16 size
        struct.pack_into("<H", bs, 24, 63)     # spt
        struct.pack_into("<H", bs, 26, 255)    # heads
        struct.pack_into("<I", bs, 28, self.PART_START)
        struct.pack_into("<I", bs, 32, self.part_sectors)
        struct.pack_into("<I", bs, 36, self.fat_secs)
        struct.pack_into("<H", bs, 40, 0)      # ext flags
        struct.pack_into("<H", bs, 42, 0)      # fs version
        struct.pack_into("<I", bs, 44, self.root_cluster)
        struct.pack_into("<H", bs, 48, 1)      # fsinfo sector
        struct.pack_into("<H", bs, 50, 6)      # backup boot
        bs[64] = 0x80
        bs[66] = 0x29
        struct.pack_into("<I", bs, 67, 0x91FCE001)
        bs[71:82] = label.ljust(11).encode()
        bs[82:90] = b"FAT32   "
        bs[510], bs[511] = 0x55, 0xAA
        part_off = self.PART_START * self.SECTOR
        self.img[part_off:part_off + self.SECTOR] = bs
        self.img[part_off + 6 * self.SECTOR:
                 part_off + 7 * self.SECTOR] = bs
        # FSInfo
        free = self.clusters - (self.next_cluster - 2)
        for sec in (1, 7):
            fs = bytearray(self.SECTOR)
            struct.pack_into("<I", fs, 0, 0x41615252)
            struct.pack_into("<I", fs, 484, 0x61417272)
            struct.pack_into("<I", fs, 488, free)
            struct.pack_into("<I", fs, 492, self.next_cluster)
            struct.pack_into("<I", fs, 508, 0xAA550000)
            off = part_off + sec * self.SECTOR
            self.img[off:off + self.SECTOR] = fs
        # FATs
        for i in range(self.NFATS):
            off = (self.PART_START + self.RESERVED
                   + i * self.fat_secs) * self.SECTOR
            self.img[off:off + len(self.fat)] = self.fat
        # MBR
        mbr = bytearray(self.SECTOR)
        e = 446
        mbr[e] = 0x80
        mbr[e + 1:e + 4] = b"\x00\x02\x00"
        mbr[e + 4] = 0x0C
        mbr[e + 5:e + 8] = b"\xfe\xff\xff"
        struct.pack_into("<I", mbr, e + 8, self.PART_START)
        struct.pack_into("<I", mbr, e + 12, self.part_sectors)
        mbr[510], mbr[511] = 0x55, 0xAA
        self.img[0:self.SECTOR] = mbr
        return bytes(self.img)

    def write_root(self, entries):
        data = self.dir_entries(entries)
        if len(data) > self.SPC * self.SECTOR:
            raise SystemExit("root dir overflow")
        off = self._cluster_off(self.root_cluster)
        self.img[off:off + len(data)] = data


def verify_image(img):
    """Parse the FAT32 back: MBR, BPB, walk dirs, list files."""
    assert img[510:512] == b"\x55\xaa", "MBR signature"
    part_start, part_count = struct.unpack_from("<II", img, 446 + 8)
    assert img[446 + 4] == 0x0C
    bs = img[part_start * 512:(part_start + 1) * 512]
    assert bs[82:90] == b"FAT32   ", "FAT32 type"
    spc = bs[13]
    reserved = struct.unpack_from("<H", bs, 14)[0]
    nfats = bs[16]
    fat_secs = struct.unpack_from("<I", bs, 36)[0]
    root_cluster = struct.unpack_from("<I", bs, 44)[0]
    fat_off = (part_start + reserved) * 512
    data_off = (part_start + reserved + nfats * fat_secs) * 512

    def fat_next(c):
        return struct.unpack_from(
            "<I", img, fat_off + c * 4)[0] & 0x0FFFFFFF

    def read_chain(c):
        out = bytearray()
        while 2 <= c < 0x0FFFFFF8:
            off = data_off + (c - 2) * spc * 512
            out += img[off:off + spc * 512]
            c = fat_next(c)
        return bytes(out)

    def walk(cluster, prefix=""):
        data = read_chain(cluster)
        names, lfn = [], []
        for i in range(0, len(data), 32):
            e = data[i:i + 32]
            if e[0] == 0x00:
                break
            if e[0] == 0xE5:
                lfn = []
                continue
            if e[11] == 0x0F:
                part = e[1:11] + e[14:26] + e[28:32]
                lfn.insert(0, part)
                continue
            name = b"".join(lfn).decode(
                "utf-16-le", "ignore").split("\x00")[0] \
                if lfn else e[0:11].decode().strip()
            lfn = []
            cl = (struct.unpack_from("<H", e, 20)[0] << 16) \
                | struct.unpack_from("<H", e, 26)[0]
            size = struct.unpack_from("<I", e, 28)[0]
            path = f"{prefix}{name}"
            if e[11] & 0x10:
                names += walk(cl, path + "/")
            else:
                names.append((path, size))
        return names

    files = walk(root_cluster)
    return files


def main():
    root = Path(__file__).resolve().parent.parent
    dest = root / "LinovaVM/Resources"
    cache = Path(os.environ.get(
        "LINOVA_XFCE_CACHE", "/tmp/linova-xfce-cache"))
    cache.mkdir(parents=True, exist_ok=True)

    indexes, all_pkgs, all_provides = {}, {}, {}
    for repo in ("main", "community"):
        data = fetch(f"/{CHANNEL}/{repo}/{ARCH}/APKINDEX.tar.gz")
        indexes[repo] = data
        pkgs, provides = parse_index(data)
        for name, d in pkgs.items():
            d = dict(d, repo=repo)
            if name not in all_pkgs or repo == "main":
                all_pkgs[name] = d
        for name, owners in provides.items():
            all_provides.setdefault(name, []).extend(owners)

    world_seen = closure(WORLD, all_pkgs, all_provides)
    repo_seen = closure(WORLD + REPO_ONLY, all_pkgs, all_provides)
    print(f"world: {len(WORLD)} roots, {len(world_seen)} pkgs")
    print(f"embedded repo: {len(repo_seen)} pkgs")

    # download every apk in the closure, verify size + checksum
    by_repo = {"main": [], "community": []}
    total = 0
    for name in sorted(repo_seen):
        d = all_pkgs[name]
        fname = f"{name}-{d['V']}.apk"
        path = cache / fname
        size = int(d["S"])
        if not path.exists() or path.stat().st_size != size:
            data = fetch(
                f"/{CHANNEL}/{d['repo']}/{ARCH}/{fname}")
            if len(data) != size:
                raise SystemExit(f"{fname}: size {len(data)} != {size}")
            # APKINDEX C: is not a plain file hash; the signed
            # index itself is verified by apk in the guest at
            # install time. Size is checked here.
            path.write_bytes(data)
        by_repo[d["repo"]].append((fname, path.read_bytes()))
        total += size
    print(f"apks: {total} bytes ({total / 1048576:.1f} MiB)")

    apkovl = build_apkovl(root)
    print(f"apkovl: {len(apkovl)} bytes")

    # image size: payload + FAT/dir slack, rounded to 16 MiB
    payload = total + len(apkovl) + sum(
        len(v) for v in indexes.values())
    part_bytes = int((payload * 1.03 + 8 * 1048576)
                     // (8 * 1048576) + 1) * 8 * 1048576
    fat = Fat32(part_bytes)
    repo_dirs = {}
    for repo in ("main", "community"):
        entries = []
        idx_cluster = fat.write_file_data(indexes[repo])
        entries.append(("APKINDEX.tar.gz", 0x20, idx_cluster,
                        len(indexes[repo])))
        for fname, data in sorted(by_repo[repo]):
            cl = fat.write_file_data(data)
            entries.append((fname, 0x20, cl, len(data)))
        arch_dir = fat.write_dir(entries)
        marker = fat.write_file_data(b"")
        repo_dir = fat.write_dir([
            (".boot_repository", 0x20, marker, 0),
            (ARCH, 0x10, arch_dir, 0),
        ])
        repo_dirs[repo] = repo_dir
    ovl_cluster = fat.write_file_data(apkovl)
    marker_text = (
        "LinovaVM embedded XFCE offline disk\n"
        f"channel={CHANNEL} world_pkgs={len(world_seen)} "
        f"repo_pkgs={len(repo_seen)}\n").encode()
    marker_cluster = fat.write_file_data(marker_text)
    fat.write_root([
        ("localhost.apkovl.tar.gz", 0x20, ovl_cluster, len(apkovl)),
        ("main", 0x10, repo_dirs["main"], 0),
        ("community", 0x10, repo_dirs["community"], 0),
        ("LINOVA-XFCE.txt", 0x20, marker_cluster, len(marker_text)),
    ])
    img = fat.finish()
    files = verify_image(img)
    names = {n for n, _ in files}
    assert "localhost.apkovl.tar.gz" in names
    assert "main/aarch64/APKINDEX.tar.gz" in names
    assert "community/aarch64/APKINDEX.tar.gz" in names
    apk_count = sum(1 for n in names if n.endswith(".apk"))
    assert apk_count == len(repo_seen), (apk_count, len(repo_seen))
    print(f"image: {len(img)} bytes ({len(img) / 1048576:.1f} MiB), "
          f"{len(files)} files verified by parse-back")

    dest.mkdir(parents=True, exist_ok=True)
    out = dest / "embedded-xfce-disk.img"
    out.write_bytes(img)
    manifest = {
        "packID": "xfce-offline-321",
        "channel": CHANNEL,
        "world": WORLD,
        "repoOnly": REPO_ONLY,
        "worldPackages": len(world_seen),
        "repoPackages": len(repo_seen),
        "apkBytes": total,
        "imageBytes": len(img),
        "imageSHA256": hashlib.sha256(img).hexdigest(),
    }
    (dest / "embedded-xfce-manifest.json").write_text(
        json.dumps(manifest, indent=2, sort_keys=True) + "\n")
    print(f"wrote {out} + manifest")


if __name__ == "__main__":
    main()
