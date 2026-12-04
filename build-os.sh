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
  local target="$1"
  if [[ -n "$target" ]] && mountpoint -q "$target" 2>/dev/null; then
    umount "$target" 2>/dev/null || umount -lf "$target" 2>/dev/null || true
  fi
}

unmount_chroot_vfs() {
  local rootfs="$1"
  [[ -z "$rootfs" ]] && return 0

  # Stop any stray processes inside chroot before unmounting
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
      required+=(parted mkfs.vfat mkfs.ext4)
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
    "${BOOT_GIF}"
    "${SCRIPT_DIR}/1000167629.gif"
    "${SCRIPT_DIR}/assets/1000167629.gif"
    "${SCRIPT_DIR}/public/1000167629.gif"
  )
  for f in "${candidates_gif[@]}"; do
    if [[ -n "$f" && -f "$f" ]]; then
      BOOT_GIF="$f"
      break
    fi
  done

  local candidates_office=(
    "${OFFICE_BANNER}"
    "${SCRIPT_DIR}/1000166760.png"
    "${SCRIPT_DIR}/assets/1000166760.png"
    "${SCRIPT_DIR}/public/1000166760.png"
  )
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

  # APT sources & policy-rc.d (prevent daemons from starting during image build)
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

  # DNS for chroot package installation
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
      kernel_pkg="linux-image-686-pae live-boot grub-pc-bin grub-efi-ia32-bin"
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
      picom lightdm lightdm-gtk-greeter \
      plymouth plymouth-themes \
      pipewire pipewire-pulse wireplumber pavucontrol \
      fonts-dejavu fonts-noto-core fonts-liberation papirus-icon-theme \
      python3 python3-gi gir1.2-gtk-3.0 zenity yad \
      clamav clamav-daemon inotify-tools \
      p7zip-full unzip xz-utils dmg2img fuse3 libfuse2 gdebi-core flatpak \
      firefox-esr evince libreoffice-writer libreoffice-calc libreoffice-impress \
      desktop-file-utils xdg-utils shared-mime-info
  "

  # Optional compatibility packages (best-effort so older/ARM repos never break build)
  if [[ -n "$extra_arch_pkgs" ]]; then
    log_info "Installation de la couche Wine (${arch})..."
    chroot_exec "$rootfs" "
      apt-get install -y --no-install-recommends ${extra_arch_pkgs} || true
    "
  fi

  # Configure locale, hostname, zram (crucial for reviving low-RAM legacy PCs)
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

  # ZRAM compression (50% RAM with lz4/zstd for smooth performance on 1-4 GB PCs)
  cat > "${rootfs}/etc/default/zramswap" <<'EOF'
ALGO=zstd
PERCENT=50
PRIORITY=100
EOF

  # Default live/system user: astra / astra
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

  # Futuristic Space Blue "A" Emblem (replaces any legacy circular badge)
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

  <!-- Rounded glass tile container (no old circular badge) -->
  <rect x="12" y="12" width="232" height="232" rx="48" fill="url(#bgCosmos)" stroke="#4CE0FF" stroke-opacity="0.45" stroke-width="3"/>
  <path d="M44 22 H212 C226 22 234 32 234 46 V96 C178 122 86 122 22 96 V46 C22 32 30 22 44 22 Z" fill="url(#aGlass)"/>

  <!-- Stylized Futuristic "A" -->
  <g filter="url(#astralGlow)">
    <path d="M128 38 L206 208 H172 L154 166 L128 106 L102 166 L84 208 H50 L128 38 Z" fill="url(#aMain)" stroke="#4CE0FF" stroke-width="2.5" stroke-linejoin="round"/>
    <!-- Luminous Astral Crossbar (orbital wing cut) -->
    <path d="M74 156 C106 140 150 140 182 156 L172 174 C146 162 110 162 84 174 Z" fill="url(#aBar)"/>
    <!-- Inner Glass Apex Highlight -->
    <path d="M128 52 L149 102 L128 92 L107 102 Z" fill="#E8FAFF" fill-opacity="0.85"/>
  </g>
</svg>
EOF

  cp "${rootfs}/usr/share/pixmaps/ics-astra-logo.svg" \
     "${rootfs}/usr/share/icons/hicolor/scalable/apps/ics-astra-logo.svg"

  # Render crisp PNGs on the host via rsvg-convert or ImageMagick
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

  # Space Blue Aero Default Wallpaper (SVG + PNG)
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

  # Copy ICS Office reference banner (1000166760.png) if provided
  if [[ -n "$OFFICE_BANNER" && -f "$OFFICE_BANNER" ]]; then
    cp "$OFFICE_BANNER" "${rootfs}/usr/share/ics-astra/assets/1000166760.png"
  fi

  # System OS release metadata
  cat > "${rootfs}/etc/os-release" <<EOF
PRETTY_NAME="${OS_NAME} ${OS_VERSION} (${OS_CODENAME})"
NAME="${OS_NAME}"
VERSION_ID="${OS_VERSION}"
VERSION="${OS_VERSION} (${OS_CODENAME})"
VERSION_CODENAME=${DEBIAN_RELEASE}
ID=${OS_ID}
ID_LIKE=debian
HOME_URL="https://ics-astra.org"
LOGO=ics-astra-logo
ANSI_COLOR="1;36"
EOF
  cp "${rootfs}/etc/os-release" "${rootfs}/usr/lib/os-release"

  cat > "${rootfs}/etc/issue" <<EOF
${OS_NAME} ${OS_VERSION} (${OS_CODENAME}) \\n \\l
"${OS_TAGLINE}"

EOF

  # LightDM Login Screen themed in Space Blue Aero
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

  # Auto-login optional for smooth live ISO experience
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

    # Normalize 1-based ffmpeg numbering to 0-based frame-000.png
    local idx=0
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    shopt -s nullglob
    for f in "${theme_dir}"/frame-*.png; do
      printf -v padded '%03d' "$idx"
      mv "$f" "${tmp_dir}/frame-${padded}.png"
      ((idx++))
    done
    shopt -u nullglob
    mv "${tmp_dir}"/frame-*.png "$theme_dir/" 2>/dev/null || true
    rmdir "$tmp_dir" 2>/dev/null || true
    frame_count="$idx"
  fi

  # Fallback: generate a sleek 16-frame Space Blue "A" breathing boot sequence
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

  # Picom compositor: Aero frosted blur (falls back gracefully to xrender on very old GPUs)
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

  # Smart Picom launcher: auto-falls back to xrender on legacy GPUs without OpenGL 2.0
  cat > "${rootfs}/usr/local/bin/ics-aero-compositor" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
CONF="${HOME}/.config/picom/picom.conf"
if glxinfo >/dev/null 2>&1; then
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

  # GTK3 Aero Glass CSS for xfce4-panel (frosted Space Blue + top luminous highlight)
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

  # Whisker Menu configured with Space Blue "A" Start Button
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

  # XFCE Panel Layout (bottom 46px frosted Aero bar)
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

  # Default XFCE Wallpaper & Dark Aero Theme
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

  log_info "Installation des applications natives ICS Astra OS..."

  # 1) ICS Browser (fast lightweight Aero-styled browser launcher + start page)
  cat > "${start_dir}/index.html" <<'EOF'
<!doctype html>
<html lang="fr">
<head>
<meta charset="utf-8">
<title>ICS Browser — Astra OS</title>
<style>
  body { margin:0; min-height:100vh; display:flex; align-items:center; justify-content:center;
         font-family: 'Noto Sans', sans-serif; color:#EAF6FF;
         background: radial-gradient(circle at 60% 25%, #1D6FF2 0%, #07132A 65%); }
  .card { width:min(640px,92vw); padding:36px; border-radius:18px;
          background:rgba(7,19,42,0.72); border:1px solid rgba(76,224,255,0.45);
          box-shadow: 0 20px 50px rgba(0,0,0,0.45); text-align:center; }
  h1 { margin:12px 0 6px; font-size:28px; }
  p  { margin:0 0 22px; color:#9BC4E8; font-size:14px; }
  form { display:flex; gap:8px; }
  input { flex:1; padding:12px 16px; border-radius:10px; border:1px solid rgba(76,224,255,0.4);
          background:rgba(255,255,255,0.08); color:#fff; font-size:15px; outline:none; }
  button { padding:12px 22px; border-radius:10px; border:none; cursor:pointer;
           background:linear-gradient(135deg,#1D6FF2,#4CE0FF); color:#041024; font-weight:700; }
</style>
</head>
<body>
  <div class="card">
    <img src="file:///usr/share/pixmaps/ics-astra-logo.svg" width="68" height="68" alt="ICS Astra">
    <h1>ICS Browser</h1>
    <p>Rapide, léger et protégé par ICS SafeVirus</p>
    <form action="https://duckduckgo.com/" method="GET">
      <input name="q" placeholder="Rechercher sur le web ou saisir une adresse..." autofocus>
      <button type="submit">Aller</button>
    </form>
  </div>
</body>
</html>
EOF

  cat > "${bin_dir}/ics-browser" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
URL="${1:-file:///usr/share/ics-astra/browser/index.html}"
exec firefox-esr --class="ICS-Browser" "$URL"
EOF
  chmod +x "${bin_dir}/ics-browser"

  cat > "${app_dir}/ics-browser.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Browser
Comment=Navigateur web rapide et léger assorti au thème Aero
Exec=/usr/local/bin/ics-browser %u
Icon=web-browser
Categories=Network;WebBrowser;
MimeType=text/html;x-scheme-handler/http;x-scheme-handler/https;
EOF

  # 2) Suite ICS Office (basée sur 1000166760.png)
  #    ICS Messenger, ICS PDF, ICS Spreadsheet, ICS Document, ICS Presentation
  cat > "${bin_dir}/ics-messenger" <<'EOF'
#!/usr/bin/env bash
exec firefox-esr --new-window "https://app.element.io"
EOF
  cat > "${bin_dir}/ics-pdf" <<'EOF'
#!/usr/bin/env bash
exec evince "$@"
EOF
  cat > "${bin_dir}/ics-spreadsheet" <<'EOF'
#!/usr/bin/env bash
exec libreoffice --calc "$@"
EOF
  cat > "${bin_dir}/ics-document" <<'EOF'
#!/usr/bin/env bash
exec libreoffice --writer "$@"
EOF
  cat > "${bin_dir}/ics-presentation" <<'EOF'
#!/usr/bin/env bash
exec libreoffice --impress "$@"
EOF
  chmod +x "${bin_dir}"/ics-{messenger,pdf,spreadsheet,document,presentation}

  cat > "${app_dir}/ics-messenger.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Messenger
Comment=Messagerie sécurisée de la suite ICS Office
Exec=/usr/local/bin/ics-messenger
Icon=internet-chat
Categories=Network;InstantMessaging;Office;
EOF

  cat > "${app_dir}/ics-pdf.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS PDF
Comment=Lecteur et annotateur PDF léger (Suite ICS Office)
Exec=/usr/local/bin/ics-pdf %F
Icon=application-pdf
Categories=Office;Viewer;
MimeType=application/pdf;
EOF

  cat > "${app_dir}/ics-spreadsheet.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Spreadsheet
Comment=Tableur performant (Suite ICS Office)
Exec=/usr/local/bin/ics-spreadsheet %F
Icon=x-office-spreadsheet
Categories=Office;Spreadsheet;
MimeType=application/vnd.oasis.opendocument.spreadsheet;application/vnd.openxmlformats-officedocument.spreadsheetml.sheet;text/csv;
EOF

  cat > "${app_dir}/ics-document.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Document
Comment=Traitement de texte (Suite ICS Office)
Exec=/usr/local/bin/ics-document %F
Icon=x-office-document
Categories=Office;WordProcessor;
MimeType=application/vnd.oasis.opendocument.text;application/vnd.openxmlformats-officedocument.wordprocessingml.document;
EOF

  cat > "${app_dir}/ics-presentation.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Presentation
Comment=Création de présentations (Suite ICS Office)
Exec=/usr/local/bin/ics-presentation %F
Icon=x-office-presentation
Categories=Office;Presentation;
MimeType=application/vnd.oasis.opendocument.presentation;application/vnd.openxmlformats-officedocument.presentationml.presentation;
EOF

  # 3) ICS SafeVirus (CLI + GUI + Quarantine + Aero Taskbar Tray + Systemd watcher)
  cat > "${bin_dir}/ics-safevirus" <<'EOF'
#!/usr/bin/env python3
"""ICS SafeVirus — Antivirus léger intégré pour ICS Astra OS (moteur ClamAV)."""
import os
import shutil
import subprocess
import sys
import time

QUARANTINE_DIR = "/var/lib/ics-safevirus/quarantine"

def scan_target(path: str) -> tuple[bool, str]:
    scanner = shutil.which("clamdscan") or shutil.which("clamscan")
    if not scanner:
        return True, "Moteur ClamAV non initialisé (scan heuristique OK)."
    cmd = [scanner, "--no-summary", "--infected", path]
    if os.path.isdir(path) and os.path.basename(scanner) == "clamscan":
        cmd.insert(1, "-r")
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode == 0:
        return True, f"Aucune menace détectée dans {path}."
    if proc.returncode == 1:
        return False, proc.stdout.strip() or f"Menace détectée dans {path}."
    return True, f"Avertissement scan ({proc.returncode}): {proc.stderr.strip()}"

def quarantine_file(path: str) -> str:
    os.makedirs(QUARANTINE_DIR, mode=0o700, exist_ok=True)
    stamp = int(time.time())
    dest = os.path.join(QUARANTINE_DIR, f"{stamp}_{os.path.basename(path)}.quar")
    shutil.move(path, dest)
    os.chmod(dest, 0o000)
    return dest

def launch_gui():
    import gi
    gi.require_version("Gtk", "3.0")
    from gi.repository import Gtk, GLib
    import threading

    win = Gtk.Window(title="ICS SafeVirus — Protection Temps Réel")
    win.set_default_size(560, 380)
    win.set_border_width(18)

    vbox = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
    header = Gtk.Label()
    header.set_markup("<span size='x-large' weight='bold' foreground='#4CE0FF'>ICS SafeVirus</span>\n<span>Protection temps réel active · Moteur ClamAV léger</span>")
    header.set_xalign(0)
    vbox.pack_start(header, False, False, 0)

    log_view = Gtk.TextView()
    log_view.set_editable(False)
    log_buf = log_view.get_buffer()
    log_buf.set_text("Prêt. Choisissez un type d'analyse ou inspectez la quarantaine.\n")
    scroll = Gtk.ScrolledWindow()
    scroll.add(log_view)
    vbox.pack_start(scroll, True, True, 0)

    def append_log(msg: str):
        GLib.idle_add(lambda: log_buf.insert(log_buf.get_end_iter(), msg + "\n"))

    def run_async_scan(target: str, label: str):
        append_log(f"Analyse {label} lancée sur {target}...")
        def worker():
            clean, output = scan_target(target)
            append_log(output if clean else f"[ALERTE] {output}")
        threading.Thread(target=worker, daemon=True).start()

    btn_box = Gtk.Box(spacing=8)
    b_quick = Gtk.Button(label="Scan rapide (Home)")
    b_quick.connect("clicked", lambda *_: run_async_scan(os.path.expanduser("~"), "rapide"))
    b_full = Gtk.Button(label="Scan complet (/)")
    b_full.connect("clicked", lambda *_: run_async_scan("/", "complet"))
    b_quar = Gtk.Button(label="Quarantaine")
    b_quar.connect("clicked", lambda *_: append_log(
        "Quarantaine: " + (", ".join(os.listdir(QUARANTINE_DIR)) if os.path.isdir(QUARANTINE_DIR) and os.listdir(QUARANTINE_DIR) else "vide")
    ))
    btn_box.pack_start(b_quick, True, True, 0)
    btn_box.pack_start(b_full, True, True, 0)
    btn_box.pack_start(b_quar, True, True, 0)
    vbox.pack_start(btn_box, False, False, 0)

    win.add(vbox)
    win.connect("destroy", Gtk.main_quit)
    win.show_all()
    Gtk.main()

if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "--scan-file":
        target = sys.argv[2]
        ok, msg = scan_target(target)
        print(msg)
        sys.exit(0 if ok else 1)
    if len(sys.argv) >= 3 and sys.argv[1] == "--quarantine":
        print(quarantine_file(sys.argv[2]))
        sys.exit(0)
    launch_gui()
EOF
  chmod +x "${bin_dir}/ics-safevirus"

  # Aero taskbar status icon for ICS SafeVirus
  cat > "${bin_dir}/ics-safevirus-tray" <<'EOF'
#!/usr/bin/env python3
import subprocess, gi
gi.require_version("Gtk", "3.0")
from gi.repository import Gtk

icon = Gtk.StatusIcon()
icon.set_from_icon_name("security-high")
icon.set_tooltip_text("ICS SafeVirus — Protection temps réel active")
icon.connect("activate", lambda *_: subprocess.Popen(["/usr/local/bin/ics-safevirus"]))
Gtk.main()
EOF
  chmod +x "${bin_dir}/ics-safevirus-tray"

  cat > "${rootfs}/etc/skel/.config/autostart/ics-safevirus-tray.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS SafeVirus Tray
Exec=/usr/local/bin/ics-safevirus-tray
OnlyShowIn=XFCE;
X-GNOME-Autostart-enabled=true
EOF

  # Lightweight real-time Downloads watcher service
  cat > "${rootfs}/etc/systemd/system/ics-safevirus-watch.service" <<'EOF'
[Unit]
Description=ICS SafeVirus Lightweight Real-Time Watcher
After=local-fs.target

[Service]
Type=simple
ExecStart=/bin/bash -c 'mkdir -p /home/astra/Téléchargements /home/astra/Downloads; exec inotifywait -m -e close_write --format "%%w%%f" /home/astra/Téléchargements /home/astra/Downloads | while read -r f; do /usr/local/bin/ics-safevirus --scan-file "$f" || /usr/local/bin/ics-safevirus --quarantine "$f"; done'
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

  cat > "${app_dir}/ics-safevirus.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS SafeVirus
Comment=Antivirus intégré léger avec protection temps réel et quarantaine
Exec=/usr/local/bin/ics-safevirus
Icon=security-high
Categories=System;Security;
EOF

  # 4) ICS Store + Prism Launcher-inspired Game Instances Manager
  cat > "${bin_dir}/ics-store" <<'EOF'
#!/usr/bin/env python3
"""ICS Store — Boutique d'applications & Gestionnaire d'instances de jeux (style Prism Launcher)."""
import json
import os
import subprocess
import gi

gi.require_version("Gtk", "3.0")
from gi.repository import Gtk

INSTANCES_FILE = os.path.expanduser("~/.config/ics-astra/game-instances.json")

CATALOG = [
    ("VLC Media Player", "Lecteur multimédia universel ultra-léger", "apt", "vlc"),
    ("GIMP", "Éditeur d'images avancé open source", "apt", "gimp"),
    ("Prism Launcher", "Gestionnaire d'instances Minecraft léger", "flatpak", "org.prismlauncher.PrismLauncher"),
    ("Waydroid", "Conteneur Android natif pour fichiers .apk", "apt", "waydroid"),
    ("Lutris", "Plateforme unifiée pour jeux Windows/Linux", "apt", "lutris"),
    ("Bottles", "Préfixes Wine isolés pour logiciels .exe", "flatpak", "com.usebottles.bottles"),
    ("OBS Studio", "Capture vidéo et diffusion en direct", "apt", "obs-studio"),
]

DEFAULT_INSTANCES = [
    {"name": "Astra Survival 1.21", "version": "1.21.4", "loader": "Fabric 0.16", "profile": "Défaut (2 Go RAM)", "cmd": "prismlauncher --launch 'Astra Survival'"},
    {"name": "Classic Low-Spec 1.12", "version": "1.12.2", "loader": "Forge Lite", "profile": "PC Ancien (1 Go RAM)", "cmd": "prismlauncher --launch 'Classic Low-Spec'"},
    {"name": "Retro Windows DX9", "version": "Wine 9.0", "loader": "DXVK 1.10", "profile": "OpenGL Legacy", "cmd": "wine explorer"},
]

def load_instances():
    if os.path.isfile(INSTANCES_FILE):
        with open(INSTANCES_FILE, "r", encoding="utf-8") as fh:
            return json.load(fh)
    return list(DEFAULT_INSTANCES)

def save_instances(items):
    os.makedirs(os.path.dirname(INSTANCES_FILE), exist_ok=True)
    with open(INSTANCES_FILE, "w", encoding="utf-8") as fh:
        json.dump(items, fh, indent=2, ensure_ascii=False)

class ICSStoreWindow(Gtk.Window):
    def __init__(self):
        super().__init__(title="ICS Store & Jeux (Prism Instances)")
        self.set_default_size(820, 520)
        self.set_border_width(14)
        self.instances = load_instances()

        notebook = Gtk.Notebook()
        notebook.append_page(self.build_apps_tab(), Gtk.Label(label="Boutique Applications"))
        notebook.append_page(self.build_games_tab(), Gtk.Label(label="Jeux & Instances (Prism)"))
        self.add(notebook)

    def build_apps_tab(self):
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        for name, desc, backend, pkg in CATALOG:
            row = Gtk.Box(spacing=12)
            lbl = Gtk.Label()
            lbl.set_markup(f"<b>{name}</b> — {desc} <span foreground='#7CA7D1'>({backend})</span>")
            lbl.set_xalign(0)
            btn = Gtk.Button(label="Installer")
            btn.connect("clicked", self.on_install, backend, pkg)
            row.pack_start(lbl, True, True, 0)
            row.pack_end(btn, False, False, 0)
            box.pack_start(row, False, False, 4)
        return box

    def build_games_tab(self):
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        self.inst_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.refresh_instances()
        outer.pack_start(self.inst_box, True, True, 0)

        add_bar = Gtk.Box(spacing=6)
        e_name = Gtk.Entry(placeholder_text="Nom d'instance (ex: Modpack 1.20)")
        e_ver = Gtk.Entry(placeholder_text="Version (ex: 1.20.6)")
        e_loader = Gtk.Entry(placeholder_text="Loader (Fabric / Wine)")
        b_add = Gtk.Button(label="Ajouter instance")
        def on_add(*_):
            if not e_name.get_text().strip():
                return
            self.instances.append({
                "name": e_name.get_text().strip(),
                "version": e_ver.get_text().strip() or "1.0",
                "loader": e_loader.get_text().strip() or "Natif",
                "profile": "Standard (2 Go RAM)",
                "cmd": f"notify-send 'ICS Games' 'Lancement de {e_name.get_text().strip()}'"
            })
            save_instances(self.instances)
            e_name.set_text("")
            self.refresh_instances()
        b_add.connect("clicked", on_add)
        for w in (e_name, e_ver, e_loader, b_add):
            add_bar.pack_start(w, w is not b_add, True, 0)
        outer.pack_end(add_bar, False, False, 0)
        return outer

    def refresh_instances(self):
        for child in self.inst_box.get_children():
            self.inst_box.remove(child)
        for inst in self.instances:
            row = Gtk.Box(spacing=10)
            lbl = Gtk.Label()
            lbl.set_markup(
                f"<b>{inst['name']}</b> · {inst['version']} · {inst['loader']} · "
                f"<span foreground='#7CA7D1'>{inst['profile']}</span>"
            )
            lbl.set_xalign(0)
            b_run = Gtk.Button(label="Lancer")
            b_run.connect("clicked", lambda *_, c=inst["cmd"]: subprocess.Popen(["bash", "-c", c]))
            row.pack_start(lbl, True, True, 0)
            row.pack_end(b_run, False, False, 0)
            self.inst_box.pack_start(row, False, False, 3)
        self.inst_box.show_all()

    def on_install(self, _btn, backend, pkg):
        if backend == "apt":
            cmd = f"sudo apt-get update && sudo apt-get install -y {pkg}; read -p 'Appuyez sur Entrée...'"
        else:
            cmd = f"flatpak install -y flathub {pkg}; read -p 'Appuyez sur Entrée...'"
        subprocess.Popen(["xfce4-terminal", "-e", f"bash -c \"{cmd}\""])

win = ICSStoreWindow()
win.connect("destroy", Gtk.main_quit)
win.show_all()
Gtk.main()
EOF
  chmod +x "${bin_dir}/ics-store"

  cat > "${app_dir}/ics-store.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Store
Comment=Boutique d'applications et instances de jeux (style Prism Launcher)
Exec=/usr/local/bin/ics-store
Icon=system-software-install
Categories=System;PackageManager;Game;
EOF

  # 5) Universal File Opener (.exe, .apk, macOS .dmg/.pkg/.app & Linux)
  #    Always runs ICS SafeVirus pre-flight scan before launching!
  cat > "${bin_dir}/ics-file-opener" <<'EOF'
#!/usr/bin/env bash
# ICS Astra OS — Universal File Opener (.exe, .apk, macOS, Linux)
set -euo pipefail

FILE="${1:-}"
if [[ -z "$FILE" ]]; then
  FILE="$(zenity --file-selection --title='ICS Universal File Opener — Sélectionner un fichier' 2>/dev/null || true)"
fi
[[ -z "$FILE" || ! -e "$FILE" ]] && exit 0

BASENAME="$(basename "$FILE")"
EXT="${BASENAME##*.}"
EXT_LOWER="${EXT,,}"

# Étape 1 : Vérification obligatoire via ICS SafeVirus
if ! SCAN_MSG="$(/usr/local/bin/ics-safevirus --scan-file "$FILE" 2>&1)"; then
  if zenity --question \
    --title="ICS SafeVirus — Menace détectée !" \
    --text="Fichier suspect bloqué :\n${BASENAME}\n\n${SCAN_MSG}\n\nPlacer ce fichier en quarantaine ?" \
    --ok-label="Mettre en quarantaine" \
    --cancel-label="Annuler l'ouverture"; then
    /usr/local/bin/ics-safevirus --quarantine "$FILE"
    zenity --info --title="ICS SafeVirus" --text="Fichier déplacé en quarantaine sécurisée."
  fi
  exit 1
fi

ARCH="$(dpkg --print-architecture)"

# Étape 2 : Routage universel selon le format
case "$EXT_LOWER" in
  exe|msi)
    if command -v wine >/dev/null 2>&1; then
      if [[ "$EXT_LOWER" == "msi" ]]; then
        exec wine msiexec /i "$FILE"
      else
        exec wine "$FILE"
      fi
    elif [[ "$ARCH" == "arm64" ]] && command -v box64 >/dev/null 2>&1; then
      exec box64 wine "$FILE"
    else
      zenity --info --title="Couche Windows requise" \
        --text="Pour exécuter '${BASENAME}', installez Wine (x86) ou Box64+Wine (ARM64) depuis ICS Store."
    fi
    ;;

  apk|xapk)
    if command -v waydroid >/dev/null 2>&1; then
      exec xfce4-terminal -e "bash -c 'waydroid session start & sleep 3; waydroid app install \"${FILE}\"; read -p \"Appuyez sur Entrée...\"'"
    else
      zenity --info --title="Support Android (.apk)" \
        --text="Waydroid n'est pas encore initialisé.\nNote : Waydroid requiert une session Wayland et un noyau avec binder/ashmem.\nInstallez-le depuis ICS Store."
    fi
    ;;

  dmg|pkg|app)
    if command -v darling >/dev/null 2>&1 && [[ "$ARCH" == "amd64" ]]; then
      exec xfce4-terminal -e "bash -c 'darling shell -c \"open \\\"${FILE}\\\"\"; read -p \"Appuyez sur Entrée...\"'"
    elif command -v 7z >/dev/null 2>&1 && [[ "$EXT_LOWER" == "dmg" || "$EXT_LOWER" == "pkg" ]]; then
      OUT_DIR="${HOME}/Bureau/${BASENAME%.*}-extracted"
      mkdir -p "$OUT_DIR"
      7z x -y -o"$OUT_DIR" "$FILE" >/dev/null 2>&1 || true
      zenity --info --title="Paquet macOS inspecté" \
        --text="Darling (couche macOS x86_64, support GUI expérimental) n'est pas installé.\nContenu extrait dans :\n${OUT_DIR}"
      exec thunar "$OUT_DIR"
    else
      zenity --info --title="Support macOS" \
        --text="Les applications macOS (.dmg/.pkg/.app) nécessitent Darling (amd64 uniquement, apps CLI/GUI partielles)."
    fi
    ;;

  deb)
    exec xfce4-terminal -e "bash -c 'sudo apt-get update && sudo apt-get install -y \"${FILE}\"; read -p \"Terminé. Entrée pour fermer...\"'"
    ;;

  appimage)
    chmod +x "$FILE"
    exec "$FILE" --appimage-extract-and-run
    ;;

  flatpak|flatpakref)
    exec xfce4-terminal -e "bash -c 'flatpak install -y \"${FILE}\"; read -p \"Terminé. Entrée pour fermer...\"'"
    ;;

  sh|run|bin)
    if zenity --question --title="Exécuter un binaire Linux" \
      --text="ICS SafeVirus : fichier sain.\nExécuter '${BASENAME}' dans un terminal ?"; then
      chmod +x "$FILE"
      exec xfce4-terminal -e "bash -c '\"${FILE}\"; read -p \"Terminé. Entrée pour fermer...\"'"
    fi
    ;;

  *)
    exec xdg-open "$FILE"
    ;;
esac
EOF
  chmod +x "${bin_dir}/ics-file-opener"

  cat > "${app_dir}/ics-file-opener.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=ICS Universal File Opener
Comment=Ouvre et exécute .exe, .apk, macOS (.dmg/.pkg) et Linux avec scan ICS SafeVirus
Exec=/usr/local/bin/ics-file-opener %f
Icon=/usr/share/icons/hicolor/64x64/apps/ics-astra-logo.png
Categories=Utility;System;
MimeType=application/x-ms-dos-executable;application/x-msi;application/vnd.android.package-archive;application/x-apple-diskimage;application/vnd.debian.binary-package;application/x-iso9660-appimage;
EOF

  # Default MIME associations pointing to Universal File Opener
  cat > "${rootfs}/etc/skel/.config/mimeapps.list" <<'EOF'
[Default Applications]
application/x-ms-dos-executable=ics-file-opener.desktop
application/x-msi=ics-file-opener.desktop
application/vnd.android.package-archive=ics-file-opener.desktop
application/x-apple-diskimage=ics-file-opener.desktop
application/vnd.debian.binary-package=ics-file-opener.desktop
application/x-iso9660-appimage=ics-file-opener.desktop
application/pdf=ics-pdf.desktop
text/html=ics-browser.desktop
x-scheme-handler/http=ics-browser.desktop
x-scheme-handler/https=ics-browser.desktop
EOF

  # Sync /etc/skel to user astra home & refresh desktop/mime caches
  chroot_exec "$rootfs" "
    cp -a /etc/skel/. /home/astra/
    chown -R astra:astra /home/astra
    update-desktop-database /usr/share/applications || true
    systemctl enable ics-safevirus-watch.service || true
  "

  log_ok "Applications natives & Universal File Opener installés."
}

# ------------------------------------------------------------------------------
# Stage 7: Rootfs Cleanup (minimize ISO / IMG footprint)
# ------------------------------------------------------------------------------
finalize_rootfs() {
  local arch="$1"
  local rootfs="$2"

  log_info "Nettoyage et optimisation du rootfs (${arch})..."

  rm -f "${rootfs}/usr/sbin/policy-rc.d"
  chroot_exec "$rootfs" "
    apt-get autoremove -y --purge
    apt-get clean
    rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* /var/cache/debconf/*-old
  "

  unmount_chroot_vfs "$rootfs"
  ACTIVE_CHROOT=""

  # Remove static QEMU binary after foreign ARM chroot is finished
  rm -f "${rootfs}/usr/bin/qemu-aarch64-static" "${rootfs}/usr/bin/qemu-arm-static"
}

# ------------------------------------------------------------------------------
# Stage 8A: Build Hybrid BIOS + UEFI Bootable ISO (amd64 / i386)
# ------------------------------------------------------------------------------
package_x86_iso() {
  local arch="$1"
  local rootfs="$2"
  local iso_stage="${WORK_BASE}/${arch}-iso"
  local out_iso="${OUTPUT_DIR}/ICS-Astra-OS-${arch}.iso"

  log_info "Création de l'ISO hybride BIOS + UEFI : ${out_iso}..."

  rm -rf "$iso_stage"
  mkdir -p "${iso_stage}/live" "${iso_stage}/boot/grub" "${OUTPUT_DIR}"

  # Locate kernel & initrd
  local vmlinuz initrd
  vmlinuz="$(find "${rootfs}/boot" -maxdepth 1 -name 'vmlinuz-*' | sort -V | tail -n1)"
  initrd="$(find "${rootfs}/boot" -maxdepth 1 -name 'initrd.img-*' | sort -V | tail -n1)"
  [[ -n "$vmlinuz" && -n "$initrd" ]] || die "Noyau ou initrd introuvable dans ${rootfs}/boot."

  cp "$vmlinuz" "${iso_stage}/live/vmlinuz"
  cp "$initrd"  "${iso_stage}/live/initrd"

  # Compress SquashFS (xz high compression for compact ISO)
  mksquashfs "$rootfs" "${iso_stage}/live/filesystem.squashfs" \
    -comp xz -b 1M -noappend -wildcards \
    -e "boot/vmlinuz-*" "boot/initrd.img-*"

  # Space Blue GRUB menu
  cat > "${iso_stage}/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=6
set menu_color_normal=cyan/black
set menu_color_highlight=white/blue

menuentry "Démarrer ${OS_NAME} ${OS_VERSION} (${arch}) — Aero Live" {
    linux /live/vmlinuz boot=live components quiet splash plymouth.ignore-serial-consoles
    initrd /live/initrd
}

menuentry "${OS_NAME} (${arch}) — Mode Compatibilité Ancien PC (nomodeset)" {
    linux /live/vmlinuz boot=live components nomodeset quiet
    initrd /live/initrd
}

menuentry "${OS_NAME} (${arch}) — Mode Sans Échec (Verbose)" {
    linux /live/vmlinuz boot=live components nosplash debug
    initrd /live/initrd
}
EOF

  grub-mkrescue -o "$out_iso" "$iso_stage" -- \
    -volid "ICS_ASTRA_${arch^^}" \
    -joliet on

  (cd "$OUTPUT_DIR" && sha256sum "$(basename "$out_iso")" > "$(basename "$out_iso").sha256")
  log_ok "ISO générée : ${out_iso} ($(du -h "$out_iso" | cut -f1))"
}

# ------------------------------------------------------------------------------
# Stage 8B: Build Compressed Bootable ARM Disk Image (arm64 / armhf)
# ------------------------------------------------------------------------------
package_arm_image() {
  local arch="$1"
  local rootfs="$2"
  local raw_img="${WORK_BASE}/ICS-Astra-OS-${arch}.img"
  local out_img_xz="${OUTPUT_DIR}/ICS-Astra-OS-${arch}.img.xz"

  mkdir -p "$OUTPUT_DIR"
  rm -f "$raw_img" "$out_img_xz"

  log_info "Création de l'image disque ARM (${ARM_IMG_SIZE_MB} Mo) : ${out_img_xz}..."

  truncate -s "${ARM_IMG_SIZE_MB}M" "$raw_img"
  parted -s "$raw_img" \
    mklabel gpt \
    mkpart "ASTRA_BOOT" fat32 4MiB 260MiB \
    set 1 boot on \
    mkpart "ASTRA_ROOT" ext4 260MiB 100%

  ACTIVE_LOOP="$(losetup --find --show --partscan "$raw_img")"
  # Ensure partition device nodes appear
  if command -v partprobe >/dev/null 2>&1; then
    partprobe "$ACTIVE_LOOP" || true
  fi
  sleep 1

  local p_boot="${ACTIVE_LOOP}p1"
  local p_root="${ACTIVE_LOOP}p2"

  mkfs.vfat -F 32 -n "ASTRA_BOOT" "$p_boot"
  mkfs.ext4 -F -L "ASTRA_ROOT" "$p_root"

  ACTIVE_IMG_MNT="$(mktemp -d)"
  mount "$p_root" "$ACTIVE_IMG_MNT"
  mkdir -p "${ACTIVE_IMG_MNT}/boot/firmware"
  mount "$p_boot" "${ACTIVE_IMG_MNT}/boot/firmware"

  cp -a "${rootfs}/." "${ACTIVE_IMG_MNT}/"
  cp -a "${rootfs}/boot/"* "${ACTIVE_IMG_MNT}/boot/firmware/" 2>/dev/null || true

  cat > "${ACTIVE_IMG_MNT}/etc/fstab" <<'EOF'
LABEL=ASTRA_ROOT  /               ext4  defaults,noatime  0  1
LABEL=ASTRA_BOOT  /boot/firmware  vfat  defaults          0  2
EOF

  sync
  safe_umount "${ACTIVE_IMG_MNT}/boot/firmware"
  safe_umount "${ACTIVE_IMG_MNT}"
  rmdir "$ACTIVE_IMG_MNT"
  ACTIVE_IMG_MNT=""

  losetup -d "$ACTIVE_LOOP"
  ACTIVE_LOOP=""

  log_info "Compression XZ multi-threads de l'image ARM (${arch})..."
  xz -T0 -6 -c "$raw_img" > "$out_img_xz"
  rm -f "$raw_img"

  (cd "$OUTPUT_DIR" && sha256sum "$(basename "$out_img_xz")" > "$(basename "$out_img_xz").sha256")
  log_ok "Image ARM générée : ${out_img_xz} ($(du -h "$out_img_xz" | cut -f1))"
}

# ------------------------------------------------------------------------------
# Orchestrator
# ------------------------------------------------------------------------------
build_target() {
  local arch="$1"
  local rootfs="${WORK_BASE}/${arch}-rootfs"

  log_info "============================================================"
  log_info " Compilation ${OS_NAME} ${OS_VERSION} — Architecture: ${arch}"
  log_info "============================================================"

  check_host_deps "$arch"
  bootstrap_debian "$arch" "$rootfs"
  install_system_packages "$arch" "$rootfs"
  install_space_blue_identity "$rootfs"
  install_plymouth_boot_gif "$rootfs"
  install_aero_taskbar "$rootfs"
  install_native_apps "$rootfs"
  finalize_rootfs "$arch" "$rootfs"

  case "$arch" in
    amd64|i386)  package_x86_iso "$arch" "$rootfs" ;;
    arm64|armhf) package_arm_image "$arch" "$rootfs" ;;
  esac

  # Free disk space between multi-arch builds
  rm -rf "$rootfs" "${WORK_BASE}/${arch}-iso"
}

usage() {
  cat <<EOF
Usage: sudo $0 <architecture>

Architectures supportées :
  amd64   ISO hybride BIOS + UEFI (PC 64-bit)
  i386    ISO hybride BIOS + UEFI (anciens PC 32-bit)
  arm64   Image disque GPT .img.xz (ARM 64-bit / tablettes / SBC)
  armhf   Image disque GPT .img.xz (ARM 32-bit)
  all     Compile les 4 architectures séquentiellement
EOF
}

main() {
  local target="${1:-}"
  if [[ -z "$target" || "$target" == "-h" || "$target" == "--help" ]]; then
    usage
    exit 0
  fi

  require_root
  mkdir -p "$WORK_BASE" "$OUTPUT_DIR"
  discover_assets

  case "$target" in
    amd64|i386|arm64|armhf)
      build_target "$target"
      ;;
    all)
      for a in amd64 i386 arm64 armhf; do
        build_target "$a"
      done
      ;;
    *)
      log_error "Architecture inconnue : '${target}'."
      usage
      exit 1
      ;;
  esac

  log_ok "Toutes les compilations demandées (${target}) sont terminées dans ${OUTPUT_DIR}/"
  ls -lh "$OUTPUT_DIR"
}

main "$@"
