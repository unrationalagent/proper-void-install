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
#   * The proprietary NVIDIA driver is NOT installed here. After first boot:
#       sudo xbps-install -S nvidia        # RTX 3050 (proprietary)
#     or just use the AMD iGPU with mesa.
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

info()  { printf '%s==>%s %s\n' "${C_BLUE}${C_BOLD}" "$C_RESET" "$*"; }
ok()    { printf '%s  ok%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%swarn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()   { printf '%serror%s %s\n' "${C_RED}${C_BOLD}" "$C_RESET" "$*" >&2; exit 1; }

on_err() {
    local rc=$?
    printf '\n%s!! Installation failed%s (exit %s)\n' "${C_RED}${C_BOLD}" "$C_RESET" "$rc" >&2
    printf 'The target may still be mounted at /mnt.\n' >&2
    printf 'Inspect with:\n' >&2
    printf '  mount | grep /mnt\n' >&2
    printf '  cryptsetup status cryptroot\n' >&2
    printf 'To retry, first run:\n' >&2
    printf '  umount -R /mnt && cryptsetup close cryptroot\n' >&2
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
lsblk -dpo NAME,SIZE,MODEL
echo

while :; do
    ask DISK "Target disk (e.g. /dev/nvme0n1)"
    [[ $DISK == /dev/* && -b $DISK ]] || { warn "not a block device: $DISK"; continue; }
    [[ $(lsblk -ndo TYPE "$DISK" 2>/dev/null) == disk ]] \
        || { warn "not a whole disk: $DISK"; continue; }

    if lsblk -nro MOUNTPOINT "$DISK" 2>/dev/null | grep -q '[^[:space:]]'; then
        warn "$DISK (or one of its partitions) is mounted"; continue
    fi
    if swapon --show=NAME --noheadings 2>/dev/null | grep -q "^${DISK}"; then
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

ask FULLNAME "Full name (optional)" "$USERNAME"

ask TIMEZONE "Timezone (e.g. Europe/Berlin)" "UTC"
[[ $TIMEZONE != *..* && -e "/usr/share/zoneinfo/$TIMEZONE" ]] \
    || die "unknown timezone: $TIMEZONE"

if [[ $ARCH == *-musl ]]; then
    LOCALE=C.UTF-8
else
    ask LOCALE "Locale" "en_US.UTF-8"
fi

ask KEYMAP "Console keymap" "us"

cat <<EOF

${C_BOLD}Summary${C_RESET}
  Disk:      $DISK   ${C_RED}(ALL DATA WILL BE DESTROYED)${C_RESET}
  ESP:       $ESP  (1 GiB, vfat, /boot, unencrypted)
  Root:      $ROOT  (LUKS2 -> ext4, /)
  Hostname:  $HOSTNAME
  User:      $USERNAME ($FULLNAME)
  Timezone:  $TIMEZONE
  Locale:    $LOCALE
  Keymap:    $KEYMAP
  Arch:      $ARCH
  Repo:      $REPO

EOF

read -r -p "Type WIPE to continue: " _confirm || die "aborted"
[[ $_confirm == WIPE ]] || die "aborted"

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
# We build the initramfs from a chroot, so host-only detection would inspect
# the live environment instead of the installed system. Build a generic one.
hostonly="no"
EOF

info "Configuring GRUB kernel command line"
mkdir -p /mnt/etc/default
if [[ -f /mnt/etc/default/grub ]]; then
    sed -i '/^GRUB_CMDLINE_LINUX_DEFAULT=/d' /mnt/etc/default/grub
fi
cat >> /mnt/etc/default/grub <<EOF
GRUB_CMDLINE_LINUX_DEFAULT="root=/dev/mapper/cryptroot rd.luks.uuid=$LUKS_UUID quiet"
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
    useradd -m -G "$_groups" -c "$FULLNAME" -s /bin/bash "$USERNAME"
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
  nmtui                              # connect to Wi-Fi
  sudo xbps-install -S nvidia        # optional: proprietary driver for RTX 3050
  sudo xbps-install -S mesa-dri      # optional: userspace driver for the AMD iGPU

No swap is configured (this installer is intentionally minimal). Add a swapfile
later if you want hibernation.

The EFI System Partition at /boot is unencrypted (the firmware and GRUB must
read the kernel/initramfs from it). Everything else is inside LUKS2.
EOF
