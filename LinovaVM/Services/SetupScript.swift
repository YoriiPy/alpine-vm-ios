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
        // 1.5.89 GUI download hardening. Helpers are written
        // as three small heredocs (each chunk <2.6 KB, the
        // chunker never splits a heredoc) and sourced once.
        // Every apk step below goes through mirror rotation,
        // a hard timeout and backoff: a dead mirror or DNS
        // can no longer hang the desktop install in silence.
        "cat > /tmp/linova-setup-lib.sh <<'LINOVA_EOF'",
        "LINOVA_CH=edge; case $(cat /etc/alpine-release) in *_alpha*|*_beta*|*_rc*) ;; *) LINOVA_CH=v$(cut -d. -f1,2 /etc/alpine-release);; esac",
        "LINOVA_MIRRORS='https://dl-cdn.alpinelinux.org/alpine https://mirror.yandex.ru/mirrors/alpine https://mirrors.edge.kernel.org/alpine https://mirror.init7.net/alpine https://ftp.halifax.rwth-aachen.de/alpine https://mirror.leaseweb.com/alpine https://mirrors.tuna.tsinghua.edu.cn/alpine https://mirrors.aliyun.com/alpine https://mirror.csclub.uwaterloo.ca/alpine https://mirrors.gigenet.com/alpinelinux https://alpine.mirror.wearetriple.com https://mirror.rise.ph/alpine'",
        // 1.5.91 embedded offline repo first: /dev/vdc1 is
        // the baked-in XFCE disk (read-only), /dev/vda1 the
        // seeded data disk. Local paths stay at the top of
        // repositories so apk never needs the network for
        // the desktop/classic/backend sets; mirrors are
        // only a fallback for anything not embedded.
        "linova_local_repos() { mkdir -p /media/vdc1 /media/vda1; mount -o ro /dev/vdc1 /media/vdc1 2>/dev/null; mount /dev/vda1 /media/vda1 2>/dev/null; for d in /media/vda1 /media/vdc1; do [ -f $d/main/aarch64/APKINDEX.tar.gz ] && printf '%s\\n' $d/main $d/community; done; }",
        "linova_mirror() { { linova_local_repos; printf '%s\\n' \"$1/$LINOVA_CH/main\" \"$1/$LINOVA_CH/community\"; } > /etc/apk/repositories; echo \"зеркало Alpine: $1 (встроенный репозиторий первым)\"; }",
        "linova_stage() { echo \"$1\" > /tmp/linova-stage; }",
        "linova_net() {",
        "  IF=$(ip route 2>/dev/null | awk '/default/{print $5; exit}'); [ -z \"$IF\" ] && IF=eth0",
        "  ip link set \"$IF\" up 2>/dev/null",
        "  if ! ip addr show \"$IF\" 2>/dev/null | grep -q 'inet '; then echo 'нет IP, повторяю DHCP'; timeout 20 udhcpc -i \"$IF\" -n -q 2>/dev/null || timeout 20 udhcpc -i \"$IF\" -n -q 2>/dev/null; fi",
        "  ip addr show \"$IF\" 2>/dev/null | grep 'inet ' || echo 'ВНИМАНИЕ: IP гостя не получен'",
        "  if ! timeout 10 nslookup dl-cdn.alpinelinux.org >/dev/null 2>&1; then echo 'DNS не отвечает, добавляю публичный DNS'; printf 'nameserver 1.1.1.1\\nnameserver 8.8.8.8\\n' >> /etc/resolv.conf; fi",
        "  timeout 10 nslookup dl-cdn.alpinelinux.org >/dev/null 2>&1 && echo LINOVA_NET_\"\"OK || echo LINOVA_NET_\"\"DNS_FAIL",
        "}",
        "LINOVA_EOF",
        "cat >> /tmp/linova-setup-lib.sh <<'LINOVA_EOF'",
        "linova_apk_update() {",
        "  n=0; for m in $LINOVA_MIRRORS; do n=$((n+1)); linova_mirror \"$m\"; echo \"apk update: попытка $n, зеркало $m\"; if timeout 90 apk update; then echo APK_\"\"UPDATE_OK; return 0; fi; echo \"зеркало не ответило, следующее через $((n*5)) с\"; sleep $((n*5)); done",
        "  echo APK\"\"_UPDATE_FAILED; return 1",
        "}",
        "linova_apk_add() {",
        "  label=$1; shift; n=0",
        "  while [ $n -lt 6 ]; do n=$((n+1)); echo \"установка $label: попытка $n из 6\"; if timeout 900 apk add \"$@\"; then echo \"готово: $label\"; return 0; fi; echo \"сбой $label, смена зеркала и повтор через $((n*10)) с\"; sleep $((n*10)); linova_apk_update || true; done",
        "  echo \"НЕ УСТАНОВИЛОСЬ: $label\"; return 1",
        "}",
        "LINOVA_EOF",
        ". /tmp/linova-setup-lib.sh; linova_stage network; echo LINOVA_STAGE_\"\"network; linova_net",
        // Heartbeat: guest proves it is alive every 20 s with
        // the current stage, so host silence means a wedged
        // console, not a slow apk. Killed before SETUP_DONE.
        "kill $(cat /tmp/linova-hb.pid 2>/dev/null) 2>/dev/null; (while :; do echo LINOVA_HEARTBEAT_$(cat /tmp/linova-stage 2>/dev/null || echo start); sleep 20; done) & echo $! > /tmp/linova-hb.pid",
        // Community repo (XFCE lives there) + index.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"update; linova_stage update",
        "linova_apk_update || { linova_net; linova_apk_update; }",
        // Full module set from modloop (/dev/vdb squashfs).
        // Simulation-verified: without /lib/modules -> modloop link,
        // modprobe fails in the diskless root (no module tree).
        "mkdir -p /media/modloop && mount -t squashfs -o ro /dev/vdb /media/modloop 2>/dev/null; ln -sfn /media/modloop/modules /lib/modules; ls /media/modloop/modules",
        // Data partition on /dev/vda (FAT) if not present yet.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"disktools; linova_stage disktools",
        "linova_apk_add disktools dosfstools e2fsprogs util-linux",
        "lsblk /dev/vda",
        // mkfs only on a just-created or provably blank
        // partition: the old `blkid | grep vfat || mkfs`
        // reformatted the data partition whenever blkid
        // failed transiently on an existing volume.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"disk; linova_stage disk",
        "if [ ! -b /dev/vda1 ]; then echo -e 'o\\nn\\np\\n1\\n\\n\\nw' | fdisk /dev/vda; mdev -s; mkfs.vfat -n ALPINE /dev/vda1; elif [ -z \"$(blkid -o value -s TYPE /dev/vda1 2>/dev/null)\" ]; then mkfs.vfat -n ALPINE /dev/vda1; elif ! blkid /dev/vda1 | grep -qi vfat; then echo 'ОШИБКА: /dev/vda1 не FAT, не форматирую'; fi",
        // sync+mdev+retry: simulation showed mount right after
        // mkfs.vfat can fail with Invalid argument until the
        // partition device settles.
        "sync; mdev -s; sleep 1; mkdir -p /media/vda1; mount /dev/vda1 /media/vda1 || { sleep 2; mdev -s; mount /dev/vda1 /media/vda1; }",
        // apk cache + overlay persistence on the data partition.
        "i=0; until mountpoint -q /media/vda1 && setup-apkcache /media/vda1/cache; do i=$((i+1)); [ $i -ge 3 ] && { echo 'ОШИБКА: /media/vda1 не смонтирован, данные не сохранятся'; break; }; sleep 2; mdev -s; mount /dev/vda1 /media/vda1 2>/dev/null; done",
        // Graphical desktop + login manager + dbus.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"desktop; linova_stage desktop",
        // Minimal XFCE set, same roots as the embedded
        // offline disk world (scripts/embedded_xfce.py):
        // the xfce4 meta drags tumbler->webkit2gtk (39 MiB)
        // plus screensaver/power-manager deleted below.
        "linova_apk_add xfce xfwm4 xfce4-panel xfce4-session xfce4-settings xfdesktop thunar xfce4-terminal xfce4-appfinder xfconf lightdm-gtk-greeter dbus elogind polkit-elogind xorg-server xf86-input-libinput xf86-video-modesetting eudev mesa-dri-gallium font-dejavu adwaita-icon-theme hicolor-icon-theme",
        "apk info -e xfwm4 lightdm xorg-server dbus >/dev/null 2>&1 || linova_apk_add xfce-repair xfwm4 xfce4-session lightdm xorg-server xfwm4 dbus elogind",
        "command -v lightdm >/dev/null && command -v xfwm4 >/dev/null && apk info -e xfwm4 xorg-server >/dev/null 2>&1 && echo XFCE\"\"_INSTALLED || echo XFCE\"\"_MISSING",
        "rc-update add udev sysinit; rc-update add udev-trigger sysinit; rc-update add udev-settle sysinit",
        "rc-update add dbus default",
        "rc-update add elogind default",
        "rc-update add lightdm default",
        // A normal user for the graphical login (root GUI login is
        // blocked by LightDM by default).
        "adduser -D -s /bin/sh gasan 2>/dev/null; echo 'gasan:alpine' | chpasswd; addgroup gasan wheel; addgroup gasan video; addgroup gasan input; addgroup gasan audio",
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"extras; linova_stage extras",
        "linova_apk_add doas doas && echo 'permit persist :wheel' > /etc/doas.conf",
        // Guest sound minimum: ALSA userland for virtio-sound
        // (snd_virtio module ships in modloop). alsa-utils gives
        // aplay/speaker-test; PipeWire comes with the media
        // preset for desktop apps. No daemon needed for ALSA.
        "linova_apk_add sound alsa-utils alsa-lib",
        "modprobe snd_virtio 2>/dev/null; ls /dev/snd 2>/dev/null; true",
        // SSH for file transfer from the phone/PC.
        "linova_apk_add ssh openssh && rc-update add sshd default",
        // QGA over virtio-serial: guest-shutdown/fsfreeze/set-time/file API instead of serial-shell hacks. Best-effort.
        "linova_apk_add qga qemu-guest-agent 2>/dev/null; modprobe virtio_console 2>/dev/null; rc-update add qemu-guest-agent default 2>/dev/null; true",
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
        "linova_apk_add zram zram-init && rc-update add zram-init default",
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
        // Ubuntu habits -> Alpine wrappers + classic set.
        "echo LINOVA_STAGE_\"\"ubuntu; linova_stage ubuntu",
        "linova_apk_add classic git openssh python3 py3-pip curl wget bash nano htop ca-certificates coreutils util-linux procps psmisc file less unzip zip jq tree tmux screen rsync iproute2 iputils bind-tools net-tools socat",
        "linova_apk_add backend nodejs npm build-base sudo dcron mandoc man-pages nmap tcpdump iperf3 openssh-client sqlite nginx redis memcached supervisor py3-virtualenv 2>/dev/null; true",
        "mkdir -p /usr/local/bin /usr/local/lib/linova",
        "cat > /usr/local/bin/linova-ubuntu-compat <<'LINOVA_EOF'",
        "#!/bin/sh",
        "# LinovaVM Ubuntu habits -> Alpine. Honest: Alpine under the hood.",
        "map_pkg() {",
        "  case \"$1\" in",
        "    ssh|openssh-server|openssh-client) echo openssh;;",
        "    python3-pip|pip|pip3) echo py3-pip;;",
        "    build-essential) echo build-base;;",
        "    libssl-dev) echo openssl-dev;;",
        "    python3-dev) echo python3-dev;;",
        "    default-jdk|default-jre) echo openjdk17;;",
        "    docker.io) echo docker;;",
        "    mysql-server|mysql-client) echo mariadb;;",
        "    redis-server) echo redis;;",
        "    apache2) echo apache2;;",
        "    php) echo php83;;",
        "    libpng-dev) echo libpng-dev;;",
        "    libjpeg-dev) echo libjpeg-turbo-dev;;",
        "    zlib1g-dev) echo zlib-dev;;",
        "    libcurl4-openssl-dev) echo curl-dev;;",
        "    netcat|netcat-openbsd) echo netcat-openbsd;;",
        "    dnsutils) echo bind-tools;;",
        "    iputils-ping) echo iputils;;",
        "    iproute2) echo iproute2;;",
        "    software-properties-common) echo \"\";;",
        "    apt-transport-https|ca-certificates) echo ca-certificates;;",
        "    gnupg|gnupg2) echo gnupg;;",
        "    python3-venv) echo py3-virtualenv;;",
        "    golang|golang-go) echo go;;",
        "    rustc) echo rust;;",
        "    cargo) echo cargo;;",
        "    openjdk-17-jdk|openjdk-17-jre) echo openjdk17;;",
        "    openjdk-21-jdk|openjdk-21-jre) echo openjdk21;;",
        "    docker-compose-plugin) echo docker-compose;;",
        "    postgresql-client) echo postgresql-client;;",
        "    mongodb|mongodb-org) echo mongodb;;",
        "    rabbitmq-server) echo rabbitmq-server;;",
        "    elasticsearch) echo elasticsearch;;",
        "LINOVA_EOF",
        "cat >> /usr/local/bin/linova-ubuntu-compat <<'LINOVA_EOF'",
        "    php-cli|php-fpm) echo php83;;",
        "    composer) echo composer;;",
        "    certbot) echo certbot;;",
        "    fail2ban) echo fail2ban;;",
        "    supervisor) echo supervisor;;",
        "    memcached) echo memcached;;",
        "    sqlite3) echo sqlite;;",
        "    cron) echo dcron;;",
        "    *) echo \"$1\";;",
        "  esac",
        "}",
        "map_all() { for p in \"$@\"; do m=$(map_pkg \"$p\"); [ -n \"$m\" ] && printf '%s\\n' \"$m\"; done; }",
        "svc() { case \"$1\" in ssh) echo sshd;; cron) echo crond;; mysql) echo mariadb;; redis-server) echo redis;; apache2) echo apache2;; docker) echo docker;; postgresql) echo postgresql;; *) echo \"$1\";; esac; }",
        "cmd=$(basename \"$0\")",
        "case \"$cmd\" in",
        "  apk)",
        "    sub=\"$1\"; shift 2>/dev/null || true",
        "    case \"$sub\" in",
        "      add|del)",
        "        args=\"\"; for a in \"$@\"; do case \"$a\" in -*) args=\"$args $a\";; *) m=$(map_pkg \"$a\"); [ -n \"$m\" ] && args=\"$args $m\";; esac; done",
        "        exec /sbin/apk \"$sub\" $args;;",
        "      *) exec /sbin/apk \"$sub\" \"$@\";;",
        "    esac;;",
        "  apt|apt-get)",
        "    sub=\"$1\"; shift 2>/dev/null || true",
        "    pkgs=\"\"; for a in \"$@\"; do case \"$a\" in -*) ;; *) m=$(map_pkg \"$a\"); [ -n \"$m\" ] && pkgs=\"$pkgs $m\";; esac; done",
        "    case \"$sub\" in",
        "      update) exec /sbin/apk update;;",
        "      upgrade|dist-upgrade|full-upgrade) /sbin/apk update && exec /sbin/apk upgrade;;",
        "      install) exec /sbin/apk add $pkgs;;",
        "      remove|purge) exec /sbin/apk del $pkgs;;",
        "      search) exec /sbin/apk search $pkgs;;",
        "      show) exec /sbin/apk info $pkgs;;",
        "      list) exec /sbin/apk info;;",
        "      autoremove|clean|autoclean) echo \"Alpine: чистка не нужна, apk сам держит порядок\";;",
        "      *) echo \"apt $sub -> Alpine: используй apk (update/add/del/search)\"; exit 1;;",
        "    esac;;",
        "  dpkg)",
        "LINOVA_EOF",
        "cat >> /usr/local/bin/linova-ubuntu-compat <<'LINOVA_EOF'",
        "    case \"$1\" in",
        "      -l|--list) exec /sbin/apk info;;",
        "      -i) echo \".deb в Alpine не ставится: sudo apt install <пакет> переведёт сам\"; exit 1;;",
        "      *) echo \"dpkg -> apk info / apk add\"; exit 1;;",
        "    esac;;",
        "  snap)",
        "    sub=\"$1\"; shift 2>/dev/null || true",
        "    case \"$sub\" in",
        "      install) exec /sbin/apk add $(map_all \"$@\");;",
        "      remove) exec /sbin/apk del $(map_all \"$@\");;",
        "      list) exec /sbin/apk info;;",
        "      *) echo \"snap -> apk\"; exit 1;;",
        "    esac;;",
        "  systemctl)",
        "    sub=\"$1\"; shift 2>/dev/null || true",
        "    s=$(svc \"$1\")",
        "    case \"$sub\" in",
        "      start|stop|restart|status) exec rc-service \"$s\" \"$sub\";;",
        "      enable) exec rc-update add \"$s\" default;;",
        "      disable) exec rc-update del \"$s\" default;;",
        "      is-active) rc-service \"$s\" status >/dev/null 2>&1 && echo active || echo inactive;;",
        "      daemon-reload) echo \"OpenRC: перезагрузка демона не нужна\";;",
        "      *) echo \"systemctl $sub -> rc-service/rc-update\"; exit 1;;",
        "    esac;;",
        "  service) exec rc-service \"$(svc \"$1\")\" \"$2\";;",
        "  journalctl) logread 2>/dev/null || tail -n 100 /var/log/messages 2>/dev/null || echo \"журнал пуст\";;",
        "  ufw)",
        "    case \"$1\" in",
        "      status) iptables -L -n 2>/dev/null || echo \"ufw: iptables недоступен в госте\";;",
        "      allow|deny|enable|disable) echo \"ufw -> iptables вручную; гость за NAT, снаружи закрыт\";;",
        "      *) echo \"ufw -> iptables\";;",
        "    esac;;",
        "  sudo)",
        "    [ $# -eq 0 ] && { echo \"usage: sudo <команда>\"; exit 1; }",
        "    if [ \"$(id -u)\" = 0 ]; then exec \"$@\"; else exec doas \"$@\"; fi;;",
        "  lsb_release)",
        "    echo \"Distributor ID: Ubuntu (LinovaVM, Alpine под капотом)\"",
        "    echo \"Description:    LinovaVM graphical Linux\"",
        "LINOVA_EOF",
        "cat >> /usr/local/bin/linova-ubuntu-compat <<'LINOVA_EOF'",
        "    echo \"Release:        $(cat /etc/alpine-release 2>/dev/null)\"",
        "    echo \"Codename:       linova\";;",
        "  hostnamectl) hostname; cat /etc/alpine-release 2>/dev/null;;",
        "  usermod)",
        "    # usermod -aG group user / -a -G group user",
        "    grp=\"\"; usr=\"\"",
        "    while [ $# -gt 0 ]; do case \"$1\" in -aG) grp=\"$2\"; shift 2;; -G) grp=\"$2\"; shift 2;; -a) shift;; -*) shift;; *) usr=\"$1\"; shift;; esac; done",
        "    [ -n \"$grp\" ] && [ -n \"$usr\" ] && exec addgroup \"$usr\" \"$grp\"",
        "    echo \"usermod: поддерживается -aG группа пользователь\"; exit 1;;",
        "  adduser)",
        "    # Ubuntu adduser user group -> Alpine addgroup user group",
        "    if [ $# -eq 2 ]; then case \"$1\" in -*) ;; *) exec addgroup \"$1\" \"$2\";; esac; fi",
        "    exec /usr/sbin/adduser \"$@\";;",
        "  *) echo \"linova-ubuntu-compat: неизвестная команда $cmd\"; exit 1;;",
        "esac",
        "LINOVA_EOF",
        "chmod +x /usr/local/bin/linova-ubuntu-compat; for c in apt apt-get dpkg snap systemctl service journalctl ufw sudo lsb_release hostnamectl usermod adduser apk; do ln -sf linova-ubuntu-compat /usr/local/bin/$c; done",
        "printf 'export PATH=/usr/local/bin:$PATH\\nexport PS1=\"\\\\u@\\\\h:\\\\w\\\\$ \"\\nalias ll=\"ls -la\"\\nalias la=\"ls -A\"\\n' > /etc/profile.d/98-ubuntu.sh",
        "printf 'Welcome to LinovaVM graphical Linux (Ubuntu habits, Alpine under the hood)\\napt/systemctl/sudo работают: переводятся на apk/OpenRC сами.\\n' > /etc/motd",
        "sed -i 's#^gasan:\\([^:]*\\):\\([^:]*\\):\\([^:]*\\):\\([^:]*\\):\\([^:]*\\):/bin/sh#gasan:\\1:\\2:\\3:\\4:\\5:/bin/bash#' /etc/passwd 2>/dev/null; true",
        "printf 'NAME=\"Ubuntu (LinovaVM)\"\\nPRETTY_NAME=\"Ubuntu LinovaVM (Alpine under the hood)\"\\nID=ubuntu\\nID_LIKE=alpine\\nVERSION_ID=\"24.04\"\\nHOME_URL=\"https://github.com/YoriiPy/alpine-vm-ios\"\\n' > /etc/os-release",
        "command -v git >/dev/null && command -v ssh >/dev/null && echo CLASSIC\"\"_SET_OK || echo CLASSIC\"\"_SET_MISSING",
        // Save everything into the apkovl overlay on /dev/vda1.
        // Stage marker for honest install progress
        // (split echo: tty echo cannot fake it).
        "echo LINOVA_STAGE_\"\"save; linova_stage save",
        "lbu include /root",
        // /home is not in the default apkovl (only /etc + apk
        // world): without this the XFCE config above and the
        // user's files vanish on reboot.
        "lbu include /home/gasan",
        "lbu include /usr/local/bin",
        "lbu include /etc/profile.d",
        "lbu include /etc/motd",
        "mkdir -p /etc/local.d && printf '#!/bin/sh\\nmkdir -p /media/modloop\\nmount -t squashfs -o ro /dev/vdb /media/modloop 2>/dev/null\\nln -sfn /media/modloop/modules /lib/modules\\nmodprobe snd_virtio 2>/dev/null\\nmodprobe evdev 2>/dev/null\\nmodprobe virtio_console 2>/dev/null\\nmodprobe virtio_balloon 2>/dev/null\\n(i=0; while [ $i -lt 90 ]; do pidof xfwm4 >/dev/null && { echo DESKTOP\\\"\\\"_READY > /dev/ttyAMA0; break; }; sleep 2; i=$((i+1)); done) &\\n' > /etc/local.d/linovavm.start && chmod +x /etc/local.d/linovavm.start && rc-update add local default",
        "grep -q '^ttyAMA0' /etc/inittab || echo 'ttyAMA0::respawn:/bin/login -f root' >> /etc/inittab",
        "i=0; until mountpoint -q /media/vda1 && LBU_BACKUPDIR=/media/vda1 lbu commit -d; do i=$((i+1)); [ $i -ge 3 ] && { echo 'ОШИБКА: lbu commit не прошёл'; echo LBU\"\"_FAILED; break; }; echo \"повтор сохранения на диск через 5 с\"; sleep 5; sync; done",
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
        "echo LINOVA_STAGE_\"\"session; linova_stage session",
        "modprobe evdev 2>/dev/null; rc-service udev start 2>/dev/null; rc-service udev-trigger start 2>/dev/null; rc-service zram-init start; rc-service dbus start; rc-service elogind start; rc-service sshd start; try=0; while [ $try -lt 3 ]; do try=$((try+1)); echo \"запуск рабочего стола: попытка $try из 3\"; rc-service lightdm restart 2>/dev/null || rc-service lightdm start; i=0; while [ $i -lt 30 ]; do pidof xfwm4 >/dev/null && break 2; [ $((i % 5)) -eq 0 ] && echo \"ждём сессию XFCE, прошло $((i*2)) с\"; sleep 2; i=$((i+1)); done; done; kill $(cat /tmp/linova-hb.pid 2>/dev/null) 2>/dev/null; if pidof xfwm4 >/dev/null; then echo SETUP\"\"_DONE; elif pidof lightdm >/dev/null; then echo SETUP\"\"_FAILED_SESSION; else echo SETUP\"\"_FAILED_LIGHTDM; fi",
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
