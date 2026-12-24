#!/usr/bin/env bash
set -euo pipefail

# Defaults
TARGET_USER="${SUDO_USER:-}"
NAS_IP="192.168.19.25"
NFS_EXPORT="/mnt/warp/Steam/DirectX"
MOUNT_POINT=""
LOCAL_DIR=""
DRY_RUN=false

usage() {
    cat <<EOF
Usage: sudo $0 [OPTIONS]

Configures an NFSv4 Steam library mount with local bind mounts for
shadercache and compatdata in /etc/fstab.

Options:
  -u, --user USER          Target Linux username (default: \$SUDO_USER)
  -s, --server IP          NAS IP or hostname (default: $NAS_IP)
  -e, --export PATH        NFS export path on NAS (default: $NFS_EXPORT)
  -m, --mount PATH         Local mount point (default: <home>/DirectX)
  -l, --local-dir PATH     Local cache base dir (default: <home>/.local/share/steam-local)
  -n, --dry-run            Print planned changes without modifying the system
  -h, --help               Show this help message

Example:
  sudo $0 -u chromefinch -s <IP> -e /mnt/warp/Steam/DirectX
EOF
    exit 0
}

# Parse flags
while [[ $# -gt 0 ]]; do
    case "$1" in
        -u|--user)      TARGET_USER="$2"; shift 2 ;;
        -s|--server)    NAS_IP="$2"; shift 2 ;;
        -e|--export)    NFS_EXPORT="$2"; shift 2 ;;
        -m|--mount)     MOUNT_POINT="$2"; shift 2 ;;
        -l|--local-dir) LOCAL_DIR="$2"; shift 2 ;;
        -n|--dry-run)   DRY_RUN=true; shift ;;
        -h|--help)      usage ;;
        *)              echo "Error: Unknown option '$1'" >&2; usage ;;
    esac
done

# Pre-flight checks
if [[ "$EUID" -ne 0 && "$DRY_RUN" == false ]]; then
    echo "Error: Run as root (e.g., sudo $0 ...)" >&2
    exit 1
fi

if [[ -z "$TARGET_USER" ]] || ! id "$TARGET_USER" &>/dev/null; then
    echo "Error: Valid target user required (-u <username>)." >&2
    exit 1
fi

# Resolve real home directory (handles Bazzite's /home -> /var/home symlink)
USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
USER_HOME="$(realpath "$USER_HOME")"
USER_GROUP="$(id -gn "$TARGET_USER")"

MOUNT_POINT="${MOUNT_POINT:-$USER_HOME/DirectX}"
LOCAL_DIR="${LOCAL_DIR:-$USER_HOME/.local/share/steam-local}"

# Strip trailing slashes for consistent fstab matching
MOUNT_POINT="${MOUNT_POINT%/}"
LOCAL_DIR="${LOCAL_DIR%/}"

NFS_LINE="${NAS_IP}:${NFS_EXPORT} ${MOUNT_POINT} nfs4 rw,vers=4.2,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2,noatime,_netdev,x-systemd.automount,nofail 0 0"
SHADER_LINE="${LOCAL_DIR}/shadercache ${MOUNT_POINT}/steamapps/shadercache none bind,x-systemd.requires-mounts-for=${MOUNT_POINT},nofail 0 0"
COMPAT_LINE="${LOCAL_DIR}/compatdata ${MOUNT_POINT}/steamapps/compatdata none bind,x-systemd.requires-mounts-for=${MOUNT_POINT},nofail 0 0"

if [[ "$DRY_RUN" == true ]]; then
    echo "[DRY RUN] User:        $TARGET_USER ($USER_HOME)"
    echo "[DRY RUN] Mount Point: $MOUNT_POINT"
    echo "[DRY RUN] Local Cache: $LOCAL_DIR"
    echo "[DRY RUN] Planned /etc/fstab entries:"
    echo "  $NFS_LINE"
    echo "  $SHADER_LINE"
    echo "  $COMPAT_LINE"
    exit 0
fi

# Create local directories
mkdir -p "$MOUNT_POINT" "$LOCAL_DIR/shadercache" "$LOCAL_DIR/compatdata"
chown -R "${TARGET_USER}:${USER_GROUP}" "$LOCAL_DIR"

# Only chown the mount point if it is not already mounted (avoids NFS root_squash EPERM)
if ! mountpoint -q "$MOUNT_POINT"; then
    chown "${TARGET_USER}:${USER_GROUP}" "$MOUNT_POINT"
fi

# Backup /etc/fstab
BACKUP="/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
cp /etc/fstab "$BACKUP"
echo "Backed up /etc/fstab to $BACKUP"

append_if_missing() {
    local target="$1"
    local line="$2"
    if grep -qE "^[^#]*[[:space:]]${target}[[:space:]]" /etc/fstab; then
        echo "Skipping (already in /etc/fstab): $target"
    else
        echo "$line" >> /etc/fstab
        echo "Added to /etc/fstab: $target"
    fi
}

append_if_missing "$MOUNT_POINT" "$NFS_LINE"
append_if_missing "${MOUNT_POINT}/steamapps/shadercache" "$SHADER_LINE"
append_if_missing "${MOUNT_POINT}/steamapps/compatdata" "$COMPAT_LINE"

# Check for actual fstab syntax/parse errors (ignoring Bazzite's /home -> /var/home warning)
VERIFY_OUT="$(findmnt --verify --tab-file /etc/fstab 2>&1 || true)"
if grep -q "parse error at line" <<< "$VERIFY_OUT"; then
    echo "Error: /etc/fstab parse error detected. Restoring backup." >&2
    cp "$BACKUP" /etc/fstab
    exit 1
fi

# Reload systemd and start the NFS automount
systemctl daemon-reload
UNIT_NAME="$(systemd-escape --path --suffix=automount "$MOUNT_POINT")"
systemctl restart "$UNIT_NAME"

# Trigger automount and ensure bind targets exist on the share
ls "$MOUNT_POINT" >/dev/null
mkdir -p "${MOUNT_POINT}/steamapps/shadercache" "${MOUNT_POINT}/steamapps/compatdata"

# Apply bind mounts
mount -a

# Verification
echo ""
echo "Active mount layout:"
findmnt -o TARGET,FSTYPE,SOURCE -T "${MOUNT_POINT}/steamapps/common" 2>/dev/null || findmnt -o TARGET,FSTYPE,SOURCE -T "$MOUNT_POINT"
findmnt -o TARGET,FSTYPE,SOURCE -T "${MOUNT_POINT}/steamapps/shadercache"
findmnt -o TARGET,FSTYPE,SOURCE -T "${MOUNT_POINT}/steamapps/compatdata"
