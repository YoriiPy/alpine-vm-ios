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
        // Diskless root is tmpfs capped ~50% RAM: XFCE
        // install ENOSPCs at TCI/ladder RAM without this.
        "mount -o remount,size=85% / 2>/dev/null; df -h /",
        // Community repo (XFCE lives there) + index.
        "CH=edge; case $(cat /etc/alpine-release) in *_alpha*|*_beta*|*_rc*) ;; *) CH=v$(cut -d. -f1,2 /etc/alpine-release);; esac; grep -q community /etc/apk/repositories || echo https://dl-cdn.alpinelinux.org/alpine/$CH/community >> /etc/apk/repositories",
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"update",
        "i=0; until apk update; do i=$((i+1)); [ $i -ge 6 ] && { echo APK\"\"_UPDATE_FAILED; break; }; echo \"нет сети, повтор apk update через 20 с\"; sleep 20; done",
        // Full module set from modloop (/dev/vdb squashfs).
        // Simulation-verified: without /lib/modules -> modloop link,
        // modprobe fails in the diskless root (no module tree).
        "mkdir -p /media/modloop && mount -t squashfs -o ro /dev/vdb /media/modloop 2>/dev/null; ln -sfn /media/modloop/modules /lib/modules; ls /media/modloop/modules",
        // Data partition on /dev/vda (FAT) if not present yet.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"disktools",
        "apk add dosfstools e2fsprogs util-linux",
        "lsblk /dev/vda",
        // mkfs only on a just-created or provably blank
        // partition: the old `blkid | grep vfat || mkfs`
        // reformatted the data partition whenever blkid
        // failed transiently on an existing volume.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"disk",
        "if [ ! -b /dev/vda1 ]; then echo -e 'o\\nn\\np\\n1\\n\\n\\nw' | fdisk /dev/vda; mdev -s; mkfs.vfat -n ALPINE /dev/vda1; elif [ -z \"$(blkid -o value -s TYPE /dev/vda1 2>/dev/null)\" ]; then mkfs.vfat -n ALPINE /dev/vda1; elif ! blkid /dev/vda1 | grep -qi vfat; then echo 'ОШИБКА: /dev/vda1 не FAT, не форматирую'; fi",
        // sync+mdev+retry: simulation showed mount right after
        // mkfs.vfat can fail with Invalid argument until the
        // partition device settles.
        "sync; mdev -s; sleep 1; mkdir -p /media/vda1; mount /dev/vda1 /media/vda1 || { sleep 2; mdev -s; mount /dev/vda1 /media/vda1; }",
        // apk cache + overlay persistence on the data partition.
        "mountpoint -q /media/vda1 && setup-apkcache /media/vda1/cache || echo 'ОШИБКА: /media/vda1 не смонтирован, данные не сохранятся'",
        // Graphical desktop + login manager + dbus.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"desktop",
        "i=0; until apk add xfce4 xfce4-terminal lightdm-gtk-greeter dbus elogind polkit-elogind xorg-server xf86-input-libinput xf86-video-modesetting eudev mesa-dri-gallium font-dejavu; do i=$((i+1)); [ $i -ge 4 ] && break; echo \"повтор установки XFCE через 20 с\"; sleep 20; apk update; done",
        "command -v lightdm >/dev/null && echo XFCE\"\"_INSTALLED || echo XFCE\"\"_MISSING",
        "rc-update add udev sysinit; rc-update add udev-trigger sysinit; rc-update add udev-settle sysinit",
        "rc-update add dbus default",
        "rc-update add elogind default",
        "rc-update add lightdm default",
        // A normal user for the graphical login (root GUI login is
        // blocked by LightDM by default).
        "adduser -D -s /bin/sh gasan 2>/dev/null; echo 'gasan:alpine' | chpasswd; addgroup gasan wheel; addgroup gasan video; addgroup gasan input; addgroup gasan audio",
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"extras",
        "apk add doas && echo 'permit persist :wheel' > /etc/doas.conf",
        // Guest sound minimum: ALSA userland for virtio-sound
        // (snd_virtio module ships in modloop). alsa-utils gives
        // aplay/speaker-test; PipeWire comes with the media
        // preset for desktop apps. No daemon needed for ALSA.
        "apk add alsa-utils alsa-lib",
        "modprobe snd_virtio 2>/dev/null; ls /dev/snd 2>/dev/null; true",
        // SSH for file transfer from the phone/PC.
        "apk add openssh && rc-update add sshd default",
        // QGA over virtio-serial: guest-shutdown/fsfreeze/set-time/file API instead of serial-shell hacks. Best-effort.
        "apk add qemu-guest-agent 2>/dev/null; modprobe virtio_console 2>/dev/null; rc-update add qemu-guest-agent default 2>/dev/null; true",
        // ACPI power button: Engine.stop() sends QMP
        // system_powerdown. Simulation showed the Alpine virt
        // kernel has ACPI disabled and acpid crashes, so this is
        // best-effort only; VMController falls back to QMP quit
        // after 15 s (SIMULATION.md).
        "mkdir -p /home/gasan/Inbox && chown gasan:gasan /home/gasan/Inbox; modprobe virtio_rng 2>/dev/null; true",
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

        // --- Phone-native XFCE: the guest must feel like a phone
        // system, not a desktop shrunk onto glass. Big fonts and
        // DPI so text is readable at arm's length, 32px cursor,
        // one workspace (no swiping into empty desktops), large
        // desktop/file icons, finger-sized terminal font.
        "mkdir -p /home/gasan/.config/gtk-3.0 /home/gasan/.config/xfce4/terminal /home/gasan/.config/autostart",
        "printf '%s' '<?xml version=\"1.0\" encoding=\"UTF-8\"?><channel name=\"xsettings\" version=\"1.0\"><property name=\"Gtk\" type=\"empty\"><property name=\"FontName\" type=\"string\" value=\"Sans 12\"/><property name=\"MonospaceFontName\" type=\"string\" value=\"Monospace 12\"/><property name=\"CursorThemeSize\" type=\"int\" value=\"32\"/><property name=\"DoubleClickTime\" type=\"int\" value=\"500\"/></property><property name=\"Xft\" type=\"empty\"><property name=\"DPI\" type=\"int\" value=\"144\"/><property name=\"Antialias\" type=\"int\" value=\"1\"/></property><property name=\"Net\" type=\"empty\"><property name=\"DoubleClickTime\" type=\"int\" value=\"500\"/></property></channel>' > /home/gasan/.config/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml",
        "printf '%s' '<?xml version=\"1.0\" encoding=\"UTF-8\"?><channel name=\"xfwm4\" version=\"1.0\"><property name=\"general\" type=\"empty\"><property name=\"use_compositing\" type=\"bool\" value=\"false\"/><property name=\"workspace_count\" type=\"int\" value=\"1\"/><property name=\"title_font\" type=\"string\" value=\"Sans Bold 12\"/><property name=\"snap_to_border\" type=\"bool\" value=\"true\"/><property name=\"snap_to_windows\" type=\"bool\" value=\"true\"/><property name=\"double_click_action\" type=\"string\" value=\"maximize\"/></property></channel>' > /home/gasan/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml",
        "printf '%s' '<?xml version=\"1.0\" encoding=\"UTF-8\"?><channel name=\"xfce4-desktop\" version=\"1.0\"><property name=\"desktop-icons\" type=\"empty\"><property name=\"icon-size\" type=\"uint\" value=\"56\"/><property name=\"font-size\" type=\"double\" value=\"12.000000\"/></property></channel>' > /home/gasan/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml",
        "printf '[Settings]\ngtk-font-name=Sans 12\ngtk-cursor-theme-size=32\ngtk-double-click-time=500\n' > /home/gasan/.config/gtk-3.0/settings.ini",
        "printf '[Configuration]\nFontName=Monospace 14\nMiscMenubarDefault=FALSE\nScrollingLines=2000\n' > /home/gasan/.config/xfce4/terminal/terminalrc",
        // Panel size via xfconf-query at login (needs the session
        // bus; writing panel XML by hand would drop the plugins).
        // 52px panel + 40px icons = finger targets like a phone
        // dock. Failures are ignored: defaults still work.
        "printf '[Desktop Entry]\nType=Application\nName=LinovaVM Phone\nExec=sh -c \"sleep 2; xfconf-query -c xfce4-panel -p /panels/panel-1/size -s 52 2>/dev/null; xfconf-query -c xfce4-panel -p /panels/panel-1/icon-size -s 40 2>/dev/null; xfconf-query -c xfce4-panel -p /panels/panel-1/length -s 100 2>/dev/null; xfconf-query -c xfce4-panel -p /panels/panel-1/autohide-behavior -s 0 2>/dev/null; true\"\nX-GNOME-Autostart-enabled=true\n' > /home/gasan/.config/autostart/linovavm-phone.desktop",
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
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"save",
        "lbu include /root",
        // /home is not in the default apkovl (only /etc + apk
        // world): without this the XFCE config above and the
        // user's files vanish on reboot.
        "lbu include /home/gasan",
        "mkdir -p /etc/local.d && printf '#!/bin/sh\\nmkdir -p /media/modloop\\nmount -t squashfs -o ro /dev/vdb /media/modloop 2>/dev/null\\nln -sfn /media/modloop/modules /lib/modules\\nmodprobe snd_virtio 2>/dev/null\\nmodprobe evdev 2>/dev/null\\nmodprobe virtio_console 2>/dev/null\\nmodprobe virtio_balloon 2>/dev/null\\n' > /etc/local.d/linovavm.start && chmod +x /etc/local.d/linovavm.start && rc-update add local default",
        "grep -q '^ttyAMA0' /etc/inittab || echo 'ttyAMA0::respawn:/bin/login -f root' >> /etc/inittab",
        "mountpoint -q /media/vda1 && LBU_BACKUPDIR=/media/vda1 lbu commit -d || { echo 'ОШИБКА: lbu commit пропущен, /media/vda1 не смонтирован'; echo LBU\"\"_FAILED; }",
        "echo '=== Setup done. Starting LightDM now; after reboot it starts by itself. Login: gasan / alpine ==='",
        // SETUP_DONE must mean the XFCE session is actually
        // up, not just LightDM's pid: the host arms the
        // desktop-frame proof on this marker and immediately
        // requests a full VNC refresh, so a marker printed
        // while Xorg/autologin are still starting "proves"
        // the fbcon console as the XFCE desktop. Poll for
        // xfwm4 (session WM = scanout switched, desktop
        // painting) up to ~60 s for slow TCI; LightDM alive
        // without a session is its own honest marker.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"session",
        "modprobe evdev 2>/dev/null; rc-service udev start 2>/dev/null; rc-service udev-trigger start 2>/dev/null; rc-service zram-init start; rc-service dbus start; rc-service elogind start; rc-service sshd start; rc-service lightdm start; i=0; while [ $i -lt 30 ]; do pidof xfwm4 >/dev/null && break; sleep 2; i=$((i+1)); done; if pidof xfwm4 >/dev/null; then echo SETUP\"\"_DONE; elif pidof lightdm >/dev/null; then echo SETUP\"\"_FAILED_SESSION; else echo SETUP\"\"_FAILED_LIGHTDM; fi",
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

extension SetupScript {
    /// Phone-native XFCE profile for already-installed guests
    /// (quick menu button). Same lines as first setup; takes
    /// full effect at next login, panel size applies live via
    /// the autostart xfconf-query on next boot.
    static var phoneProfileLines: [String] {
        lines.filter { $0.contains("xsettings.xml")
            || $0.contains("xfwm4.xml")
            || $0.contains("xfce4-desktop.xml")
            || $0.contains("gtk-3.0/settings.ini")
            || $0.contains("terminalrc")
            || $0.contains("linovavm-phone.desktop")
            || $0.contains("mkdir -p /home/gasan/.config/gtk-3.0") }
            + ["chown -R gasan:gasan /home/gasan/.config",
               // Postcondition, not hope: without the gasan
               // user (first setup unfinished) every printf
               // above fails and the old line still claimed
               // «применён». Split echo args keep the echoed
               // command from reading as the verdict.
               "if [ -f /home/gasan/.config/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml ] && [ -f /home/gasan/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml ]; then echo 'Телефонный режим XFCE' 'применён, полностью — после перезахода в Linux'; else echo 'Телефонный режим XFCE НЕ' 'применён: файлов настроек нет, первая установка завершена?'; fi"]
    }
}
