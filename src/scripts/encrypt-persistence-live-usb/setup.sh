#!/bin/bash
# Creates the encrypted container, copies the home folder into it, checks the
# copy and enables unlocking at boot. The original files are NOT deleted.
#   sudo ./setup.sh                  encrypts the home folder of the user running it
#   sudo HV_SIZE=8G ./setup.sh       other container size (default 20G)
#   sudo HV_SRC=/home/x ./setup.sh   other home folder
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
SIZE=${HV_SIZE:-20G}
SRC=${HV_SRC:-}
CONF=${HV_CONF:-/etc/home-vault.conf}
IMG=${HV_IMG:-/var/lib/home-vault/home.img}
INSTALL=${HV_INSTALL:-yes}         # "no" is only used for testing
NAME=home-vault-setup
TMPMNT=
DONE=no

die() { echo "ERROR: $*" >&2; exit 1; }
cleanup() {
    [ -z "$TMPMNT" ] || { mountpoint -q "$TMPMNT" && umount "$TMPMNT"; rmdir "$TMPMNT"; } || true
    [ ! -e "/dev/mapper/$NAME" ] || cryptsetup close "$NAME" || true
    # Only ever removes the container this run created.
    if [ "$DONE" = no ] && [ "${CREATED:-no}" = yes ]; then
        rm -f "$IMG"; echo "Setup did not finish. The new container was removed; your files are untouched." >&2
    fi
}

[ "$(id -u)" = 0 ] || die "run it with sudo"
for t in cryptsetup mkfs.ext4 e2fsck rsync chvt; do command -v $t >/dev/null || die "$t is missing"; done
if [ -z "$SRC" ]; then
    # Whoever called sudo; from a root shell, the first normal user (uid 1000).
    who=${SUDO_USER:-}
    [ -n "$who" ] && [ "$who" != root ] || who=1000
    SRC=$(getent passwd "$who" | cut -d: -f6) || true
fi
SRC=$(readlink -f -- "$SRC") || true
case "$SRC" in
    ''|/|/root|/home) die "could not find a user's home folder; set it with HV_SRC=/home/name" ;;
esac
[ -d "$SRC" ] || die "$SRC is not a folder"
echo "Home folder to encrypt: $SRC (owner: $(stat -c %U "$SRC"))"

[ ! -e "$IMG" ] || die "$IMG already exists; not touching it"
[ ! -e "/dev/mapper/$NAME" ] || die "/dev/mapper/$NAME is already in use"
! mountpoint -q "$SRC" || die "$SRC is already a separate mount"
if [ "$INSTALL" = yes ] && pgrep -x 'firefox|firefox-bin' >/dev/null; then die "close Firefox first, so its data is copied in a consistent state"; fi

# Adds up real file sizes: du under-reports on the live session's overlay.
need=$(find "$SRC" -xdev -type f -printf '%s\n' | awk '{ s += $1 + 4096 } END { printf "%.0f", s }'); size=$(numfmt --from=iec "$SIZE")
[ $((need * 12 / 10)) -lt "$size" ] || die "$SRC does not fit in $SIZE"
mkdir -p "$(dirname "$IMG")"
[ "$(df -B1 --output=avail "$(dirname "$IMG")" | tail -1)" -gt "$size" ] || die "less than $SIZE free"

echo "Choose a passphrase. It cannot be recovered if you forget it."
echo "The boot prompt uses the US keyboard layout; use plain letters, digits and spaces."
read -rsp "Passphrase (12 characters or more): " P1; echo
read -rsp "Repeat it: " P2; echo
[ "$P1" = "$P2" ] || die "they do not match"
[ ${#P1} -ge 12 ] || die "too short"

trap cleanup EXIT
CREATED=yes
chmod 700 "$(dirname "$IMG")"
(umask 077; truncate -s "$SIZE" "$IMG")
echo "Creating the encrypted container..."
# Key derivation memory is capped at 256 MiB so that it also unlocks on
# computers with little RAM. By default it is sized for this computer.
printf '%s' "$P1" | cryptsetup luksFormat --batch-mode --type luks2 \
    --pbkdf argon2id --pbkdf-memory 262144 --iter-time 3000 --key-file=- "$IMG"
# Opened the way the boot prompt does it, so a mismatch shows up now.
printf '%s\n' "$P1" | cryptsetup open --type luks2 --tries 1 "$IMG" "$NAME"
unset P1 P2
mkfs.ext4 -q -m 0 -L home-vault "/dev/mapper/$NAME"

TMPMNT=$(mktemp -d /run/home-vault.XXXXXX)
mount "/dev/mapper/$NAME" "$TMPMNT"
echo "Copying $SRC..."
rc=0; rsync -aHAXx "$SRC/" "$TMPMNT/" || rc=$?
[ $rc = 0 ] || [ $rc = 24 ] || die "copy failed (rsync $rc)"     # 24 = a file vanished meanwhile
sync
echo "Comparing the contents of every file..."
diffs=$(rsync -aHAXxn --checksum --delete --exclude=/lost+found --itemize-changes "$SRC/" "$TMPMNT/")
if [ -n "$diffs" ]; then
    echo "These changed during the copy (normal for logs and running programs):"
    echo "$diffs"
else
    echo "The copy is identical."
fi
umount "$TMPMNT"
e2fsck -fp "/dev/mapper/$NAME"
cryptsetup close "$NAME"

printf 'MNT=%s\n' "$SRC" > "$CONF"
if [ "$INSTALL" = yes ]; then
    install -m 755 -o root -g root "$HERE/home-vault" /usr/local/sbin/home-vault
    install -m 644 -o root -g root "$HERE/home-vault.service" /etc/systemd/system/home-vault.service
    systemctl daemon-reload
    systemctl enable home-vault.service
fi
DONE=yes
echo
echo "Done. Reboot NOW: anything you save before rebooting goes to the old,"
echo "unencrypted home folder and will not be in the encrypted one."
