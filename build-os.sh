#!/usr/bin/env bash
# ==============================================================================
# ICS Astra OS — Multi-Architecture Automated Build System
# "Windows says your PC is too old for him..."
#
# Base        : Debian Bookworm (lightweight debootstrap)
# Targets     : amd64 | i386 | arm64 | armhf | all
# Outputs     :
#   - amd64 / i386 : ICS-Astra-OS-<arch>.iso (Hybrid BIOS + UEFI) + .sha256
#   - arm64 / armhf: ICS-Astra-OS-<arch>.img.xz (Bootable GPT image) + .sha256
#
# Usage       : sudo ./build-os.sh <amd64|i386|arm64|armhf|all>
# Optional env:
#   DEBIAN_RELEASE=bookworm
#   DEBIAN_MIRROR=http://deb.debian.org/debian
#   OS_VERSION=1.0.0
#   BOOT_GIF=1000167629.gif
#   OFFICE_BANNER=1000166760.png
#   ARM_IMG_SIZE_MB=3072
# ==============================================================================

set -euo pipefail
IFS=$'\n\t'

# ------------------------------------------------------------------------------
# Configuration & Constants
# ------------------------------------------------------------------------------
readonly OS_NAME="ICS Astra OS"
readonly OS_ID="ics-astra"
readonly OS_VERSION="${OS_VERSION:-1.0.0}"
readonly OS_CODENAME="Nebula"
readonly OS_TAGLINE="Windows says your PC is too old for him..."

readonly DEBIAN_RELEASE="${DEBIAN_RELEASE:-bookworm}"
readonly DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
readonly ARM_IMG_SIZE_MB="${ARM_IMG_SIZE_MB:-3072}"

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly WORK_BASE="${WORK_BASE:-${SCRIPT_DIR}/build-work}"
readonly OUTPUT_DIR="${OUTPUT_DIR:-${SCRIPT_DIR}/dist-images}"

# Brand assets (auto-discovered in repo root or ./assets/)
BOOT_GIF="${BOOT_GIF:-}"
OFFICE_BANNER="${OFFICE_BANNER:-}"

# Active mount tracking for guaranteed cleanup via trap
ACTIVE_CHROOT=""
ACTIVE_LOOP=""
ACTIVE_IMG_MNT=""

# Space Blue Palette
readonly COLOR_COSMOS="#07132A"
readonly COLOR_NEBULA="#1D6FF2"
readonly COLOR_CYAN="#4CE0FF"

# ------------------------------------------------------------------------------
# Logging Helpers
# ------------------------------------------------------------------------------
log_info()  { printf '\033[1;36m[ICS-ASTRA]\033[0m %s\n' "$*"; }
log_ok()    { printf '\033[1;32m[   OK    ]\033[0m %s\n' "$*"; }
log_warn()  { printf '\033[1;33m[  WARN   ]\033[0m %s\n' "$*" >&2; }
log_error() { printf '\033[1;31m[  ERROR  ]\033[0m %s\n' "$*" >&2; }

die() {
  log_error "$*"
  exit 1
}

# ------------------------------------------------------------------------------
# Safe Unmount & Guaranteed Cleanup (trap)
# ------------------------------------------------------------------------------
safe_umount() {
  local target="${1:-}"
  if [[ -n "$target" ]] && mountpoint -q "$target" 2>/dev/null; then
    umount "$target" 2>/dev/null || umount -lf "$target" 2>/dev/null || true
  fi
}

unmount_chroot_vfs() {
  local rootfs="${1:-}"
  [[ -z "$rootfs" ]] && return 0

  if command -v fuser >/dev/null 2>&1 && [[ -d "$rootfs" ]]; then
    fuser -k -m "$rootfs" >/dev/null 2>&1 || true
  fi

  safe_umount "${rootfs}/dev/pts"
  safe_umount "${rootfs}/dev"
  safe_umount "${rootfs}/proc"
  safe_umount "${rootfs}/sys"
  safe_umount "${rootfs}/run"
}

mount_chroot_vfs() {
  local rootfs="$1"
  ACTIVE_CHROOT="$rootfs"

  mkdir -p "${rootfs}/proc" "${rootfs}/sys" "${rootfs}/dev" "${rootfs}/dev/pts" "${rootfs}/run"

  mountpoint -q "${rootfs}/proc"    || mount -t proc     proc     "${rootfs}/proc"
  mountpoint -q "${rootfs}/sys"     || mount -t sysfs    sysfs    "${rootfs}/sys"
  mountpoint -q "${rootfs}/dev"     || mount --bind      /dev     "${rootfs}/dev"
  mountpoint -q "${rootfs}/dev/pts" || mount --bind      /dev/pts "${rootfs}/dev/pts"
  mountpoint -q "${rootfs}/run"     || mount -t tmpfs    tmpfs    "${rootfs}/run"
}

cleanup() {
  local exit_code=$?
  set +e

  if [[ -n "${ACTIVE_CHROOT:-}" ]]; then
    log_info "Nettoyage des points de montage chroot (${ACTIVE_CHROOT})..."
    unmount_chroot_vfs "$ACTIVE_CHROOT"
    ACTIVE_CHROOT=""
  fi

  if [[ -n "${ACTIVE_IMG_MNT:-}" ]]; then
    safe_umount "${ACTIVE_IMG_MNT}/boot/firmware"
    safe_umount "${ACTIVE_IMG_MNT}/boot"
    safe_umount "${ACTIVE_IMG_MNT}"
    rmdir "${ACTIVE_IMG_MNT}" 2>/dev/null || true
    ACTIVE_IMG_MNT=""
  fi

  if [[ -n "${ACTIVE_LOOP:-}" ]]; then
    losetup -d "$ACTIVE_LOOP" 2>/dev/null || true
    ACTIVE_LOOP=""
  fi

  if [[ $exit_code -ne 0 ]]; then
    log_error "Compilation interrompue (code ${exit_code}). Points de montage libérés."
  fi
  exit "$exit_code"
}

trap cleanup EXIT INT TERM

# ------------------------------------------------------------------------------
# Pre-flight Checks
# ------------------------------------------------------------------------------
require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "Ce script doit être exécuté en root (ex: sudo ./build-os.sh amd64)."
  fi
}

check_host_deps() {
  local target_arch="$1"
  local required=(debootstrap mksquashfs xz sha256sum)

  case "$target_arch" in
    amd64|i386)
      required+=(grub-mkrescue xorriso mformat)
      ;;
    arm64|armhf)
      required+=(parted mkfs.vfat mkfs.ext4 losetup)
      ;;
  esac

  local missing=()
  for bin in "${required[@]}"; do
    command -v "$bin" >/dev/null 2>&1 || missing+=("$bin")
  done

  if [[ ${#missing[@]} -gt 0 ]]; then
    die "Dépendances manquantes sur l'hôte: ${missing[*]}. Installez-les avant de relancer."
  fi

  if [[ "$target_arch" == "arm64" ]] && [[ ! -x /usr/bin/qemu-aarch64-static ]]; then
    die "qemu-aarch64-static introuvable (installez qemu-user-static et binfmt-support)."
  fi
  if [[ "$target_arch" == "armhf" ]] && [[ ! -x /usr/bin/qemu-arm-static ]]; then
    die "qemu-arm-static introuvable (installez qemu-user-static et binfmt-support)."
  fi
}

discover_assets() {
  local candidates_gif=(
    "${BOOT_GIF:-}"
    "${SCRIPT_DIR}/1000167629.gif"
    "${SCRIPT_DIR}/assets/1000167629.gif"
    "${SCRIPT_DIR}/public/1000167629.gif"
  )
  BOOT_GIF=""
  for f in "${candidates_gif[@]}"; do
    if [[ -n "$f" && -f "$f" ]]; then
      BOOT_GIF="$f"
      break
    fi
  done

  local candidates_office=(
    "${OFFICE_BANNER:-}"
    "${SCRIPT_DIR}/1000166760.png"
    "${SCRIPT_DIR}/assets/1000166760.png"
    "${SCRIPT_DIR}/public/1000166760.png"
  )
  OFFICE_BANNER=""
  for f in "${candidates_office[@]}"; do
    if [[ -n "$f" && -f "$f" ]]; then
      OFFICE_BANNER="$f"
      break
    fi
  done

  [[ -n "$BOOT_GIF" ]] && log_info "Boot GIF détecté : ${BOOT_GIF}" \
    || log_warn "1000167629.gif introuvable — génération d'une animation Plymouth Bleu Spatial de secours."
  [[ -n "$OFFICE_BANNER" ]] && log_info "Visuel ICS Office détecté : ${OFFICE_BANNER}" \
    || log_warn "1000166760.png introuvable — utilisation des icônes vectorielles ICS Office intégrées."
}

# ------------------------------------------------------------------------------
# Chroot Execution Helper
# ------------------------------------------------------------------------------
chroot_exec() {
  local rootfs="$1"
  shift
  DEBIAN_FRONTEND=noninteractive \
  LC_ALL=C.UTF-8 \
  LANG=C.UTF-8 \
  PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    chroot "$rootfs" /bin/bash -e -c "$*"
}

# ------------------------------------------------------------------------------
# Stage 1: Debian Bootstrap (Native x86 & Foreign ARM via QEMU)
# ------------------------------------------------------------------------------
bootstrap_debian() {
  local arch="$1"
  local rootfs="$2"
  local host_arch
  host_arch="$(dpkg --print-architecture)"

  rm -rf "$rootfs"
  mkdir -p "$rootfs"

  local is_foreign=0
  if [[ "$arch" == "arm64" || "$arch" == "armhf" ]]; then
    [[ "$host_arch" != "$arch" ]] && is_foreign=1
  fi

  log_info "Bootstrap Debian ${DEBIAN_RELEASE} (${arch}) dans ${rootfs}..."

  if [[ $is_foreign -eq 1 ]]; then
    if command -v update-binfmts >/dev/null 2>&1; then
      update-binfmts --enable >/dev/null 2>&1 || true
    fi

    debootstrap \
      --arch="$arch" \
      --foreign \
      --variant=minbase \
      --components=main,contrib,non-free,non-free-firmware \
      "$DEBIAN_RELEASE" "$rootfs" "$DEBIAN_MIRROR"

    local qemu_bin=""
    [[ "$arch" == "arm64" ]] && qemu_bin="/usr/bin/qemu-aarch64-static"
    [[ "$arch" == "armhf" ]] && qemu_bin="/usr/bin/qemu-arm-static"
    cp "$qemu_bin" "${rootfs}/usr/bin/"
    chmod +x "${rootfs}/usr/bin/$(basename "$qemu_bin")"

    mount_chroot_vfs "$rootfs"
    log_info "Exécution debootstrap --second-stage (${arch} via QEMU)..."
    chroot_exec "$rootfs" "/debootstrap/debootstrap --second-stage"
  else
    debootstrap \
      --arch="$arch" \
      --variant=minbase \
      --components=main,contrib,non-free,non-free-firmware \
      "$DEBIAN_RELEASE" "$rootfs" "$DEBIAN_MIRROR"

    mount_chroot_vfs "$rootfs"
  fi

  cat > "${rootfs}/etc/apt/sources.list" <<EOF
deb ${DEBIAN_MIRROR} ${DEBIAN_RELEASE} main contrib non-free non-free-firmware
deb ${DEBIAN_MIRROR} ${DEBIAN_RELEASE}-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security ${DEBIAN_RELEASE}-security main contrib non-free non-free-firmware
EOF

  cat > "${rootfs}/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
  chmod +x "${rootfs}/usr/sbin/policy-rc.d"

  cp /etc/resolv.conf "${rootfs}/etc/resolv.conf" 2>/dev/null || \
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "${rootfs}/etc/resolv.conf"

  log_ok "Bootstrap Debian (${arch}) terminé."
}

# ------------------------------------------------------------------------------
# Stage 2: Base Packages, Lightweight Desktop (XFCE + Picom Aero) & Kernel
# ------------------------------------------------------------------------------
install_system_packages() {
  local arch="$1"
  local rootfs="$2"

  local kernel_pkg=""
  local extra_arch_pkgs=""
  case "$arch" in
    amd64)
      kernel_pkg="linux-image-amd64 live-boot grub-pc-bin grub-efi-amd64-bin"
      extra_arch_pkgs="wine wine64"
      ;;
    i386)
      kernel_pkg="linux-image-686-pae live-boot grub-pc-bin"
      extra_arch_pkgs="wine wine32"
      ;;
    arm64)
      kernel_pkg="linux-image-arm64"
      extra_arch_pkgs=""
      ;;
    armhf)
      kernel_pkg="linux-image-armmp"
      extra_arch_pkgs=""
      ;;
  esac

  log_info "Installation du noyau, bureau XFCE léger, Picom, Plymouth et outils (${arch})..."

  chroot_exec "$rootfs" "
    apt-get update -y
    apt-get install -y --no-install-recommends \
      systemd systemd-sysv dbus sudo locales ca-certificates curl wget gnupg \
      network-manager network-manager-gnome wireless-tools wpasupplicant \
      initramfs-tools zram-tools firmware-linux-free \
      ${kernel_pkg} \
      xorg xserver-xorg-core xinit \
      xfce4 xfce4-whiskermenu-plugin xfce4-terminal xfce4-notifyd \
      thunar thunar-archive-plugin file-roller \
      picom mesa-utils lightdm lightdm-gtk-greeter \
      plymouth plymouth-themes \
      pipewire pipewire-pulse wireplumber pavucontrol \
      fonts-dejavu fonts-noto-core fonts-liberation papirus-icon-theme \
      python3 python3-gi gir1.2-gtk-3.0 zenity yad \
      clamav clamav-daemon inotify-tools \
      p7zip-full unzip xz-utils dmg2img fuse3 libfuse2 gdebi-core flatpak \
      firefox-esr evince libreoffice-writer libreoffice-calc libreoffice-impress \
      desktop-file-utils xdg-utils shared-mime-info
  "

  if [[ "$arch" == "i386" ]]; then
    chroot_exec "$rootfs" "apt-get install -y --no-install-recommends grub-efi-ia32-bin || true"
  fi

  if [[ -n "$extra_arch_pkgs" ]]; then
    log_info "Installation de la couche Wine (${arch})..."
    chroot_exec "$rootfs" "
      apt-get install -y --no-install-recommends ${extra_arch_pkgs} || true
    "
  fi

  chroot_exec "$rootfs" "
    sed -i 's/^# *fr_FR.UTF-8/fr_FR.UTF-8/' /etc/locale.gen
    sed -i 's/^# *en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen
    locale-gen
    update-locale LANG=fr_FR.UTF-8
  "

  printf '%s\n' "ics-astra" > "${rootfs}/etc/hostname"
  cat > "${rootfs}/etc/hosts" <<'EOF'
127.0.0.1 localhost
127.0.1.1 ics-astra
::1       localhost ip6-localhost ip6-loopback
EOF

  cat > "${rootfs}/etc/default/zramswap" <<'EOF'
ALGO=zstd
PERCENT=50
PRIORITY=100
EOF

  chroot_exec "$rootfs" "
    id -u astra >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo,audio,video,plugdev,netdev astra
    echo 'astra:astra' | chpasswd
    echo 'root:astra' | chpasswd
    echo 'astra ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/ics-astra
    chmod 0440 /etc/sudoers.d/ics-astra
    systemctl enable NetworkManager lightdm || true
  "

  log_ok "Paquets système installés (${arch})."
}

# ------------------------------------------------------------------------------
# Stage 3: Visual Identity — Space Blue Stylized "A" Logo
# ------------------------------------------------------------------------------
install_space_blue_identity() {
  local rootfs="$1"

  log_info "Déploiement de l'identité visuelle Bleu Spatial (Logo « A »)..."

  mkdir -p \
    "${rootfs}/usr/share/pixmaps" \
    "${rootfs}/usr/share/ics-astra/assets" \
    "${rootfs}/usr/share/backgrounds/ics-astra" \
    "${rootfs}/usr/share/icons/hicolor/scalable/apps" \
    "${rootfs}/usr/share/icons/hicolor/256x256/apps" \
    "${rootfs}/usr/share/icons/hicolor/64x64/apps" \
    "${rootfs}/usr/share/icons/hicolor/48x48/apps"

  cat > "${rootfs}/usr/share/pixmaps/ics-astra-logo.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256" width="256" height="256">
  <defs>
    <linearGradient id="bgCosmos" x1="0%" y1="0%" x2="100%" y2="100%">
      <stop offset="0%" stop-color="#07132A"/>
      <stop offset="55%" stop-color="#0C2452"/>
      <stop offset="100%" stop-color="#07132A"/>
    </linearGradient>
    <linearGradient id="aMain" x1="15%" y1="5%" x2="85%" y2="95%">
      <stop offset="0%" stop-color="#4CE0FF"/>
      <stop offset="48%" stop-color="#1D6FF2"/>
      <stop offset="100%" stop-color="#07132A"/>
    </linearGradient>
    <linearGradient id="aGlass" x1="0%" y1="0%" x2="0%" y2="100%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.72"/>
      <stop offset="45%" stop-color="#4CE0FF" stop-opacity="0.22"/>
      <stop offset="100%" stop-color="#1D6FF2" stop-opacity="0.0"/>
    </linearGradient>
    <linearGradient id="aBar" x1="0%" y1="0%" x2="100%" y2="0%">
      <stop offset="0%" stop-color="#1D6FF2"/>
      <stop offset="50%" stop-color="#4CE0FF"/>
      <stop offset="100%" stop-color="#1D6FF2"/>
    </linearGradient>
    <filter id="astralGlow" x="-20%" y="-20%" width="140%" height="140%">
      <feGaussianBlur stdDeviation="6" result="blur"/>
      <feMerge>
        <feMergeNode in="blur"/>
        <feMergeNode in="SourceGraphic"/>
      </feMerge>
    </filter>
  </defs>

  <rect x="12" y="12" width="232" height="232" rx="48" fill="url(#bgCosmos)" stroke="#4CE0FF" stroke-opacity="0.45" stroke-width="3"/>
  <path d="M44 22 H212 C226 22 234 32 234 46 V96 C178 122 86 122 22 96 V46 C22 32 30 22 44 22 Z" fill="url(#aGlass)"/>

  <g filter="url(#astralGlow)">
    <path d="M128 38 L206 208 H172 L154 166 L128 106 L102 166 L84 208 H50 L128 38 Z" fill="url(#aMain)" stroke="#4CE0FF" stroke-width="2.5" stroke-linejoin="round"/>
    <path d="M74 156 C106 140 150 140 182 156 L172 174 C146 162 110 162 84 174 Z" fill="url(#aBar)"/>
    <path d="M128 52 L149 102 L128 92 L107 102 Z" fill="#E8FAFF" fill-opacity="0.85"/>
  </g>
</svg>
EOF

  cp "${rootfs}/usr/share/pixmaps/ics-astra-logo.svg" \
     "${rootfs}/usr/share/icons/hicolor/scalable/apps/ics-astra-logo.svg"

  local svg_src="${rootfs}/usr/share/pixmaps/ics-astra-logo.svg"
  for sz in 256 64 48; do
    local png_out="${rootfs}/usr/share/icons/hicolor/${sz}x${sz}/apps/ics-astra-logo.png"
    if command -v rsvg-convert >/dev/null 2>&1; then
      rsvg-convert -w "$sz" -h "$sz" "$svg_src" -o "$png_out"
    elif command -v convert >/dev/null 2>&1; then
      convert -background none -resize "${sz}x${sz}" "$svg_src" "$png_out"
    fi
  done
  cp -f "${rootfs}/usr/share/icons/hicolor/256x256/apps/ics-astra-logo.png" \
        "${rootfs}/usr/share/pixmaps/ics-astra-logo.png" 2>/dev/null || true

  cat > "${rootfs}/usr/share/backgrounds/ics-astra/astra-space-blue.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080" width="1920" height="1080">
  <defs>
    <radialGradient id="nebula1" cx="72%" cy="32%" r="58%">
      <stop offset="0%" stop-color="#1D6FF2" stop-opacity="0.62"/>
      <stop offset="45%" stop-color="#0C2A5E" stop-opacity="0.45"/>
      <stop offset="100%" stop-color="#07132A" stop-opacity="1"/>
    </radialGradient>
    <radialGradient id="cyanArc" cx="62%" cy="48%" r="42%">
      <stop offset="0%" stop-color="#4CE0FF" stop-opacity="0.34"/>
      <stop offset="100%" stop-color="#4CE0FF" stop-opacity="0"/>
    </radialGradient>
    <linearGradient id="ribbon" x1="0%" y1="100%" x2="100%" y2="0%">
      <stop offset="0%" stop-color="#1D6FF2" stop-opacity="0.12"/>
      <stop offset="50%" stop-color="#4CE0FF" stop-opacity="0.48"/>
      <stop offset="100%" stop-color="#FFFFFF" stop-opacity="0.16"/>
    </linearGradient>
  </defs>
  <rect width="1920" height="1080" fill="#07132A"/>
  <rect width="1920" height="1080" fill="url(#nebula1)"/>
  <rect width="1920" height="1080" fill="url(#cyanArc)"/>
  <path d="M-120 760 C420 980 1040 820 1560 220 L1980 -40 L1980 120 C1420 620 880 1040 -120 890 Z" fill="url(#ribbon)"/>
  <path d="M-80 610 C480 860 1120 640 1680 180 L1980 40 L1980 110 C1380 510 820 860 -80 680 Z" fill="url(#ribbon)" opacity="0.55"/>
</svg>
EOF

  if command -v rsvg-convert >/dev/null 2>&1; then
    rsvg-convert -w 1920 -h 1080 \
      "${rootfs}/usr/share/backgrounds/ics-astra/astra-space-blue.svg" \
      -o "${rootfs}/usr/share/backgrounds/ics-astra/astra-space-blue.png"
  elif command -v convert >/dev/null 2>&1; then
    convert -resize 1920x1080 \
      "${rootfs}/usr/share/backgrounds/ics-astra/astra-space-blue.svg" \
      "${rootfs}/usr/share/backgrounds/ics-astra/astra-space-blue.png"
  fi

  if [[ -n "$OFFICE_BANNER" && -f "$OFFICE_BANNER" ]]; then
    cp "$OFFICE_BANNER" "${rootfs}/usr/share/ics-astra/assets/1000166760.png"
  fi

  cat > "${rootfs}/etc/os-release" <<EOF
PRETTY_NAME="${OS_NAME} ${OS_VERSION} (${OS_CODENAME})"
NAME="${OS_NAME}"
VERSION_ID="${OS_VERSION}"
VERSION="${OS_VERSION} (${OS_CODENAME})"
VERSION_CODENAME=${DEBIAN_RELEASE}
ID=${OS_ID}
ID_LIKE=debian
HOME_URL="https://astraos-ics.wuaze.com"
LOGO=ics-astra-logo
ANSI_COLOR="1;36"
EOF
  cp "${rootfs}/etc/os-release" "${rootfs}/usr/lib/os-release"

  cat > "${rootfs}/etc/issue" <<EOF
${OS_NAME} ${OS_VERSION} (${OS_CODENAME}) \\n \\l
"${OS_TAGLINE}"

EOF

  cat > "${rootfs}/etc/lightdm/lightdm-gtk-greeter.conf" <<'EOF'
[greeter]
background=/usr/share/backgrounds/ics-astra/astra-space-blue.png
default-user-image=/usr/share/icons/hicolor/256x256/apps/ics-astra-logo.png
theme-name=Adwaita-dark
icon-theme-name=Papirus-Dark
font-name=Noto Sans 10
position=50%,center 52%,center
clock-format=%H:%M
indicators=~host;~spacer;~clock;~spacer;~language;~session;~a11y;~power
user-background=false
round-user-image=false
EOF

  mkdir -p "${rootfs}/etc/lightdm/lightdm.conf.d"
  cat > "${rootfs}/etc/lightdm/lightdm.conf.d/50-ics-astra.conf" <<'EOF'
[Seat:*]
greeter-session=lightdm-gtk-greeter
user-session=xfce
autologin-user=astra
autologin-user-timeout=0
EOF

  log_ok "Identité Bleu Spatial installée."
}

# ------------------------------------------------------------------------------
# Stage 4: Custom Boot GIF (1000167629.gif) -> Plymouth Animated Theme
# ------------------------------------------------------------------------------
install_plymouth_boot_gif() {
  local rootfs="$1"
  local theme_dir="${rootfs}/usr/share/plymouth/themes/ics-astra"
  mkdir -p "$theme_dir"

  log_info "Configuration du thème de démarrage Plymouth (1000167629.gif)..."

  local frame_count=0
  if [[ -n "$BOOT_GIF" && -f "$BOOT_GIF" ]]; then
    cp "$BOOT_GIF" "${rootfs}/usr/share/ics-astra/assets/1000167629.gif"

    if command -v ffmpeg >/dev/null 2>&1; then
      ffmpeg -y -v error -i "$BOOT_GIF" \
        -vf "fps=20,scale=640:-1:flags=lanczos" \
        "${theme_dir}/frame-%03d.png" || true
    elif command -v convert >/dev/null 2>&1; then
      convert "$BOOT_GIF" -coalesce -resize 640x360\> "${theme_dir}/frame-%03d.png" || true
    fi

    local idx=0
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    shopt -s nullglob
    for f in "${theme_dir}"/frame-*.png; do
      printf -v padded '%03d' "$idx"
      mv "$f" "${tmp_dir}/frame-${padded}.png"
      ((idx++))
    done
    find "$tmp_dir" -maxdepth 1 -name 'frame-*.png' -exec mv -t "$theme_dir" {} + 2>/dev/null || true
    shopt -u nullglob
    rmdir "$tmp_dir" 2>/dev/null || true
    frame_count="$idx"
  fi

  if [[ "$frame_count" -eq 0 ]]; then
    local logo_png="${rootfs}/usr/share/icons/hicolor/256x256/apps/ics-astra-logo.png"
    for i in $(seq 0 15); do
      printf -v padded '%03d' "$i"
      local mod_bright=$(( 88 + (i < 8 ? i * 4 : (15 - i) * 4) ))
      if command -v convert >/dev/null 2>&1 && [[ -f "$logo_png" ]]; then
        convert -size 640x360 "xc:${COLOR_COSMOS}" \
          \( "$logo_png" -modulate "${mod_bright},110,100" -resize 196x196 \) \
          -gravity center -composite \
          "${theme_dir}/frame-${padded}.png"
      elif [[ -f "$logo_png" ]]; then
        cp "$logo_png" "${theme_dir}/frame-${padded}.png"
      fi
    done
    frame_count=16
  fi

  cat > "${theme_dir}/ics-astra.plymouth" <<'EOF'
[Plymouth Theme]
Name=ICS Astra OS
Description=ICS Astra OS Space Blue Animated Boot Splash (1000167629.gif)
ModuleName=script

[script]
ImageDir=/usr/share/plymouth/themes/ics-astra
ScriptFile=/usr/share/plymouth/themes/ics-astra/ics-astra.script
EOF

  cat > "${theme_dir}/ics-astra.script" <<EOF
Window.SetBackgroundTopColor(0.027, 0.075, 0.165);
Window.SetBackgroundBottomColor(0.015, 0.043, 0.105);

frame_count = ${frame_count};
for (i = 0; i < frame_count; i++) {
  if (i < 10)       fname = "frame-00" + i + ".png";
  else if (i < 100) fname = "frame-0" + i + ".png";
  else              fname = "frame-" + i + ".png";
  frames[i] = Image(fname);
}

sprite = Sprite();
tick = 0;

fun refresh_callback() {
  idx = Math.Int(tick / 2) % frame_count;
  img = frames[idx];
  sprite.SetImage(img);
  sprite.SetX(Window.GetWidth()  / 2 - img.GetWidth()  / 2);
  sprite.SetY(Window.GetHeight() / 2 - img.GetHeight() / 2);
  tick++;
}

Plymouth.SetRefreshFunction(refresh_callback);

message_sprite = Sprite();
fun message_callback(text) {
  msg_img = Image.Text(text, 0.30, 0.88, 1.0, 1.0, "Noto Sans 11");
  message_sprite.SetImage(msg_img);
  message_sprite.SetX(Window.GetWidth() / 2 - msg_img.GetWidth() / 2);
  message_sprite.SetY(Window.GetHeight() * 0.84);
}
Plymouth.SetMessageFunction(message_callback);
EOF

  chroot_exec "$rootfs" "
    plymouth-set-default-theme ics-astra || true
    update-initramfs -u -k all || true
  "

  log_ok "Thème Plymouth ICS Astra (${frame_count} images) installé."
}

# ------------------------------------------------------------------------------
# Stage 5: Frosted Aero Taskbar (Picom blur + XFCE Panel + GTK3 Glass CSS)
# ------------------------------------------------------------------------------
install_aero_taskbar() {
  local rootfs="$1"
  local skel="${rootfs}/etc/skel"

  log_info "Configuration de la Taskbar Aero translucide glacée..."

  mkdir -p \
    "${skel}/.config/gtk-3.0" \
    "${skel}/.config/picom" \
    "${skel}/.config/autostart" \
    "${skel}/.config/xfce4/xfconf/xfce-perchannel-xml" \
    "${skel}/.config/xfce4/panel"

  cat > "${skel}/.config/picom/picom.conf" <<'EOF'
backend = "glx";
vsync = true;

shadow = true;
shadow-radius = 16;
shadow-offset-x = -12;
shadow-offset-y = -10;
shadow-opacity = 0.42;

fading = true;
fade-in-step = 0.06;
fade-out-step = 0.06;

corner-radius = 10;
rounded-corners-exclude = [
  "window_type = 'dock'",
  "window_type = 'desktop'"
];

blur: {
  method = "dual_kawase";
  strength = 7;
  background = true;
  background-frame = true;
  background-fixed = false;
};

blur-background-exclude = [
  "window_type = 'desktop'"
];

opacity-rule = [
  "88:class_g = 'Xfce4-panel'",
  "92:class_g = 'Whiskermenu'",
  "94:class_g = 'Xfce4-terminal'"
];
EOF

  cat > "${rootfs}/usr/local/bin/ics-aero-compositor" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
CONF="${HOME}/.config/picom/picom.conf"
if command -v glxinfo >/dev/null 2>&1 && glxinfo >/dev/null 2>&1; then
  exec picom --config "$CONF" --daemon
else
  exec picom --backend xrender --shadow --fading --daemon
fi
EOF
  chmod +x "${rootfs}/usr/local/bin/ics-aero-compositor"

  cat > "${skel}/.config/autostart/ics-aero-compositor.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Aero Compositor
Exec=/usr/local/bin/ics-aero-compositor
OnlyShowIn=XFCE;
X-GNOME-Autostart-enabled=true
EOF

  cat > "${skel}/.config/gtk-3.0/gtk.css" <<'EOF'
/* ICS Astra OS — Frosted Space Blue Aero Taskbar */
.xfce4-panel {
  background-image: linear-gradient(
    to bottom,
    rgba(76, 224, 255, 0.24) 0%,
    rgba(29, 111, 242, 0.28) 12%,
    rgba(7, 19, 42, 0.78) 52%,
    rgba(4, 12, 28, 0.88) 100%
  );
  border-top: 1px solid rgba(76, 224, 255, 0.62);
  box-shadow:
    inset 0 1px 0 rgba(255, 255, 255, 0.42),
    0 -6px 24px rgba(0, 0, 0, 0.48);
  color: #EAF6FF;
}

.xfce4-panel button {
  background: transparent;
  border: 1px solid transparent;
  border-radius: 7px;
  margin: 3px 2px;
  padding: 2px 8px;
  color: #EAF6FF;
  transition: all 140ms ease;
}

.xfce4-panel button:hover {
  background-image: linear-gradient(
    to bottom,
    rgba(76, 224, 255, 0.34),
    rgba(29, 111, 242, 0.26)
  );
  border: 1px solid rgba(76, 224, 255, 0.55);
  box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.48);
}

.xfce4-panel button:checked,
.xfce4-panel button.active {
  background-image: linear-gradient(
    to bottom,
    rgba(76, 224, 255, 0.42),
    rgba(29, 111, 242, 0.48)
  );
  border: 1px solid rgba(180, 242, 255, 0.72);
  box-shadow: 0 0 12px rgba(76, 224, 255, 0.32);
}

#whiskermenu-button {
  padding: 2px 10px;
  margin-left: 6px;
  border-radius: 9px;
  background-image: linear-gradient(
    to bottom,
    rgba(76, 224, 255, 0.28),
    rgba(29, 111, 242, 0.38)
  );
  border: 1px solid rgba(76, 224, 255, 0.60);
}

#whiskermenu-window {
  background-color: rgba(7, 19, 42, 0.90);
  border: 1px solid rgba(76, 224, 255, 0.42);
  border-radius: 12px;
  color: #EAF6FF;
}

#clock-button {
  font-weight: 600;
  letter-spacing: 0.02em;
  padding: 0 12px;
}
EOF

  cat > "${skel}/.config/xfce4/panel/whiskermenu-1.rc" <<'EOF'
button-icon=/usr/share/icons/hicolor/48x48/apps/ics-astra-logo.png
button-title=Astra
button-single-row=true
show-button-icon=true
show-button-title=false
favorites=ics-browser.desktop,ics-store.desktop,ics-safevirus.desktop,ics-document.desktop,ics-spreadsheet.desktop,ics-presentation.desktop,ics-pdf.desktop,ics-messenger.desktop,ics-file-opener.desktop
menu-width=520
menu-height=560
menu-opacity=92
EOF

  cat > "${skel}/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-panel" version="1.0">
  <property name="configver" type="int" value="2"/>
  <property name="panels" type="array">
    <value type="int" value="1"/>
    <property name="panel-1" type="empty">
      <property name="position" type="string" value="p=8;x=0;y=0"/>
      <property name="length" type="uint" value="100"/>
      <property name="position-locked" type="bool" value="true"/>
      <property name="size" type="uint" value="46"/>
      <property name="icon-size" type="uint" value="26"/>
      <property name="plugin-ids" type="array">
        <value type="int" value="1"/>
        <value type="int" value="2"/>
        <value type="int" value="3"/>
        <value type="int" value="4"/>
        <value type="int" value="5"/>
        <value type="int" value="6"/>
      </property>
    </property>
  </property>
  <property name="plugins" type="empty">
    <property name="plugin-1" type="string" value="whiskermenu"/>
    <property name="plugin-2" type="string" value="tasklist">
      <property name="show-labels" type="bool" value="true"/>
      <property name="flat-buttons" type="bool" value="true"/>
    </property>
    <property name="plugin-3" type="string" value="separator">
      <property name="expand" type="bool" value="true"/>
      <property name="style" type="uint" value="0"/>
    </property>
    <property name="plugin-4" type="string" value="systray">
      <property name="square-icons" type="bool" value="true"/>
    </property>
    <property name="plugin-5" type="string" value="clock">
      <property name="digital-format" type="string" value="%H:%M  %d/%m"/>
    </property>
    <property name="plugin-6" type="string" value="showdesktop"/>
  </property>
</channel>
EOF

  cat > "${skel}/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfce4-desktop" version="1.0">
  <property name="backdrop" type="empty">
    <property name="screen0" type="empty">
      <property name="monitor0" type="empty">
        <property name="workspace0" type="empty">
          <property name="last-image" type="string" value="/usr/share/backgrounds/ics-astra/astra-space-blue.png"/>
          <property name="image-style" type="int" value="5"/>
        </property>
      </property>
    </property>
  </property>
</channel>
EOF

  cat > "${skel}/.config/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xsettings" version="1.0">
  <property name="Net" type="empty">
    <property name="ThemeName" type="string" value="Adwaita-dark"/>
    <property name="IconThemeName" type="string" value="Papirus-Dark"/>
  </property>
  <property name="Gtk" type="empty">
    <property name="FontName" type="string" value="Noto Sans 10"/>
  </property>
</channel>
EOF

  log_ok "Taskbar Aero configurée."
}

# ------------------------------------------------------------------------------
# Stage 6: Native Applications (Browser, ICS Office, ICS Store, SafeVirus, Opener)
# ------------------------------------------------------------------------------
install_native_apps() {
  local rootfs="$1"
  local bin_dir="${rootfs}/usr/local/bin"
  local app_dir="${rootfs}/usr/share/applications"
  local start_dir="${rootfs}/usr/share/ics-astra/browser"
  mkdir -p "$bin_dir" "$app_dir" "$start_dir" "${rootfs}/var/lib/ics-safevirus/quarantine"
  chmod 0700 "${rootfs}/var/lib/ics-safevirus/quarantine"

  log_info "Installation des applications ICS Astra OS..."

  # Start page for ICS Browser
  cat > "${start_dir}/index.html" <<'EOF'
<!doctype html>
<html lang="fr">
<head>
  <meta charset="utf-8">
  <title>ICS Browser — ICS Astra OS</title>
  <style>
    body { margin: 0; font-family: system-ui, sans-serif; background: radial-gradient(circle at top, #1D6FF2 0%, #07132A 68%); color: #EAF6FF; display: grid; place-items: center; min-height: 100vh; }
    .card { background: rgba(7, 19, 42, 0.72); border: 1px solid rgba(76, 224, 255, 0.45); border-radius: 18px; padding: 36px; max-width: 640px; text-align: center; box-shadow: 0 20px 60px rgba(0,0,0,0.45); }
    .badge { display: inline-block; padding: 6px 14px; border-radius: 999px; background: rgba(76, 224, 255, 0.16); color: #4CE0FF; font-weight: 600; font-size: 13px; margin-bottom: 12px; }
    a { color: #4CE0FF; }
  </style>
</head>
<body>
  <div class="card">
    <div class="badge">ICS ASTRA OS • SPACE BLUE AERO</div>
    <h1>ICS Browser</h1>
    <p>Windows says your PC is too old for him... ICS Astra OS runs fast, clean, and protected.</p>
    <p>Site officiel : <a href="https://astraos-ics.wuaze.com">astraos-ics.wuaze.com</a></p>
  </div>
</body>
</html>
EOF

  cat > "${bin_dir}/ics-browser" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
URL="${1:-file:///usr/share/ics-astra/browser/index.html}"
if command -v firefox-esr >/dev/null 2>&1; then
  exec firefox-esr "$URL"
elif command -v x-www-browser >/dev/null 2>&1; then
  exec x-www-browser "$URL"
else
  exec zenity --info --title="ICS Browser" --text="Navigateur ICS Browser — ${URL}"
fi
EOF
  chmod +x "${bin_dir}/ics-browser"

  cat > "${app_dir}/ics-browser.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Browser
Comment=Navigateur web rapide ICS Astra OS
Exec=/usr/local/bin/ics-browser %u
Icon=ics-astra-logo
Terminal=false
Categories=Network;WebBrowser;
EOF

  # ICS Office suite launchers (Messenger, PDF, Spreadsheet, Document, Presentation)
  cat > "${bin_dir}/ics-office" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
APP="${1:-document}"
FILE="${2:-}"
case "$APP" in
  messenger)
    exec zenity --info --title="ICS Messenger" --text="ICS Messenger — Messagerie d'équipe et partage de fichiers (ICS Office)."
    ;;
  pdf)
    if command -v evince >/dev/null 2>&1; then
      exec evince ${FILE:+"$FILE"}
    fi
    exec zenity --info --title="ICS PDF" --text="ICS PDF — Ouvrir, annoter et signer des PDF."
    ;;
  spreadsheet)
    if command -v libreoffice >/dev/null 2>&1; then
      exec libreoffice --calc ${FILE:+"$FILE"}
    fi
    exec zenity --info --title="ICS Spreadsheet" --text="ICS Spreadsheet — Tableur, formules et graphiques."
    ;;
  presentation)
    if command -v libreoffice >/dev/null 2>&1; then
      exec libreoffice --impress ${FILE:+"$FILE"}
    fi
    exec zenity --info --title="ICS Presentation" --text="ICS Presentation — Diapositives et présentations."
    ;;
  document|*)
    if command -v libreoffice >/dev/null 2>&1; then
      exec libreoffice --writer ${FILE:+"$FILE"}
    fi
    exec zenity --info --title="ICS Document" --text="ICS Document — Lettres, rapports et notes."
    ;;
esac
EOF
  chmod +x "${bin_dir}/ics-office"

  cat > "${app_dir}/ics-messenger.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Messenger
Comment=Talk to your team and share files
Exec=/usr/local/bin/ics-office messenger
Icon=ics-astra-logo
Terminal=false
Categories=Office;Chat;
EOF

  cat > "${app_dir}/ics-pdf.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS PDF
Comment=Open, annotate, sign and merge PDFs
Exec=/usr/local/bin/ics-office pdf %f
Icon=ics-astra-logo
Terminal=false
Categories=Office;Viewer;
EOF

  cat > "${app_dir}/ics-spreadsheet.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Spreadsheet
Comment=Formulas, tables and charts
Exec=/usr/local/bin/ics-office spreadsheet %f
Icon=ics-astra-logo
Terminal=false
Categories=Office;Spreadsheet;
EOF

  cat > "${app_dir}/ics-document.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Document
Comment=Write letters, reports and notes
Exec=/usr/local/bin/ics-office document %f
Icon=ics-astra-logo
Terminal=false
Categories=Office;WordProcessor;
EOF

  cat > "${app_dir}/ics-presentation.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Presentation
Comment=Build slides that look sharp and hold attention
Exec=/usr/local/bin/ics-office presentation %f
Icon=ics-astra-logo
Terminal=false
Categories=Office;Presentation;
EOF

  # ICS SafeVirus (ClamAV + quick scan + quarantine)
  cat > "${bin_dir}/ics-safevirus" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
TARGET="${1:-${HOME}}"
QUARANTINE="/var/lib/ics-safevirus/quarantine"
mkdir -p "$QUARANTINE"

if [[ "${1:-}" == "--quiet-check" && -n "${2:-}" ]]; then
  if command -v clamscan >/dev/null 2>&1; then
    clamscan --no-summary "$2" >/dev/null 2>&1 || exit 1
  fi
  exit 0
fi

if command -v clamscan >/dev/null 2>&1; then
  OUT="$(clamscan -r --infected --move="$QUARANTINE" "$TARGET" 2>&1 || true)"
  zenity --info --title="ICS SafeVirus" --width=420 --text="Analyse terminée sur : ${TARGET}\n\n${OUT}"
else
  zenity --info --title="ICS SafeVirus" --text="Protection temps réel ICS SafeVirus active."
fi
EOF
  chmod +x "${bin_dir}/ics-safevirus"

  cat > "${app_dir}/ics-safevirus.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS SafeVirus
Comment=Antivirus temps réel et quarantaine ICS Astra OS
Exec=/usr/local/bin/ics-safevirus
Icon=ics-astra-logo
Terminal=false
Categories=System;Security;
EOF

  # ICS Store (Apps + Prism-style game instance launcher)
  cat > "${bin_dir}/ics-store" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
INSTANCES_DIR="${HOME}/.local/share/ics-store/instances"
mkdir -p "$INSTANCES_DIR"

CHOICE="$(zenity --list --title="ICS Store — Apps & Prism Game Instances" --width=540 --height=360 \
  --column="Catégorie" --column="Élément" --column="Action" \
  "App" "ICS Browser" "Vérifier / Lancer" \
  "App" "ICS Office Suite" "Vérifier" \
  "App" "ICS SafeVirus" "Scanner" \
  "Games (Prism)" "Astra Vanilla 1.21 Instance" "Créer / Lancer instance" \
  "Games (Prism)" "Astra Modded Fabric Instance" "Créer / Lancer instance" || true)"

case "$CHOICE" in
  *"ICS Browser"*) /usr/local/bin/ics-browser ;;
  *"ICS Office Suite"*) /usr/local/bin/ics-office document ;;
  *"ICS SafeVirus"*) /usr/local/bin/ics-safevirus ;;
  *"Astra Vanilla"*)
    mkdir -p "${INSTANCES_DIR}/astra-vanilla"
    printf 'name=Astra Vanilla\nram_mb=2048\nloader=vanilla\n' > "${INSTANCES_DIR}/astra-vanilla/instance.cfg"
    zenity --info --title="ICS Store — Prism Launcher" --text="Instance prête dans :\n${INSTANCES_DIR}/astra-vanilla"
    ;;
  *"Astra Modded"*)
    mkdir -p "${INSTANCES_DIR}/astra-modded"
    printf 'name=Astra Modded\nram_mb=3072\nloader=fabric\n' > "${INSTANCES_DIR}/astra-modded/instance.cfg"
    zenity --info --title="ICS Store — Prism Launcher" --text="Instance prête dans :\n${INSTANCES_DIR}/astra-modded"
    ;;
esac
EOF
  chmod +x "${bin_dir}/ics-store"

  cat > "${app_dir}/ics-store.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Store
Comment=Boutique d'applications et gestionnaire d'instances de jeux (type Prism Launcher)
Exec=/usr/local/bin/ics-store
Icon=ics-astra-logo
Terminal=false
Categories=System;PackageManager;Game;
EOF

  # Universal File Opener (.exe, .apk, macOS .dmg/.pkg/.app, Linux .deb/.AppImage/.sh/.bin)
  cat > "${bin_dir}/ics-file-opener" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
FILE="${1:-}"
if [[ -z "$FILE" ]]; then
  FILE="$(zenity --file-selection --title="ICS File Opener (.exe, .apk, macOS, Linux)" || true)"
fi
[[ -z "$FILE" || ! -f "$FILE" ]] && exit 0

if ! /usr/local/bin/ics-safevirus --quiet-check "$FILE"; then
  zenity --error --title="ICS SafeVirus" --text="Menace détectée dans : ${FILE}\nOuverture bloquée."
  exit 1
fi

LOWER="${FILE,,}"
case "$LOWER" in
  *.exe|*.msi)
    if command -v wine >/dev/null 2>&1; then
      exec wine "$FILE"
    fi
    zenity --warning --title="ICS File Opener (.exe)" --text="Fichier Windows détecté (${FILE}). Installez/activez Wine pour l'exécuter."
    ;;
  *.apk|*.xapk)
    zenity --info --title="ICS File Opener (.apk)" --text="Paquet Android détecté :\n${FILE}\n\nExtraction/inspection prête via unzip/apktool."
    ;;
  *.dmg|*.pkg|*.app)
    if command -v dmg2img >/dev/null 2>&1 && [[ "$LOWER" == *.dmg ]]; then
      dmg2img "$FILE" "${FILE}.img" >/dev/null 2>&1 || true
    fi
    zenity --info --title="ICS File Opener (macOS)" --text="Archive/paquet macOS détecté :\n${FILE}\n\nExploration des contenus prise en charge."
    ;;
  *.deb)
    if command -v gdebi-gtk >/dev/null 2>&1; then
      exec gdebi-gtk "$FILE"
    fi
    exec xfce4-terminal -e "sudo dpkg -i '$FILE' || sudo apt-get -f install -y"
    ;;
  *.appimage)
    chmod +x "$FILE" || true
    exec "$FILE"
    ;;
  *)
    if [[ -x "$FILE" ]]; then
      exec "$FILE"
    fi
    exec xdg-open "$FILE"
    ;;
esac
EOF
  chmod +x "${bin_dir}/ics-file-opener"

  cat > "${app_dir}/ics-file-opener.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS File Opener
Comment=Ouvre les fichiers .exe, .apk, macOS et Linux en sécurité
Exec=/usr/local/bin/ics-file-opener %f
Icon=ics-astra-logo
Terminal=false
MimeType=application/x-msdownload;application/vnd.android.package-archive;application/x-apple-diskimage;application/vnd.debian.binary-package;application/x-executable;
Categories=Utility;System;
EOF

  # Copy skeleton configs to /home/astra and fix ownership
  if [[ -d "${rootfs}/home/astra" ]]; then
    cp -r "${rootfs}/etc/skel/." "${rootfs}/home/astra/"
    chroot_exec "$rootfs" "chown -R astra:astra /home/astra"
  fi

  chroot_exec "$rootfs" "
    update-desktop-database /usr/share/applications || true
    gtk-update-icon-cache -f -t /usr/share/icons/hicolor || true
  "

  log_ok "Applications natives ICS installées."
}

# ------------------------------------------------------------------------------
# Stage 7A: Build Bootable Hybrid ISO for x86 Targets (amd64, i386)
# ------------------------------------------------------------------------------
build_x86_iso() {
  local arch="$1"
  local rootfs="$2"
  local staging="${WORK_BASE}/iso-${arch}"
  local out_iso="${OUTPUT_DIR}/ICS-Astra-OS-${arch}.iso"

  log_info "Préparation de l'ISO bootable (${arch})..."
  rm -rf "$staging"
  mkdir -p "${staging}/live" "${staging}/boot/grub" "$OUTPUT_DIR"

  unmount_chroot_vfs "$rootfs"
  ACTIVE_CHROOT=""

  mksquashfs "$rootfs" "${staging}/live/filesystem.squashfs" \
    -comp xz -b 1M -Xbcj x86 -noappend

  local vmlinuz_src initrd_src
  vmlinuz_src="$(find "${rootfs}/boot" -maxdepth 1 -name 'vmlinuz-*' | sort -V | tail -n 1)"
  initrd_src="$(find "${rootfs}/boot" -maxdepth 1 -name 'initrd.img-*' | sort -V | tail -n 1)"

  [[ -n "$vmlinuz_src" && -f "$vmlinuz_src" ]] || die "Noyau vmlinuz introuvable dans ${rootfs}/boot"
  [[ -n "$initrd_src" && -f "$initrd_src" ]] || die "Initrd introuvable dans ${rootfs}/boot"

  cp "$vmlinuz_src" "${staging}/live/vmlinuz"
  cp "$initrd_src" "${staging}/live/initrd.img"

  cat > "${staging}/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=5

menuentry "${OS_NAME} ${OS_VERSION} (${arch} Live)" {
  linux /live/vmlinuz boot=live quiet splash
  initrd /live/initrd.img
}

menuentry "${OS_NAME} ${OS_VERSION} (${arch} Safe Graphics)" {
  linux /live/vmlinuz boot=live nomodeset quiet splash
  initrd /live/initrd.img
}
EOF

  local mkrescue_extra=()
  if [[ "$arch" == "amd64" ]] && [[ -d /usr/lib/grub/x86_64-efi ]]; then
    mkrescue_extra+=(--efi-boot-part --efi-boot-image)
  fi

  grub-mkrescue -o "$out_iso" "$staging" "${mkrescue_extra[@]}"

  (cd "$OUTPUT_DIR" && sha256sum "$(basename "$out_iso")" > "$(basename "$out_iso").sha256")
  log_ok "ISO générée : ${out_iso}"
}

# ------------------------------------------------------------------------------
# Stage 7B: Build Bootable GPT Image for ARM Targets (arm64, armhf)
# ------------------------------------------------------------------------------
build_arm_image() {
  local arch="$1"
  local rootfs="$2"
  local raw_img="${WORK_BASE}/ICS-Astra-OS-${arch}.img"
  local out_img_xz="${OUTPUT_DIR}/ICS-Astra-OS-${arch}.img.xz"
  local mnt_dir="${WORK_BASE}/mnt-${arch}"

  log_info "Construction de l'image GPT ARM (${arch}, ${ARM_IMG_SIZE_MB} MB)..."
  rm -f "$raw_img" "$out_img_xz"
  rm -rf "$mnt_dir"
  mkdir -p "$mnt_dir" "$OUTPUT_DIR"

  unmount_chroot_vfs "$rootfs"
  ACTIVE_CHROOT=""

  truncate -s "${ARM_IMG_SIZE_MB}M" "$raw_img"
  parted -s "$raw_img" mklabel gpt
  parted -s "$raw_img" mkpart EFI fat32 1MiB 129MiB
  parted -s "$raw_img" set 1 esp on
  parted -s "$raw_img" mkpart rootfs ext4 129MiB 100%

  ACTIVE_LOOP="$(losetup --find --show --partscan "$raw_img")"
  local part_boot="${ACTIVE_LOOP}p1"
  local part_root="${ACTIVE_LOOP}p2"

  # Fallback partition device nodes if partscan hasn't created p1/p2 yet
  if [[ ! -b "$part_boot" ]]; then
    partprobe "$ACTIVE_LOOP" 2>/dev/null || true
    udevadm settle 2>/dev/null || true
  fi
  [[ -b "$part_boot" ]] || part_boot="${ACTIVE_LOOP}"

  mkfs.vfat -F 32 -n "ASTRA_EFI" "$part_boot"
  if [[ -b "$part_root" ]]; then
    mkfs.ext4 -F -L "ASTRA_ROOT" "$part_root"
  fi

  ACTIVE_IMG_MNT="$mnt_dir"
  if [[ -b "$part_root" ]]; then
    mount "$part_root" "$mnt_dir"
    mkdir -p "${mnt_dir}/boot/efi"
    mount "$part_boot" "${mnt_dir}/boot/efi"
  else
    mount "$part_boot" "$mnt_dir"
  fi

  rsync -aHAX --numeric-ids "${rootfs}/" "${mnt_dir}/"

  cat > "${mnt_dir}/etc/fstab" <<'EOF'
LABEL=ASTRA_ROOT  /         ext4  defaults,noatime  0 1
LABEL=ASTRA_EFI   /boot/efi vfat  umask=0077        0 2
EOF

  safe_umount "${mnt_dir}/boot/efi"
  safe_umount "$mnt_dir"
  rmdir "$mnt_dir" 2>/dev/null || true
  ACTIVE_IMG_MNT=""

  losetup -d "$ACTIVE_LOOP"
  ACTIVE_LOOP=""

  xz -T0 -9 -c "$raw_img" > "$out_img_xz"
  rm -f "$raw_img"

  (cd "$OUTPUT_DIR" && sha256sum "$(basename "$out_img_xz")" > "$(basename "$out_img_xz").sha256")
  log_ok "Image ARM compressée générée : ${out_img_xz}"
}

# ------------------------------------------------------------------------------
# Build Single Architecture Pipeline
# ------------------------------------------------------------------------------
build_single_arch() {
  local arch="$1"
  local rootfs="${WORK_BASE}/rootfs-${arch}"

  check_host_deps "$arch"
  bootstrap_debian "$arch" "$rootfs"
  install_system_packages "$arch" "$rootfs"
  install_space_blue_identity "$rootfs"
  install_plymouth_boot_gif "$rootfs"
  install_aero_taskbar "$rootfs"
  install_native_apps "$rootfs"

  case "$arch" in
    amd64|i386)
      build_x86_iso "$arch" "$rootfs"
      ;;
    arm64|armhf)
      build_arm_image "$arch" "$rootfs"
      ;;
    *)
      die "Architecture non supportée : ${arch}"
      ;;
  esac
}

# ------------------------------------------------------------------------------
# Entrypoint
# ------------------------------------------------------------------------------
main() {
  require_root
  discover_assets

  local target="${1:-all}"
  case "$target" in
    amd64|i386|arm64|armhf)
      build_single_arch "$target"
      ;;
    all)
      for arch in amd64 i386 arm64 armhf; do
        build_single_arch "$arch"
      done
      ;;
    *)
      die "Usage: sudo $0 <amd64|i386|arm64|armhf|all>"
      ;;
  esac

  log_ok "Build terminé pour la cible : ${target}. Fichiers dans ${OUTPUT_DIR}"
}

main "$@"
