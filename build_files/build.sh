#!/bin/bash
set -ouex pipefail

RELEASE="$(rpm -E %fedora)"

### Basis-Pakete

dnf5 install -y tmux
dnf5 install -y logiops
dnf5 install -y spacenavd
dnf5 install -y screen

### Claude Desktop (offizielle Anthropic-Linux-App, als RPM umgepackt)
# Anthropic liefert nur ein .deb (APT-Repo). aaddrick/claude-desktop-debian
# packt es als RPM um und ist dabei NICHT byte-identisch zu Anthropic: app.asar
# wird gepatcht (scripts/patches/ im Projekt), dazu kommt ein eigener Launcher.
# Unter Wayland startet dieser per Default mit --no-sandbox
# (Opt-out: CLAUDE_FORCE_SANDBOX=1).
# Installiert nach /usr/lib/claude-desktop-unofficial (kein /opt-Workaround nötig).
# Cowork-VM-Deps (qemu-kvm, edk2-ovmf, virtiofsd) bringt bluefin-dx mit;
# Check zur Laufzeit: claude-desktop-unofficial --doctor
dnf5 install -y claude-desktop-unofficial
test -x /usr/bin/claude-desktop-unofficial \
    || { echo "Claude Desktop: Launcher fehlt" >&2; exit 1; }
test -u /usr/lib/claude-desktop-unofficial/chrome-sandbox \
    || { echo "Claude Desktop: chrome-sandbox ohne setuid" >&2; exit 1; }

# Exec perms for symlink script
chmod +x /usr/bin/fixtuxedo
systemctl enable /etc/systemd/system/fixtuxedo.service

# Battery cycle count fix (Tongfang PH6PG01 firmware bug — see service file)
chmod +x /usr/bin/battery-cycle-fix
systemctl enable /etc/systemd/system/battery-cycle-fix.service

# GNOME Vitals reads the kernel uevent file, which ignores the battery-cycle-fix
# bind-mount, so it needs its own patch to show the real cycle count. User-level
# oneshot, runs once per login before the graphical session (auto-re-applies
# after every Vitals update). Enable via vendor symlink (no running systemd at
# build time).
chmod +x /usr/libexec/vitals-cycle-patch
mkdir -p /usr/lib/systemd/user/graphical-session-pre.target.wants
ln -sf ../vitals-cycle-patch.service \
  /usr/lib/systemd/user/graphical-session-pre.target.wants/vitals-cycle-patch.service

### LogiOps-Override nur, wenn USERNAME gesetzt ist

if [ -n "${USERNAME:-}" ]; then
  install -d -m 755 "/var/home/${USERNAME}/.config/logiops"
  : > "/var/home/${USERNAME}/.config/logiops/logid.cfg"

  install -d /usr/lib/systemd/system/logid.service.d
  cat > /usr/lib/systemd/system/logid.service.d/override.conf <<EOF
[Service]
ExecStart=
ExecStart=/usr/bin/logid -c /var/${USERNAME}/.config/logiops/logid.cfg
EOF

  cat > /usr/lib/tmpfiles.d/logiops.conf <<EOF
d /var/home/${USERNAME} 0755 ${USERNAME} ${USERNAME} -
d /var/home/${USERNAME}/.config 0755 ${USERNAME} ${USERNAME} -
d /var/home/${USERNAME}/.config/logiops 0755 ${USERNAME} ${USERNAME} -
f /var/home/${USERNAME}/.config/logiops/logid.cfg 0644 ${USERNAME} ${USERNAME} -
EOF

  systemctl enable logid.service
else
  echo "NOTE: Skip LogiOps override (USERNAME not set; PR ohne Secrets?)."
fi

### Tuxedo-Treiber bauen (als nicht-root User) und installieren

### Kernel-Header für kmod-Build installieren
#
# Knifflige Lage: Bluefin's Base-Image shippt manchmal einen Kernel mit einem
# Pre-Release (z.B. 6.19.14-101.fc44), den Fedora aus den Repos genommen hat
# (ersetzt durch -300). Eine exakte Version-Pin schlägt dann fehl.
#
# Strategie:
#   INSTALL_KVER = der im Base-Image installierte Kernel (Ziel-Pfad für Module)
#   BUILD_KVER   = die kernel-devel-Version, die tatsächlich aus dem Repo
#                  installierbar ist (für Header/sign-file). Sollte dieselbe
#                  Major.Minor.Patch wie INSTALL_KVER sein — innerhalb dieser
#                  Patch-Version ist die Fedora-kABI praktisch immer stabil.
INSTALL_KVER=$(rpm -q kernel --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}\n' | head -1)
INSTALL_VERSION=$(rpm -q kernel --queryformat '%{VERSION}\n' | head -1)
echo "Booted kernel: $INSTALL_KVER (VERSION=$INSTALL_VERSION)"

# Versuche exakten Match, fallback auf latest-mit-gleicher-VERSION
if dnf5 install -y --enablerepo=updates-archive "kernel-devel-${INSTALL_KVER}" 2>&1; then
    echo "kernel-devel exact match installed"
else
    echo "kernel-devel-${INSTALL_KVER} not in repos, falling back to latest matching VERSION=${INSTALL_VERSION}"
    dnf5 install -y --enablerepo=updates-archive "kernel-devel-${INSTALL_VERSION}-*.fc44.x86_64"
fi

BUILD_KVER=$(rpm -q kernel-devel --queryformat '%{VERSION}-%{RELEASE}.%{ARCH}\n' | head -1)
BUILD_VERSION=$(rpm -q kernel-devel --queryformat '%{VERSION}\n' | head -1)
echo "Building with kernel-devel: $BUILD_KVER"

if [ "$BUILD_VERSION" != "$INSTALL_VERSION" ]; then
    echo "FATAL: kernel-devel VERSION mismatch (build=$BUILD_VERSION, install=$INSTALL_VERSION)"
    echo "       Patch-version differs — kABI not guaranteed. Aborting."
    exit 1
fi

if [ "$BUILD_KVER" != "$INSTALL_KVER" ]; then
    echo "INFO: Build headers $BUILD_KVER differ from boot kernel $INSTALL_KVER"
    echo "      Same patch-version, kABI assumed stable. Modules built against"
    echo "      $BUILD_KVER will be installed under /lib/modules/$INSTALL_KVER/"
fi

# Symlink für Kernel-Build-Verzeichnis erstellen (fehlt in OSTree-Container-Builds)
mkdir -p "/lib/modules/$BUILD_KVER"
ln -sf "/usr/src/kernels/$BUILD_KVER" "/lib/modules/$BUILD_KVER/build"
echo "Created symlink: /lib/modules/$BUILD_KVER/build -> /usr/src/kernels/$BUILD_KVER"
ls -la "/lib/modules/$BUILD_KVER/"

# Damit depmod -a $INSTALL_KVER später was zum scannen findet, auch dort einen Pfad anlegen
mkdir -p "/lib/modules/$INSTALL_KVER"

# uname-Wrapper erstellen, damit "uname -r" BUILD_KVER zurückgibt (für rpmbuild/make)
mv /usr/bin/uname /usr/bin/uname.real
cat > /usr/bin/uname << UNAME_WRAPPER
#!/bin/bash
if [[ "\$*" == *"-r"* ]] || [[ "\$*" == *"--kernel-release"* ]]; then
  echo "$BUILD_KVER"
else
  /usr/bin/uname.real "\$@"
fi
UNAME_WRAPPER
chmod +x /usr/bin/uname
echo "Created uname wrapper: uname -r now returns $BUILD_KVER"

# KVER für den Rest des Skripts = BUILD_KVER (für rpmbuild, make KDIR, sign-file)
KVER="$BUILD_KVER"

dnf5 install -y rpm-build rpmdevtools kmodtool

BUILD_USER="builder"
BUILD_HOME="/var/home/${BUILD_USER}"

if ! id -u "$BUILD_USER" >/dev/null 2>&1; then
  useradd -m -d "$BUILD_HOME" -s /bin/bash "$BUILD_USER"
fi

mkdir -p "$BUILD_HOME"
chown -R "$BUILD_USER":"$BUILD_USER" "$BUILD_HOME"

# /tmp muss world-writable sein für rpmbuild (check-buildroot verwendet mktemp)
chmod 1777 /tmp

su - "$BUILD_USER" -c "
set -euo pipefail

rpmdev-setuptree
cd \"\$HOME\"

rm -rf tuxedo-drivers-kmod
git clone https://github.com/tobehn/tuxedo-drivers-kmod
cd tuxedo-drivers-kmod

echo '=== Build RPMs for kernel: $KVER ==='
./build.sh \"$KVER\"

echo '=== Built RPMs ==='
find \"\$HOME/rpmbuild/RPMS\" -type f
"

# Nur Nicht-akmod-RPMs installieren
rpm_files=()
shopt -s nullglob
for rpm in "${BUILD_HOME}/rpmbuild/RPMS/x86_64/"*.rpm; do
  case "$(basename "$rpm")" in
    akmod-*|*akmod-*)
      echo "Skipping akmod package $rpm"
      ;;
    *)
      rpm_files+=("$rpm")
      ;;
  esac
done

if [ ${#rpm_files[@]} -eq 0 ]; then
  echo "No RPMs to install after filtering akmod packages" >&2
  exit 1
fi

dnf5 install -y "${rpm_files[@]}"

### Tuxedo Kernel-Module aus Upstream bauen
# Der tobehn/tuxedo-drivers-kmod Fork baut nur Userland-Config-Pakete (modules-load.d,
# udev-Rules, hwdb) — keine .ko-Dateien. systemd versucht beim Boot die Module zu laden
# ("Failed to find module tuxedo_io" etc.), weil die Config da ist aber das Modul fehlt.
# Konsequenz: TCC kann Battery-Charge-Limit & andere Features nicht anbieten, weil
# /dev/tuxedo_io und die NB02-Platform-Module fehlen.
# Fix: Module direkt aus upstream bauen und nach /lib/modules/$KVER/extra/tuxedo/ legen.

TUXEDO_UPSTREAM="/tmp/tuxedo-drivers-upstream"
git clone --depth=1 https://github.com/tuxedocomputers/tuxedo-drivers.git "$TUXEDO_UPSTREAM"
cd "$TUXEDO_UPSTREAM"

# Patches anwenden (z.B. Schenker-DMI-Gatekeeping entschärfen — siehe patches/)
for patch in /ctx/patches/*.patch; do
  [ -f "$patch" ] || continue
  echo "=== Applying patch: $(basename "$patch") ==="
  git apply "$patch"
done

# KERNELRELEASE override: versucht vermagic direkt auf INSTALL_KVER zu setzen.
# Manche Module-Makefiles respektieren das, andere ignorieren es — wir patchen
# darum nachträglich nochmal binär (idempotent).
make KDIR=/lib/modules/$BUILD_KVER/build KERNELRELEASE=$INSTALL_KVER

# Module ins Verzeichnis des GEBOOTETEN Kernels installieren — sonst findet sie
# modprobe beim Boot nicht.
TUXEDO_MOD_DIR="/lib/modules/$INSTALL_KVER/extra/tuxedo"
mkdir -p "$TUXEDO_MOD_DIR"
find . -name "*.ko" -exec install -m 644 {} "$TUXEDO_MOD_DIR/" \;

# Vermagic-Patch: modprobe vergleicht den vermagic-String byte-exact mit dem
# Kernel. Wenn BUILD_KVER != INSTALL_KVER (z.B. 6.19.14-300 vs -101), wird das
# Modul mit "Invalid module format" silent abgelehnt — kein dmesg, kein
# systemd-modules-load.service-Failure.
# In-place-Replace ist nur safe wenn beide Strings gleich lang sind.
if [ "$BUILD_KVER" != "$INSTALL_KVER" ]; then
    if [ ${#BUILD_KVER} -ne ${#INSTALL_KVER} ]; then
        echo "FATAL: KVER string lengths differ — binary vermagic patch unsafe"
        echo "  BUILD_KVER:   $BUILD_KVER (${#BUILD_KVER} chars)"
        echo "  INSTALL_KVER: $INSTALL_KVER (${#INSTALL_KVER} chars)"
        exit 1
    fi
    echo "Patching vermagic: $BUILD_KVER -> $INSTALL_KVER"
    for ko in "$TUXEDO_MOD_DIR"/*.ko; do
        [ -f "$ko" ] || continue
        python3 - "$ko" "$BUILD_KVER" "$INSTALL_KVER" <<'PY'
import sys
ko, old, new = sys.argv[1], sys.argv[2].encode(), sys.argv[3].encode()
with open(ko, 'rb') as f:
    data = f.read()
if old in data:
    with open(ko, 'wb') as f:
        f.write(data.replace(old, new))
    print(f"  patched {ko}")
PY
    done
fi

echo "Installed tuxedo modules to /lib/modules/$INSTALL_KVER/extra/tuxedo/:"
ls -la "$TUXEDO_MOD_DIR/"
depmod -a "$INSTALL_KVER"

cd /
rm -rf "$TUXEDO_UPSTREAM"

### Tuxedo-Module mit MOK signieren (für Secure Boot + Lockdown=integrity)
# Der private Key kommt via buildah --secret=id=mok-key (siehe Containerfile
# --mount=type=secret,id=mok-key). Public Cert liegt seit dem COPY in
# /etc/pki/moonflyers-MOK.der. sign-file ist Teil von kernel-devel.
# Ohne signierte Module würde der Kernel unter Secure Boot ablehnen:
# "Key was rejected by service"

SIGN_FILE="/usr/src/kernels/$KVER/scripts/sign-file"
MOK_CERT="/etc/pki/moonflyers-MOK.der"
MOK_KEY="/run/secrets/mok-key"

if [ ! -x "$SIGN_FILE" ]; then
    echo "ERROR: sign-file not found at $SIGN_FILE" >&2
    exit 1
fi
if [ ! -f "$MOK_CERT" ]; then
    echo "ERROR: MOK public cert not at $MOK_CERT — did COPY MOK.der run?" >&2
    exit 1
fi
if [ -f "$MOK_KEY" ]; then
    echo "=== Signing tuxedo modules with MOK ==="
    count=0
    for ko in "$TUXEDO_MOD_DIR"/*.ko; do
        [ -f "$ko" ] || continue
        "$SIGN_FILE" sha256 "$MOK_KEY" "$MOK_CERT" "$ko"
        count=$((count + 1))
    done
    echo "Signed $count modules in $TUXEDO_MOD_DIR"
    # Verifikation: modinfo muss sig_id zeigen
    modinfo "$TUXEDO_MOD_DIR/tuxedo_io.ko" 2>/dev/null | grep -E '^sig_' | head -3 || true
else
    echo "WARNING: No signing key at $MOK_KEY — modules will be UNSIGNED."
    echo "  They will fail to load if Secure Boot is enabled."
    echo "  (PR-Builds skip signing intentionally to avoid leaking the key.)"
fi

### Tuxedo Control Center „/opt“-Workaround

mkdir -p /usr/share
rm /opt
ln -s /usr/share /opt

dnf5 install -y tuxedo-control-center

cd /
rm /opt
ln -s var/opt /opt
ls -al /

rm /usr/bin/tuxedo-control-center
ln -s /usr/share/tuxedo-control-center/tuxedo-control-center /usr/bin/tuxedo-control-center

# TCC >= 3.1 liefert die Unit unter /usr/lib/systemd/system und die .desktop als
# com.tuxedocomputers.tcc.desktop; ältere Versionen unter /etc bzw. tuxedo-control-center.desktop
TCC_PATCHED=0
for f in /etc/systemd/system/tccd.service \
         /usr/lib/systemd/system/tccd.service \
         /usr/lib/systemd/system/tccd-sleep.service \
         /usr/share/applications/tuxedo-control-center.desktop \
         /usr/share/applications/com.tuxedocomputers.tcc.desktop \
         /etc/xdg/autostart/tuxedo-control-center-tray.desktop; do
    if [ -f "$f" ]; then
        sed -i 's|/opt|/usr/share|g' "$f"
        TCC_PATCHED=$((TCC_PATCHED + 1))
    fi
done
[ "$TCC_PATCHED" -gt 0 ] || { echo "TCC: keine Unit/.desktop zum Patchen gefunden" >&2; exit 1; }
grep -q '/usr/share/tuxedo-control-center' /usr/lib/systemd/system/tccd.service /etc/systemd/system/tccd.service 2>/dev/null \
    || { echo "TCC: tccd.service ExecStart nicht umgeschrieben" >&2; exit 1; }

systemctl enable tccd.service
systemctl enable tccd-sleep.service

systemctl enable podman.socket

### rpiboot (Raspberry Pi USB Boot Tool) aus Source bauen

dnf5 install -y libusb1-devel make gcc git
git clone --depth=1 https://github.com/raspberrypi/usbboot /tmp/usbboot
make -C /tmp/usbboot
install -m 0755 /tmp/usbboot/rpiboot /usr/bin/rpiboot
rm -rf /tmp/usbboot
dnf5 remove -y libusb1-devel make gcc git

### Looking Glass Client (für Windows-VM mit dGPU-Passthrough)
# Kein stabiler Fedora-COPR mit aktueller Version → selbst bauen, Version muss
# zum Windows-Host-Installer matchen (https://looking-glass.io/downloads)
# Aktuell stabil: B7

LG_VERSION="B7"

# libglvnd-devel liefert egl.pc/gl.pc/glx.pc für die EGL/OpenGL-Renderer. Kam
# bis 2026-09 nur transitiv über qt6-qtbase-devel (LibrePods) mit — nach dessen
# Entfernung brach cmake mit "Package 'egl' not found" ab. Explizit deklarieren.
dnf5 install -y \
    binutils-devel cmake fontconfig-devel gcc gcc-c++ git \
    libglvnd-devel \
    libX11-devel libXScrnSaver-devel libXcursor-devel \
    libXi-devel libXinerama-devel libXpresent-devel libXrandr-devel \
    libxkbcommon-x11-devel libxkbcommon-devel libsamplerate-devel \
    make nettle-devel \
    pipewire-devel pkgconf-pkg-config pulseaudio-libs-devel \
    spice-protocol wayland-devel wayland-protocols-devel

LG_SRC="/tmp/looking-glass"
git clone --depth=1 --branch "${LG_VERSION}" https://github.com/gnif/LookingGlass.git "$LG_SRC"
# Submodule (cimgui etc.) werden für den Client gebraucht
cd "$LG_SRC"
git submodule update --init --recursive
# nettle 4.0 (ab Fedora 45) hat den Längenparameter aus sha1_digest() entfernt
# → PureSpice-Stand von B7 bricht mit -Wint-conversion ab. Upstream-Fix
# gnif/PureSpice@8177f993 („rsa: add compatibility for nettle 4.x“) nachziehen,
# solange der gepinnte Submodul-Stand ihn noch nicht enthält.
PS_NETTLE4_FIX="8177f993"
if ! grep -q USE_NETTLE_GE_4 repos/PureSpice/src/rsa.c; then
    git -C repos/PureSpice cat-file -e "${PS_NETTLE4_FIX}^{commit}" 2>/dev/null \
        || git -C repos/PureSpice fetch origin master
    git -C repos/PureSpice show "$PS_NETTLE4_FIX" | git -C repos/PureSpice apply
fi
mkdir -p client/build
cd client/build
# ENABLE_BACKTRACE=OFF umgeht libbfd → vermeidet ZSTD_*-undefined-references
# auf Fedora 44 (binutils-2.46 baked zstd in libbfd.a ein, LookingGlass B7's
# FindBFD.cmake kennt libzstd nicht als Dep). Verzicht: keine Crash-Backtraces.
cmake -DENABLE_BACKTRACE=OFF ..
make -j "$(nproc)"
install -m 755 looking-glass-client /usr/bin/looking-glass-client
cd /
rm -rf "$LG_SRC"

# kvmfr-Modul beim Boot laden (static_size_mb=128 steht schon in /etc/modprobe.d/kvmfr.conf)
echo "kvmfr" > /etc/modules-load.d/kvmfr.conf

# udev-Rule: /dev/kvmfr0 zugänglich für kvm-Gruppe (User muss in kvm-Gruppe sein)
cat > /etc/udev/rules.d/99-kvmfr.rules << 'KVMFR_UDEV'
KERNEL=="kvmfr0", GROUP="kvm", MODE="0660"
KVMFR_UDEV

### dGPU Power Management via Kernel Runtime-PM (D3cold)
# Schenker Vision M23 ist MUX-less Optimus — supergfxd's globaler Mode-Switch
# bringt hier nichts ausser Shutdown-Hangs (supergfxd killt /dev/nvidia0-Halter
# mid-shutdown -> Compositor-Tod -> systemd-watchdog 4.5min -> EC-Fan-Fail-Safe
# auf 100%). Stattdessen: Kernel-Runtime-PM laesst die dGPU in D3cold suspenden
# (~0 W, PCIe-Lane abgeschaltet); switcheroo-control + `switcherooctl launch -g 1`
# wecken sie on-demand wieder auf.
#
# WICHTIG (Diagnose 2026-06-01): NVreg_DynamicPowerManagement=0x02 ALLEIN reicht
# NICHT. Drei Halter verhindern D3cold und muessen ALLE adressiert werden:
#   1. mutter/gnome-shell nutzt per libglvnd-EGL das nvidia-Backend
#      (libnvidia-egl-wayland.so) -> dauerhaft /dev/nvidia*-FDs offen. Der
#      Compositor nutzt EGL, NICHT Vulkan -> VK_LOADER_DRIVERS_SELECT allein
#      greift NICHT. Fix: __EGL_VENDOR_LIBRARY_FILENAMES auf Mesa pinnen.
#   2. power/control landet beim Boot auf "on" (udev bind/unbind-Race der
#      nvidia/supergfxd-PM-Rules) statt "auto" -> Runtime-PM aus. Fix: Service
#      forciert "auto" nach Boot-Settling, race-immun.
#   3. Monitor-Tools (GNOME-Vitals, TUXEDO Control Center GUI) pollen die dGPU
#      via nvidia-smi/EC und wecken sie permanent (Observer-Effekt). Kein
#      Image-Fix moeglich — GPU-Sensor im Tool deaktivieren bzw. Fenster zu.
# nvidia-persistenced wird gemaskt weil er die dGPU permanent wachhaelt.
# Siehe ai-vault: memory/patterns/2026-06-01-hybrid-laptop-gpu-idle-power-diagnosis

cat > /etc/modprobe.d/nvidia-pm.conf << 'NVPM'
# Auto-Suspend dGPU in D3cold wenn idle (PCIe-Lane stromlos, ~0 W)
options nvidia NVreg_DynamicPowerManagement=0x02
NVPM

# nvidia wird im Base-Image via force_drivers+= in die initramfs gebakt
# (s. /usr/lib/dracut/dracut.conf.d/99-nvidia.conf). Damit unsere modprobe-Option
# beim early Modul-Load greift, muss nvidia-pm.conf explizit mit in die initramfs.
# Die initramfs wird dafür am Ende dieses Skripts zur Build-Zeit regeneriert
# (s. Abschnitt "Initramfs zur Build-Zeit regenerieren") — kein lokales
# `rpm-ostree initramfs --enable` mehr nötig.
cat > /etc/dracut.conf.d/99-nvidia-pm.conf << 'DRACUT'
install_items+=" /etc/modprobe.d/nvidia-pm.conf "
DRACUT

# Halter 1: EGL+Vulkan-Render auf iGPU pinnen, damit der Wayland-Compositor und
# GUI-Apps die dGPU nicht offen halten. System-weit, damit es fuer die
# GDM/User-Session schon beim Boot greift (nicht erst nach ~/.config-Timing).
# PRIME-Offload (`switcherooctl launch -g 1 <app>`) setzt __NV_PRIME_RENDER_OFFLOAD
# + __GLX_VENDOR_LIBRARY_NAME=nvidia und ueberschreibt das per-App.
# Trade-off: EGL-Offload-Apps muessten ihr eigenes __EGL_VENDOR_LIBRARY_FILENAMES
# setzen; FreeCAD (GLX) und Blender (CUDA/OptiX) sind NICHT betroffen.
install -d /usr/lib/environment.d
cat > /usr/lib/environment.d/98-dgpu-igpu-pinning.conf << 'EGLENV'
__EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json
VK_LOADER_DRIVERS_SELECT=*intel*
EGLENV

# mutter soll die dGPU gar nicht erst als KMS-/Render-Geraet aufnehmen.
# Grund (Diagnose 2026-12-01, Fedora 45): Mit dem Mesa-Pinning oben schlaegt EGL
# auf der nvidia-drm-Karte absichtlich fehl. mutter 50 nahm die Karte dann
# unbeschleunigt auf; mutter 51.1 dereferenziert an der Stelle einen NULL-Zeiger
# (meta_render_device_is_hardware_accelerated) -> gnome-shell segfaultet im
# GDM-Greeter -> schwarzer Bildschirm. Upstream-Fix GNOME/mutter@021706f7
# (MR !5355) verwirft die Karte in dem Fall ebenfalls; die Regel nimmt das vorweg
# und bleibt danach unschaedlich.
# Kosten: Ausgaenge an der dGPU (card0-DP-3) sind unter GNOME tot. Auf dem
# Vision M23 haengen eDP, HDMI und Thunderbolt an der iGPU (card1).
cat > /usr/lib/udev/rules.d/61-mutter-ignore-dgpu.rules << 'MUTTERUDEV'
SUBSYSTEM=="drm", DRIVERS=="nvidia", TAG+="mutter-device-ignore"
MUTTERUDEV

# Halter 2: power/control deterministisch auf "auto" nach Boot-Settling. Die
# nvidia/supergfxd-udev-Rules setzen "auto" zwar bei bind, aber ein bind/unbind/
# rebind beim Modul-Load (nvidia -> nvidia_modeset -> nvidia_drm) kann mit dem
# unbind->"on"-Zweig enden. Dieser Oneshot laeuft nach multi-user.target und
# erzwingt "auto" fuer alle 0x10de-GPUs (idempotent, race-immun).
cat > /usr/lib/systemd/system/nvidia-d3cold-pm.service << 'D3SVC'
[Unit]
Description=Force runtime PM auto on NVIDIA dGPU (enables D3cold)
After=multi-user.target
ConditionPathExistsGlob=/sys/bus/pci/drivers/nvidia/0000*

[Service]
Type=oneshot
ExecStart=/usr/bin/bash -c 'for d in /sys/bus/pci/devices/*; do if [ "$(cat "$d/vendor" 2>/dev/null)" = "0x10de" ] && [ -e "$d/power/control" ]; then echo auto > "$d/power/control"; fi; done'

[Install]
WantedBy=multi-user.target
D3SVC

systemctl enable nvidia-d3cold-pm.service
systemctl mask supergfxd.service
systemctl mask nvidia-persistenced.service

# Base-Image Extension fuer supergfxctl entfernen (obsolet ohne Daemon)
rm -rf /usr/share/gnome-shell/extensions/supergfxctl-gex@asus-linux.org

### Initramfs zur Build-Zeit regenerieren (bootc-kompatibel)
# Das Base-Image liefert eine fertige initramfs, in der unsere dracut.conf.d-
# Ergänzungen (99-nvidia-pm.conf -> nvidia-pm.conf im early Modul-Load) fehlen.
# Bisher wurde das auf dem Host per `rpm-ostree initramfs --enable` nachgeholt.
# Das macht jedes Deployment zu einem "derived commit" (BaseCommit != Commit),
# den bootc verweigert: `ujust update` -> "Deployment contains local rpm-ostree
# modifications; cannot upgrade via bootc". uupd fiel deshalb still auf
# rpm-ostree zurück.
#
# Lösung wie in ublue-os/main (build_files/initramfs.sh): dracut im Container,
# mit denselben Flags wie die rpm-ostree-Regeneration. Muss NACH Modul-Build,
# depmod und MOK-Signing laufen, damit die initramfs den finalen Stand sieht.
# Bewusst INSTALL_KVER (rpm -q kernel) statt `uname -r`/`ls /usr/lib/modules`:
# weiter oben steht ein uname-Wrapper, und bei BUILD_KVER != INSTALL_KVER gibt
# es ein zweites (Stub-)Verzeichnis unter /lib/modules.
#
# Host danach EINMALIG (sonst bleibt das Deployment "derived"):
#   sudo rpm-ostree initramfs --disable && systemctl reboot
# Verifikation: grep DynamicPower /proc/driver/nvidia/params  -> 2
#   sudo lsinitrd /usr/lib/modules/$(uname -r)/initramfs.img | grep nvidia-pm

INITRAMFS_IMG="/usr/lib/modules/${INSTALL_KVER}/initramfs.img"
if [ ! -f "/usr/lib/modules/${INSTALL_KVER}/vmlinuz" ]; then
    echo "FATAL: /usr/lib/modules/${INSTALL_KVER}/vmlinuz fehlt — INSTALL_KVER falsch?" >&2
    ls -la /usr/lib/modules/ >&2
    exit 1
fi

echo "=== Regenerating initramfs for ${INSTALL_KVER} ==="
install -d -m 1777 /var/tmp   # dracut-Arbeitsverzeichnis (TMPDIR-Default)
# /root ist im bootc-Image ein Symlink auf var/roothome, das erst beim ersten
# Boot entsteht. dracut nimmt /root als Standardverzeichnis mit und meldet im
# Container sonst "dracut-install: ERROR: installing '/root'" (nicht fatal, die
# ublue-Base-initramfs hat deshalb auch kein /root). Ziel nur für den
# dracut-Lauf anlegen, damit das Ergebnis dem auf dem Host regenerierten Stand
# entspricht und das Build-Log keine Scheinfehler enthält.
ROOTHOME_CREATED=0
if [ ! -e /var/roothome ]; then
    install -d -m 0700 /var/roothome
    ROOTHOME_CREATED=1
fi
export DRACUT_NO_XATTR=1
/usr/bin/dracut --no-hostonly --kver "${INSTALL_KVER}" --reproducible -v \
    --add ostree -f "${INITRAMFS_IMG}"
chmod 0600 "${INITRAMFS_IMG}"
if [ "${ROOTHOME_CREATED}" = 1 ]; then
    rmdir /var/roothome
fi

# Build hart abbrechen, wenn die Power-Management-Option nicht drin ist — sonst
# läuft die dGPU nach dem Update still ohne D3cold (Default-Verhalten des Treibers).
INITRAMFS_LIST="$(mktemp)"
lsinitrd "${INITRAMFS_IMG}" > "${INITRAMFS_LIST}"
for needle in "etc/modprobe.d/nvidia-pm.conf" "nvidia.ko"; do
    if ! grep -q "${needle}" "${INITRAMFS_LIST}"; then
        echo "FATAL: '${needle}' fehlt in ${INITRAMFS_IMG}" >&2
        head -40 "${INITRAMFS_LIST}" >&2
        exit 1
    fi
done
rm -f "${INITRAMFS_LIST}"
echo "initramfs OK: $(du -h "${INITRAMFS_IMG}" | cut -f1), enthält nvidia-pm.conf + nvidia.ko"
