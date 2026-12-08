#!/usr/bin/env bash
#
# void-encrypted-install.sh
#
# Minimal, opinionated Void Linux installer for a UEFI machine:
#
#   /dev/nvme0n1p1  1 GiB   vfat   /boot   (EFI System Partition, UNENCRYPTED)
#   /dev/nvme0n1p2  rest    LUKS2  -> ext4 /
#
# It prompts for the target disk, hostname, user, timezone, locale and
# keymap, sets the root/user passwords, configures sudo for %wheel, and
# enables dbus + NetworkManager + acpid under runit.
#
# Run as root from a Void live ISO:
#
#   ./void-encrypted-install.sh
#
# WARNING: THIS ERASES THE ENTIRE TARGET DISK. There is no undo.
#
# Notes for an ASUS ROG Strix G15 (AMD CPU/iGPU + RTX 3050):
#   * Disable Secure Boot in the UEFI setup first (Void's GRUB is unsigned).
#   * base-system pulls linux-base, which pulls dracut, linux-firmware-amd,
#     linux-firmware-network and linux-firmware-nvidia, so the AMD iGPU,
#     Wi-Fi/Bluetooth and nouveau all have firmware.
#   * This is an AMD-first setup: the proprietary NVIDIA driver is NOT
#     installed here. If you want it later, enable Void's nonfree repository
#     and install linux-headers + nvidia (see the notes printed at the end).
#   * Install mesa-dri after boot for the AMD iGPU's OpenGL/Vulkan drivers.
#
# The unencrypted ESP is required because the firmware/GRUB must read the
# kernel and initramfs. Everything else on the disk is inside LUKS2.
#
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
    C_RESET=''; C_BOLD=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''
fi

# Mirror everything to a log so a failed run can be inspected afterwards.
# The colour check above runs before this redirect, so colours still work.
LOG=/tmp/void-install.log
LOG_ACTIVE=0
if command -v tee >/dev/null 2>&1 && : >>"$LOG" 2>/dev/null; then
    LOG_ACTIVE=1
    chmod 600 "$LOG" 2>/dev/null || true
    exec > >(tee -a "$LOG") 2>&1
fi

flush_log() {
    trap - ERR
    if [[ $LOG_ACTIVE -eq 1 ]]; then
        # Close the pipe and give tee a moment to drain before we exit.
        exec 1>&- 2>&- || true
        sleep 0.3
    fi
}
trap flush_log EXIT

info()  { printf '%s==>%s %s\n' "${C_BLUE}${C_BOLD}" "$C_RESET" "$*"; }
ok()    { printf '%s  ok%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%swarn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()   { printf '%serror%s %s\n' "${C_RED}${C_BOLD}" "$C_RESET" "$*" >&2; exit 1; }

on_err() {
    local rc=$?
    trap - ERR
    printf '\n%s!! Installation failed%s (exit %s)\n' "${C_RED}${C_BOLD}" "$C_RESET" "$rc" >&2
    if mountpoint -q /mnt; then
        printf 'The target is still mounted at /mnt.\n' >&2
        printf 'Inspect with:\n' >&2
        printf '  mount | grep /mnt\n' >&2
        printf '  cryptsetup status cryptroot\n' >&2
        printf 'To retry, first run:\n' >&2
        printf '  umount -R /mnt && cryptsetup close cryptroot\n' >&2
    elif cryptsetup status cryptroot >/dev/null 2>&1; then
        printf 'The LUKS container is still open; close it with:\n' >&2
        printf '  cryptsetup close cryptroot\n' >&2
    fi
    printf 'Full log: %s\n' "${LOG:-/tmp/void-install.log}" >&2
    exit "$rc"
}
trap on_err ERR

# ---------------------------------------------------------------------------
# Small prompt helper
# ---------------------------------------------------------------------------
ask() {
    # ask VAR "prompt" ["default"]
    local _var=$1 _prompt=$2 _default=${3-} _reply
    if [[ -n $_default ]]; then
        read -r -p "$_prompt [$_default]: " _reply || die "no input"
        _reply=${_reply:-$_default}
    else
        while :; do
            read -r -p "$_prompt: " _reply || die "no input"
            if [[ -n $_reply ]]; then
                break
            fi
        done
    fi
    printf -v "$_var" '%s' "$_reply"
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "run this as root (from the Void live ISO)"

[[ -d /sys/firmware/efi ]] || die "this script is UEFI-only; boot the live ISO in UEFI mode"

[[ $(uname -m) == x86_64 ]] || die "this script targets x86_64"

command -v xbps-uhelper >/dev/null 2>&1 \
    || die "xbps-uhelper not found; run this from a Void live environment"

for cmd in xbps-install cryptsetup sfdisk mkfs.vfat mkfs.ext4 blkid lsblk \
           findmnt mountpoint chroot udevadm partx wipefs; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing required command: $cmd"
done

if mountpoint -q /mnt; then
    die "/mnt is already mounted; run 'umount -R /mnt' first"
fi

ARCH=$(xbps-uhelper arch)
case "$ARCH" in
    x86_64)      REPO=https://repo-default.voidlinux.org/current ;;
    x86_64-musl) REPO=https://repo-default.voidlinux.org/current/musl ;;
    *)           die "unsupported XBPS architecture: $ARCH" ;;
esac

# ---------------------------------------------------------------------------
# Gather settings
# ---------------------------------------------------------------------------
clear 2>/dev/null || true
printf '%sVoid Linux full-disk encryption installer%s\n' "${C_BOLD}" "$C_RESET"
printf 'UEFI + GPT, LUKS2 root, ext4, GRUB, runit.\n\n'

info "Available disks (do NOT pick the live USB):"
lsblk -dpo NAME,SIZE,MODEL,SERIAL
echo

while :; do
    ask DISK "Target disk (e.g. /dev/nvme0n1)"
    [[ $DISK == /dev/* && -b $DISK ]] || { warn "not a block device: $DISK"; continue; }
    [[ $(lsblk -ndo TYPE "$DISK" 2>/dev/null) == disk ]] \
        || { warn "not a whole disk: $DISK"; continue; }

    # grep without -q reads the whole stream, so pipefail cannot turn a match
    # into a SIGPIPE-induced failure.
    if lsblk -nro MOUNTPOINT "$DISK" 2>/dev/null | grep '[^[:space:]]' >/dev/null; then
        warn "$DISK (or one of its partitions) is mounted"; continue
    fi
    if swapon --show=NAME --noheadings 2>/dev/null | grep "^${DISK}" >/dev/null; then
        warn "$DISK has active swap"; continue
    fi

    # Refuse to install over the medium we booted from.
    _root_src=$(findmnt -n -o SOURCE / 2>/dev/null || true)
    if [[ -n $_root_src && -b $_root_src ]]; then
        _root_parent=$(lsblk -nro PKNAME "$_root_src" 2>/dev/null | head -n1 || true)
        if [[ -n $_root_parent && "/dev/$_root_parent" == "$DISK" ]]; then
            warn "$DISK looks like the live medium"; continue
        fi
    fi
    break
done

if [[ $DISK =~ [0-9]$ ]]; then
    ESP="${DISK}p1"
    ROOT="${DISK}p2"
else
    ESP="${DISK}1"
    ROOT="${DISK}2"
fi

ask HOSTNAME "Hostname" "void"
[[ $HOSTNAME =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] \
    || die "invalid hostname: $HOSTNAME"

ask USERNAME "Username" "void"
[[ $USERNAME =~ ^[a-z_][a-z0-9_-]*$ && ${#USERNAME} -le 32 ]] \
    || die "invalid username: $USERNAME"
[[ $USERNAME != root ]] || die "username cannot be 'root'"

FULLNAME=""
read -r -p "Full name (optional, Enter to skip): " FULLNAME || die "no input"

ask TIMEZONE "Timezone (e.g. Europe/Berlin)" "UTC"
[[ $TIMEZONE != *..* && -e "/usr/share/zoneinfo/$TIMEZONE" ]] \
    || die "unknown timezone: $TIMEZONE"

if [[ $ARCH == *-musl ]]; then
    LOCALE=C.UTF-8
else
    ask LOCALE "Locale" "en_US.UTF-8"
fi

ask KEYMAP "Console keymap" "us"
if [[ -d /usr/share/kbd/keymaps ]]; then
    _keymap_file=$(find /usr/share/kbd/keymaps -type f \
        \( -name "${KEYMAP}.map" -o -name "${KEYMAP}.map.gz" \) \
        -print -quit 2>/dev/null || true)
    [[ -n $_keymap_file ]] || die "unknown console keymap: $KEYMAP"
else
    warn "cannot validate keymap (no /usr/share/kbd/keymaps on this medium)"
fi

_disk_size=$(lsblk -dno SIZE "$DISK" 2>/dev/null | tr -d '[:space:]' || true)
_disk_model=$(lsblk -dno MODEL "$DISK" 2>/dev/null \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' || true)
_disk_serial=$(lsblk -dno SERIAL "$DISK" 2>/dev/null \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' || true)
_disk_rm=$(lsblk -ndo RM "$DISK" 2>/dev/null || true)
if [[ $_disk_rm == 1 ]]; then
    warn "$DISK reports as removable; double-check it is not the live USB"
fi

cat <<EOF

${C_BOLD}Summary${C_RESET}
  Disk:      $DISK   ${C_RED}(ALL DATA WILL BE DESTROYED)${C_RESET}
  Model:     ${_disk_model:-unknown}
  Size:      ${_disk_size:-unknown}
  Serial:    ${_disk_serial:-unknown}
  ESP:       $ESP  (1 GiB, vfat, /boot, unencrypted)
  Root:      $ROOT  (LUKS2 -> ext4, /)
  Hostname:  $HOSTNAME
  User:      $USERNAME${FULLNAME:+ ($FULLNAME)}
  Timezone:  $TIMEZONE
  Locale:    $LOCALE
  Keymap:    $KEYMAP
  Arch:      $ARCH
  Repo:      $REPO

EOF

printf 'This will irreversibly erase %s (%s, %s).\n' \
    "$DISK" "${_disk_model:-unknown model}" "${_disk_size:-unknown size}" >&2
read -r -p "Type the disk path ($DISK) to confirm: " _confirm || die "aborted"
[[ $_confirm == "$DISK" ]] || die "aborted"

# ---------------------------------------------------------------------------
# Partition + format
# ---------------------------------------------------------------------------
info "Wiping $DISK"
wipefs -a "$DISK" || true
sfdisk --wipe always --wipe-partitions always "$DISK" <<'EOF'
label: gpt
,1GiB,U
,,L
EOF

udevadm settle
partx -u "$DISK" 2>/dev/null || true
for _ in {1..10}; do
    if [[ -b $ESP && -b $ROOT ]]; then
        break
    fi
    sleep 1
    partx -u "$DISK" 2>/dev/null || true
done
[[ -b $ESP && -b $ROOT ]] || die "partitions did not appear: $ESP / $ROOT"
ok "created $ESP and $ROOT"

info "Formatting EFI System Partition"
mkfs.vfat -F32 -n EFI "$ESP"
ok "vfat on $ESP"

info "Creating LUKS2 container on $ROOT"
info "You will be asked to set (and confirm) the disk passphrase."
cryptsetup luksFormat --type luks2 --pbkdf argon2id --label cryptroot "$ROOT"
cryptsetup luksOpen "$ROOT" cryptroot
LUKS_UUID=$(cryptsetup luksUUID "$ROOT")
ok "LUKS2 UUID $LUKS_UUID"

info "Formatting encrypted root"
mkfs.ext4 -m 1 -L root /dev/mapper/cryptroot
ok "ext4 on /dev/mapper/cryptroot"

info "Mounting target"
mkdir -p /mnt
mount /dev/mapper/cryptroot /mnt
mkdir -p /mnt/boot
mount "$ESP" /mnt/boot

# Package post-install hooks (dracut in particular) run inside a chroot, so
# give them /dev, /proc and /sys even during the initial install.
mkdir -p /mnt/dev /mnt/proc /mnt/sys /mnt/run
if [[ -d /sys/firmware/efi/efivars ]] && ! mountpoint -q /sys/firmware/efi/efivars; then
    mount -t efivarfs efivarfs /sys/firmware/efi/efivars \
        || warn "could not mount efivarfs; grub-install may fall back to removable mode"
fi
mount --rbind /dev  /mnt/dev
mount --rbind /proc /mnt/proc
mount --rbind /sys  /mnt/sys
mount --rbind /run  /mnt/run
ok "mounted at /mnt"

# ---------------------------------------------------------------------------
# Install base system
# ---------------------------------------------------------------------------
info "Installing base system (this downloads a few hundred MB)"
mkdir -p /mnt/var/db/xbps/keys
cp /var/db/xbps/keys/* /mnt/var/db/xbps/keys/

XBPS_ARCH="$ARCH" xbps-install -Sy -r /mnt -R "$REPO" \
    base-system \
    cryptsetup \
    grub-x86_64-efi \
    efibootmgr

# Install NetworkManager separately so runit-void (and /var/service) is already
# in place when its post-install hook enables the service.
XBPS_ARCH="$ARCH" xbps-install -Sy -r /mnt -R "$REPO" NetworkManager
ok "base system installed"

# ---------------------------------------------------------------------------
# fstab, crypttab, dracut, GRUB defaults
# ---------------------------------------------------------------------------
info "Writing fstab and crypttab"
ESP_UUID=$(blkid -s UUID -o value "$ESP")

cat > /mnt/etc/fstab <<EOF
# <file system>          <mount point>  <type>  <options>          <dump> <pass>
/dev/mapper/cryptroot    /              ext4    defaults,noatime   0      1
UUID=$ESP_UUID           /boot          vfat    defaults,noatime   0      0
EOF

cat > /mnt/etc/crypttab <<EOF
# <name>     <device>              <keyfile>  <options>
cryptroot    UUID=$LUKS_UUID       none       luks
EOF
chmod 600 /mnt/etc/crypttab

info "Configuring dracut"
mkdir -p /mnt/etc/dracut.conf.d
cat > /mnt/etc/dracut.conf.d/10-crypt.conf <<'EOF'
# Unlock the LUKS root device in the initramfs.
add_dracutmodules+=" crypt "
install_items+=" /etc/crypttab "
# Build a generic initramfs: host-only detection inside the chroot can be
# unreliable (it may read the live /sys), and a generic image is safer here.
hostonly="no"
EOF

info "Configuring GRUB kernel command line"
mkdir -p /mnt/etc/default
if [[ -f /mnt/etc/default/grub ]]; then
    sed -i -E '/^(GRUB_CMDLINE_LINUX_DEFAULT|GRUB_TIMEOUT|GRUB_DISABLE_OS_PROBER)=/d' \
        /mnt/etc/default/grub
fi
cat >> /mnt/etc/default/grub <<EOF
# grub-mkconfig emits its own root= (the ext4 UUID) for the kernel; we only
# need to tell dracut which LUKS container to unlock first.
GRUB_CMDLINE_LINUX_DEFAULT="rd.luks.uuid=$LUKS_UUID quiet"
GRUB_TIMEOUT=3
GRUB_DISABLE_OS_PROBER=true
EOF

# ---------------------------------------------------------------------------
# Chroot configuration
# ---------------------------------------------------------------------------
info "Preparing chroot"
cp -L /etc/resolv.conf /mnt/etc/resolv.conf

{
    printf 'HOSTNAME=%q\n' "$HOSTNAME"
    printf 'USERNAME=%q\n' "$USERNAME"
    printf 'FULLNAME=%q\n' "$FULLNAME"
    printf 'TIMEZONE=%q\n' "$TIMEZONE"
    printf 'LOCALE=%q\n'   "$LOCALE"
    printf 'KEYMAP=%q\n'   "$KEYMAP"
} > /mnt/root/install.conf
chmod 600 /mnt/root/install.conf

cat > /mnt/root/void-setup.sh <<'CHROOT'
#!/usr/bin/env bash
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export HOME=/root
# shellcheck disable=SC1091
source /root/install.conf

echo "==> hostname"
printf '%s\n' "$HOSTNAME" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME}.localdomain ${HOSTNAME}
EOF

echo "==> timezone"
ln -sf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime

echo "==> console keymap"
if grep -q '^KEYMAP=' /etc/rc.conf 2>/dev/null; then
    sed -i "s|^KEYMAP=.*|KEYMAP=\"${KEYMAP}\"|" /etc/rc.conf
else
    printf 'KEYMAP="%s"\n' "$KEYMAP" >> /etc/rc.conf
fi

echo "==> locale"
if [[ -f /etc/default/libc-locales ]]; then
    if grep -qE "^#?[[:space:]]*${LOCALE}[[:space:]]+UTF-8" /etc/default/libc-locales; then
        sed -i -E "s|^#?[[:space:]]*(${LOCALE}[[:space:]]+UTF-8)|\1|" /etc/default/libc-locales
        printf 'LANG=%s\n' "$LOCALE" > /etc/locale.conf
        xbps-reconfigure -f glibc-locales
    else
        printf 'LANG=C.UTF-8\n' > /etc/locale.conf
        echo "warning: locale ${LOCALE} not available, using C.UTF-8" >&2
    fi
else
    # musl has no glibc-locales; C.UTF-8 needs no generation.
    printf 'LANG=%s\n' "$LOCALE" > /etc/locale.conf
fi

echo "==> root password"
until passwd root; do echo "try again" >&2; done

echo "==> user ${USERNAME}"
_groups="wheel"
for _g in audio video input network storage lp kvm optical plugdev; do
    if getent group "$_g" >/dev/null 2>&1; then
        _groups="${_groups},${_g}"
    fi
done
if ! id "$USERNAME" >/dev/null 2>&1; then
    if [[ -n $FULLNAME ]]; then
        useradd -m -G "$_groups" -c "$FULLNAME" -s /bin/bash "$USERNAME"
    else
        useradd -m -G "$_groups" -s /bin/bash "$USERNAME"
    fi
fi
until passwd "$USERNAME"; do echo "try again" >&2; done

echo "==> sudo"
mkdir -p /etc/sudoers.d
printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/10-wheel
chmod 0440 /etc/sudoers.d/10-wheel
if ! grep -qE '^@includedir[[:space:]]+/etc/sudoers\.d' /etc/sudoers; then
    printf '@includedir /etc/sudoers.d\n' >> /etc/sudoers
fi
visudo -cf /etc/sudoers

echo "==> services"
# base-system auto-enables dhcpcd (and wpa_supplicant); NetworkManager replaces
# both, and the Void handbook says to disable them before enabling it.
rm -f /var/service/dhcpcd /var/service/dhcpcd-eth0 /var/service/wpa_supplicant
for _svc in dbus NetworkManager acpid; do
    if [[ -d "/etc/sv/${_svc}" ]]; then
        ln -sf "/etc/sv/${_svc}" /var/service/
    else
        echo "warning: service ${_svc} is not installed" >&2
    fi
done

echo "==> regenerating initramfs and running package hooks"
xbps-reconfigure -fa

if ! compgen -G "/boot/initramfs-*.img" >/dev/null; then
    echo "==> no initramfs found, forcing dracut"
    dracut --regenerate-all --force
fi

echo "==> installing GRUB"
if ! grub-install --target=x86_64-efi --efi-directory=/boot \
        --bootloader-id=Void --recheck; then
    echo "warning: grub-install failed, retrying in removable mode" >&2
    grub-install --target=x86_64-efi --efi-directory=/boot \
        --bootloader-id=Void --recheck --removable
fi
grub-mkconfig -o /boot/grub/grub.cfg

echo "==> verifying initramfs"
shopt -s nullglob
_initramfs=(/boot/initramfs-*.img)
shopt -u nullglob
if (( ${#_initramfs[@]} == 0 )); then
    echo "ERROR: no initramfs images found in /boot" >&2
    exit 1
fi
if command -v lsinitrd >/dev/null 2>&1; then
    for _img in "${_initramfs[@]}"; do
        if ! _listing=$(lsinitrd "$_img"); then
            echo "ERROR: could not read $_img" >&2
            exit 1
        fi
        if ! grep 'cryptsetup' <<<"$_listing" >/dev/null; then
            echo "ERROR: cryptsetup is missing from $_img" >&2
            exit 1
        fi
        if ! grep 'crypttab' <<<"$_listing" >/dev/null; then
            echo "ERROR: /etc/crypttab is missing from $_img" >&2
            exit 1
        fi
        echo "  ok: $_img contains cryptsetup and crypttab"
    done
else
    echo "warning: lsinitrd not found; skipping initramfs content check" >&2
fi

echo "==> verifying GRUB configuration"
_luks_uuid=$(awk '$1 == "cryptroot" { sub(/^UUID=/, "", $2); print $2; exit }' /etc/crypttab)
if [[ -z $_luks_uuid ]]; then
    echo "ERROR: could not read the LUKS UUID from /etc/crypttab" >&2
    exit 1
fi
if ! grep -q "rd.luks.uuid=${_luks_uuid}" /boot/grub/grub.cfg; then
    echo "ERROR: grub.cfg is missing rd.luks.uuid=${_luks_uuid}" >&2
    exit 1
fi
if ! grep -qE '(^|[[:space:]])root=(UUID=|/dev/)' /boot/grub/grub.cfg; then
    echo "ERROR: grub.cfg is missing a root= parameter" >&2
    exit 1
fi
mapfile -t _kernels < <(awk '$1 == "linux" || $1 == "linuxefi" { print $2 }' /boot/grub/grub.cfg)
mapfile -t _initrds < <(awk '$1 == "initrd" { print $2 }' /boot/grub/grub.cfg)
if (( ${#_kernels[@]} == 0 )); then
    echo "ERROR: grub.cfg has no linux entry" >&2
    exit 1
fi
if (( ${#_initrds[@]} == 0 )); then
    echo "ERROR: grub.cfg does not reference an initramfs" >&2
    exit 1
fi
for _k in "${_kernels[@]}"; do
    [[ -f "/boot${_k}" ]] || {
        echo "ERROR: grub.cfg references missing kernel: $_k" >&2
        exit 1
    }
done
for _i in "${_initrds[@]}"; do
    [[ -f "/boot${_i}" ]] || {
        echo "ERROR: grub.cfg references missing initramfs: $_i" >&2
        exit 1
    }
done
echo "  ok: grub.cfg has rd.luks.uuid, root=, and existing kernel/initramfs files"

echo "==> chroot setup complete"
CHROOT

chmod +x /mnt/root/void-setup.sh
info "Entering chroot (you will set the root and user passwords)"
chroot /mnt /bin/bash /root/void-setup.sh
ok "system configured"

rm -f /mnt/root/install.conf /mnt/root/void-setup.sh

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
info "Syncing and unmounting"
sync
umount -R /mnt
cryptsetup close cryptroot 2>/dev/null || true

ok "Installation finished"

cat <<EOF

${C_BOLD}Next steps${C_RESET}
  1. Remove the Void live medium.
  2. Reboot. Enter the LUKS passphrase when dracut asks for it.
  3. Log in as ${C_BOLD}${USERNAME}${C_RESET} (password you just set).

After the first boot:
  sudo xbps-install -Syu
  nmtui                                    # connect to Wi-Fi

AMD iGPU (recommended first):
  sudo xbps-install -S mesa-dri            # OpenGL/Vulkan drivers for the iGPU

NVIDIA RTX 3050 (optional, hybrid graphics):
  sudo mkdir -p /etc/xbps.d
  echo 'repository=$REPO/nonfree' | sudo tee /etc/xbps.d/10-repository-nonfree.conf
  sudo xbps-install -S
  sudo xbps-install -S linux-headers nvidia
  sudo reboot
  # Installing the driver does not make the NVIDIA GPU the default renderer.

Optional extras:
  # Audio (PipeWire; see the Void handbook for the session-manager config)
  sudo xbps-install -S pipewire wireplumber
  # Bluetooth
  sudo xbps-install -S bluez
  sudo ln -s /etc/sv/bluetoothd /var/service/
  sudo usermod -aG bluetooth $USERNAME
  # Compressed RAM-backed swap (you have 16 GB of RAM)
  sudo xbps-install -S zramen
  sudo ln -s /etc/sv/zramen /var/service/
  # Periodic SSD TRIM
  sudo xbps-install -S cronie
  sudo ln -s /etc/sv/cronie /var/service/
  printf '#!/bin/sh\nfstrim /\n' | sudo tee /etc/cron.weekly/fstrim
  sudo chmod +x /etc/cron.weekly/fstrim

No swap or hibernation is configured. zram gives compressed RAM-backed swap;
hibernation would need a real swap partition or file.

TRIM note: for fstrim to reach the SSD through dm-crypt, add
"rd.luks.allow-discards" to GRUB_CMDLINE_LINUX_DEFAULT and regenerate GRUB.

The EFI System Partition at /boot is unencrypted (the firmware and GRUB must
read the kernel/initramfs from it). Everything else is inside LUKS2.
EOF
