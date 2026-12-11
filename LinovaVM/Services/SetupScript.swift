import Foundation

/// First-boot setup, sent line by line over the serial console.
///
/// Why this shape: Alpine netboot is a *diskless* system — root is
/// tmpfs, everything vanishes on reboot unless persisted the Alpine
/// way. The supported persistence scheme is:
///   1. a data partition the initramfs can read on the next boot
///      (FAT: vfat module is in the initramfs, ext4 is not),
///   2. apk cache on that partition (setup-apkcache),
///   3. apkovl overlay with /etc + world file (lbu commit), which
///      nlplug-findfs finds automatically on every boot.
/// After this script and a reboot, XFCE/LightDM come up by themselves
/// and installed packages are restored from cache without network.
///
/// The script is idempotent-ish: re-running it reuses the partition
/// and reinstalls packages from cache.
enum SetupScript {
    static let lines: [String] = [
        // Community repo (XFCE lives there) + index.
        "grep -q community /etc/apk/repositories || echo https://dl-cdn.alpinelinux.org/alpine/v3.21/community >> /etc/apk/repositories",
        "apk update",
        // Full module set from modloop (/dev/vdb squashfs).
        // Simulation-verified: without /lib/modules -> modloop link,
        // modprobe fails in the diskless root (no module tree).
        "mkdir -p /media/modloop && mount -t squashfs -o ro /dev/vdb /media/modloop 2>/dev/null; ln -sfn /media/modloop/modules /lib/modules; ls /media/modloop/modules",
        // Data partition on /dev/vda (FAT) if not present yet.
        "apk add dosfstools e2fsprogs util-linux",
        "lsblk /dev/vda",
        "if [ ! -b /dev/vda1 ]; then echo -e 'o\\nn\\np\\n1\\n\\n\\nw' | fdisk /dev/vda; mdev -s; mkfs.vfat -n ALPINE /dev/vda1; fi",
        // sync+mdev+retry: simulation showed mount right after
        // mkfs.vfat can fail with Invalid argument until the
        // partition device settles.
        "sync; mdev -s; sleep 1; mkdir -p /media/vda1; mount /dev/vda1 /media/vda1 || { sleep 2; mdev -s; mount /dev/vda1 /media/vda1; }",
        // apk cache + overlay persistence on the data partition.
        "mountpoint -q /media/vda1 && setup-apkcache /media/vda1/cache || echo 'ОШИБКА: /media/vda1 не смонтирован, данные не сохранятся'",
        // Graphical desktop + login manager + dbus.
        "apk add xfce4 xfce4-terminal lightdm-gtk-greeter dbus elogind polkit-elogind xorg-server xf86-input-libinput mesa-dri-gallium",
        "rc-update add dbus default",
        "rc-update add elogind default",
        "rc-update add lightdm default",
        // A normal user for the graphical login (root GUI login is
        // blocked by LightDM by default).
        "adduser -D -s /bin/sh gasan 2>/dev/null; echo 'gasan:alpine' | chpasswd; addgroup gasan wheel; addgroup gasan video; addgroup gasan input; addgroup gasan audio",
        "apk add doas && echo 'permit persist :wheel' > /etc/doas.conf",
        // Guest sound minimum: ALSA userland for virtio-sound
        // (snd_virtio module ships in modloop). alsa-utils gives
        // aplay/speaker-test; PipeWire comes with the media
        // preset for desktop apps. No daemon needed for ALSA.
        "apk add alsa-utils alsa-lib",
        "modprobe snd_virtio 2>/dev/null; ls /dev/snd 2>/dev/null; true",
        // SSH for file transfer from the phone/PC.
        "apk add openssh && rc-update add sshd default",
        // ACPI power button: Engine.stop() sends QMP
        // system_powerdown. Simulation showed the Alpine virt
        // kernel has ACPI disabled and acpid crashes, so this is
        // best-effort only; VMController falls back to QMP quit
        // after 15 s (SIMULATION.md).
        "apk add acpid && rc-update add acpid default",
        // --- Guest tuning: less background work = less code for
        // the JIT to translate and fewer wakeups burning battery.
        // zram: compressed RAM swap. Diskless root is tmpfs, so
        // without swap an XFCE memory spike is an OOM kill; zram
        // trades a little CPU for a lot of headroom.
        "apk add zram-init && rc-update add zram-init default",
        "printf 'num_devices=1\\ntype0=swap\\nsize0=256\\n' > /etc/conf.d/zram-init",
        // sysctl: prefer keeping tmpfs/cache over swapping to zram,
        // batch dirty writeback to the FAT partition, quieter logs.
        "rm -f /etc/sysctl.d/99-alpine-vm.conf; printf 'vm.swappiness=10\\nvm.dirty_ratio=20\\nvm.dirty_background_ratio=5\\nvm.dirty_expire_centisecs=3000\\nvm.dirty_writeback_centisecs=1500\\nvm.vfs_cache_pressure=50\\nvm.compaction_proactiveness=0\\nkernel.printk=3 4 1 3\\nkernel.watchdog=0\\nkernel.nmi_watchdog=0\\nkernel.timer_migration=1\\n' > /etc/sysctl.d/99-linovavm.conf",
        "sysctl -p /etc/sysctl.d/99-linovavm.conf",
        // XFCE without compositing/animations: every composited
        // frame is guest CPU + VNC pixels. Plain window dragging
        // is dramatically cheaper under TCG.
        "mkdir -p /home/gasan/.config/xfce4/xfconf/xfce-perchannel-xml",
        "printf '%s' '<?xml version=\"1.0\" encoding=\"UTF-8\"?><channel name=\"xfwm4\" version=\"1.0\"><property name=\"general\" type=\"empty\"><property name=\"use_compositing\" type=\"bool\" value=\"false\"/></property></channel>' > /home/gasan/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml",
        "chown -R gasan:gasan /home/gasan/.config",
        // Graphics env: no vsync blocking in Mesa (the VNC frame
        // pacing already limits presentation; a guest-side vblank
        // wait only adds input latency), software rasterizer
        // pinned so nothing probes for absent GPU paths.
        "printf 'export vblank_mode=0\\nexport LIBGL_ALWAYS_SOFTWARE=1\\n' > /etc/profile.d/99-graphics.sh",
        // No periodic cron wakeups heating the phone for logrotate.
        "rc-update del crond default 2>/dev/null; rc-service crond stop 2>/dev/null; true",
        // No screensaver/power-manager idle loops in a VM.
        "apk del xfce4-screensaver xfce4-power-manager 2>/dev/null; true",
        // LightDM autologin: one less password screen to render
        // and type on a phone keyboard.
        "mkdir -p /etc/lightdm/lightdm.conf.d && printf '[Seat:*]\\nautologin-user=gasan\\nautologin-user-timeout=0\\n' > /etc/lightdm/lightdm.conf.d/99-autologin.conf",
        // Save everything into the apkovl overlay on /dev/vda1.
        "lbu include /root",
        // /home is not in the default apkovl (only /etc + apk
        // world): without this the XFCE config above and the
        // user's files vanish on reboot.
        "lbu include /home/gasan",
        "mkdir -p /etc/local.d && printf '#!/bin/sh\\nmkdir -p /media/modloop\\nmount -t squashfs -o ro /dev/vdb /media/modloop 2>/dev/null\\nln -sfn /media/modloop/modules /lib/modules\\nmodprobe snd_virtio 2>/dev/null\\nmodprobe evdev 2>/dev/null\\n' > /etc/local.d/linovavm.start && chmod +x /etc/local.d/linovavm.start && rc-update add local default",
        "grep -q '^ttyAMA0' /etc/inittab || echo 'ttyAMA0::respawn:/bin/login -f root' >> /etc/inittab",
        "mountpoint -q /media/vda1 && LBU_BACKUPDIR=/media/vda1 lbu commit -d || echo 'ОШИБКА: lbu commit пропущен, /media/vda1 не смонтирован'",
        "echo '=== Setup done. Starting LightDM now; after reboot it starts by itself. Login: gasan / alpine ==='",
        "rc-service zram-init start; rc-service dbus start; rc-service elogind start; rc-service sshd start; rc-service acpid start; rc-service lightdm start",
    ]
}


extension SetupScript {
    /// Post-setup JIT warm-up, sent only when JIT memory is actually
    /// available (without JIT it would just burn heat interpreting).
    /// Executes the desktop's main binaries once at idle priority so
    /// TCG has their hot paths translated before the first tap.
    /// TBs cannot persist between launches, so this runs per boot
    /// after first setup / preset installs, never as a busy loop.
    static let warmupLine =
        "(sleep 3; nice -n 19 sh -c 'ls /usr/bin >/dev/null; ps aux >/dev/null; apk info >/dev/null; xfce4-terminal --version; xfwm4 --version; thunar --version; lightdm --version' >/dev/null 2>&1 &)"
}
