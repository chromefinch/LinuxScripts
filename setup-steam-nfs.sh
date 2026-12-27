#!/usr/bin/env bash
# ==============================================================================
# setup-steam-nfs.sh
# Configures an NFSv4 Steam library mount with local btrfs bind mounts for
# shadercache and compatdata (isolating GPU-specific shaders/prefixes across
# mixed NVIDIA/AMD Linux gaming machines) and chattr +i dead-mount protection.
#
# ------------------------------------------------------------------------------
# FIXING NESTED "SteamLibrary" SUBFOLDERS (IF STEAM CREATED ONE):
# When adding a drive via Steam -> Settings -> Storage -> Add Drive, Steam
# creates a SteamLibrary/ subfolder unless libraryfolder.vdf exists at the root.
# If that happens, Steam bypasses the local shadercache/compatdata bind mounts.
#
# To fix:
#   1. Shut down Steam:
#        steam -shutdown
#   2. Check if Steam downloaded anything into SteamLibrary:
#        ls -la <MOUNT_POINT>/SteamLibrary/steamapps/common
#      (Move any kept games to <MOUNT_POINT>/steamapps/common/ and their
#      appmanifest_*.acf files to <MOUNT_POINT>/steamapps/ first.)
#   3. Move libraryfolder.vdf to the mount root and remove SteamLibrary:
#        mv <MOUNT_POINT>/SteamLibrary/libraryfolder.vdf <MOUNT_POINT>/
#        rm -rf <MOUNT_POINT>/SteamLibrary
#   4. Update Steam's local library config:
#        nano ~/.local/share/Steam/steamapps/libraryfolders.vdf
#      Change "<MOUNT_POINT>/SteamLibrary" to "<MOUNT_POINT>".
#   5. Launch Steam, start a game, and verify local prefix creation:
#        ls -la ~/.local/share/steam-local/compatdata
# ==============================================================================

set -euo pipefail

# Defaults (no hardcoded network or path data)
DEFAULT_USER="${SUDO_USER:-}"
CURRENT_DIR="$(realpath "$PWD")"

TARGET_USER=""
NAS_IP=""
NFS_EXPORT=""
MOUNT_POINT=""
LOCAL_DIR=""
DRY_RUN=false
NON_INTERACTIVE=false

usage() {
    local exit_code="${1:-0}"
    cat <<EOF
Usage: sudo $0 [OPTIONS]

Configures an NFSv4 Steam library mount with local bind mounts for
shadercache and compatdata in /etc/fstab.

Options:
  -u, --user USER          Target Linux username (default: \$SUDO_USER)
  -s, --server IP          NAS IP or hostname (prompted if omitted)
  -e, --export PATH        NFS export path on NAS (prompted if omitted)
  -m, --mount PATH         Local mount point (prompted; defaults to CWD if safe)
  -l, --local-dir PATH     Local cache base dir (default: <home>/.local/share/steam-local)
  -n, --dry-run            Print planned changes without modifying the system
  -y, --non-interactive    Use flags/inferred defaults without prompting
  -h, --help               Show this help message

Example:
  sudo $0 -u gamer -s 192.0.2.10 -e /mnt/pool/SteamLibrary -m /var/home/gamer/SteamNAS
EOF
    exit "$exit_code"
}

require_arg() {
    if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "Error: Option '$1' requires an argument." >&2
        usage 1
    fi
}

is_protected_path() {
    local p="$1"
    local home_dir="$2"
    case "$p" in
        /|/home|/var|/var/home|/root|/etc|/usr|/boot|"$home_dir")
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# Parse flags
while [[ $# -gt 0 ]]; do
    case "$1" in
        -u|--user)            require_arg "$@"; TARGET_USER="$2"; shift 2 ;;
        -s|--server)          require_arg "$@"; NAS_IP="$2"; shift 2 ;;
        -e|--export)          require_arg "$@"; NFS_EXPORT="$2"; shift 2 ;;
        -m|--mount)           require_arg "$@"; MOUNT_POINT="$2"; shift 2 ;;
        -l|--local-dir)       require_arg "$@"; LOCAL_DIR="$2"; shift 2 ;;
        -n|--dry-run)         DRY_RUN=true; shift ;;
        -y|--non-interactive) NON_INTERACTIVE=true; shift ;;
        -h|--help)            usage 0 ;;
        *)                    echo "Error: Unknown option '$1'" >&2; usage 1 ;;
    esac
done

# Pre-flight: root check
if [[ "$EUID" -ne 0 && "$DRY_RUN" == false ]]; then
    echo "Error: Run as root (e.g., sudo $0 ...)" >&2
    exit 1
fi

# Interactive prompt for user first so we can resolve USER_HOME before mount prompt
if [[ "$NON_INTERACTIVE" == false && -t 0 ]]; then
    if [[ -z "$TARGET_USER" ]]; then
        read -rp "Target Linux username [${DEFAULT_USER}]: " input_user
        TARGET_USER="${input_user:-$DEFAULT_USER}"
    fi
else
    TARGET_USER="${TARGET_USER:-$DEFAULT_USER}"
fi

if [[ -z "$TARGET_USER" ]] || ! id "$TARGET_USER" &>/dev/null; then
    echo "Error: Valid target user required (-u <username>)." >&2
    exit 1
fi

# Resolve real home directory (handles Bazzite's /home -> /var/home symlink)
USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
USER_HOME="$(realpath "$USER_HOME")"
USER_GROUP="$(id -gn "$TARGET_USER")"

# Only suggest CURRENT_DIR as default mount point if it is not a protected directory
DEFAULT_MOUNT=""
if ! is_protected_path "$CURRENT_DIR" "$USER_HOME"; then
    DEFAULT_MOUNT="$CURRENT_DIR"
fi

# Interactive prompts for remaining unspecified values
if [[ "$NON_INTERACTIVE" == false && -t 0 ]]; then
    if [[ -z "$NAS_IP" ]]; then
        read -rp "NFS server IP/hostname: " NAS_IP
    fi
    if [[ -z "$NFS_EXPORT" ]]; then
        if [[ -n "$NAS_IP" ]] && command -v showmount >/dev/null 2>&1; then
            echo "Querying exports on ${NAS_IP}..."
            if ! timeout 5 showmount -e "$NAS_IP"; then
                echo "Warning: 'showmount -e ${NAS_IP}' failed or timed out (NFSv3/rpcbind may be disabled). Enter the path manually."
            fi
        fi
        read -rp "NFS export path on server (e.g., /mnt/pool/Steam): " NFS_EXPORT
    fi
    if [[ -z "$MOUNT_POINT" ]]; then
        if [[ -n "$DEFAULT_MOUNT" ]]; then
            read -rp "Local mount folder [${DEFAULT_MOUNT}]: " input_mount
            MOUNT_POINT="${input_mount:-$DEFAULT_MOUNT}"
        else
            read -rp "Local mount folder (must be a dedicated subfolder, e.g., ${USER_HOME}/SteamNAS): " MOUNT_POINT
        fi
    fi
else
    MOUNT_POINT="${MOUNT_POINT:-$DEFAULT_MOUNT}"
fi

# Validate required inputs
if [[ -z "$NAS_IP" || -z "$NFS_EXPORT" ]]; then
    echo "Error: NAS IP (-s) and NFS export path (-e) are required." >&2
    exit 1
fi

if [[ -z "$MOUNT_POINT" ]]; then
    echo "Error: Local mount folder (-m) is required." >&2
    exit 1
fi

MOUNT_POINT="$(realpath -m "$MOUNT_POINT")"
LOCAL_DIR="${LOCAL_DIR:-$USER_HOME/.local/share/steam-local}"
LOCAL_DIR="$(realpath -m "$LOCAL_DIR")"

# Normalize trailing slashes (except root "/")
if [[ "$MOUNT_POINT" != "/" ]]; then MOUNT_POINT="${MOUNT_POINT%/}"; fi
if [[ "$LOCAL_DIR" != "/" ]]; then LOCAL_DIR="${LOCAL_DIR%/}"; fi

# Safeguard 1: Refuse protected system or home directories
if is_protected_path "$MOUNT_POINT" "$USER_HOME"; then
    echo "Error: Refusing to mount over protected directory '$MOUNT_POINT'. Use a dedicated subfolder (e.g., ${USER_HOME}/SteamNAS)." >&2
    exit 1
fi

# Safeguard 2: Refuse non-empty local directories that are not already mounted
if [[ -d "$MOUNT_POINT" ]] && ! mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
    if [[ -n "$(ls -A "$MOUNT_POINT" 2>/dev/null)" ]]; then
        echo "Error: '$MOUNT_POINT' is not currently mounted and already contains files. Empty it or choose a dedicated folder." >&2
        exit 1
    fi
fi

SHADER_TARGET="${MOUNT_POINT}/steamapps/shadercache"
COMPAT_TARGET="${MOUNT_POINT}/steamapps/compatdata"

NFS_LINE="${NAS_IP}:${NFS_EXPORT} ${MOUNT_POINT} nfs4 rw,vers=4.2,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2,noatime,_netdev,x-systemd.automount,nofail 0 0"
SHADER_LINE="${LOCAL_DIR}/shadercache ${SHADER_TARGET} none bind,x-systemd.requires-mounts-for=${MOUNT_POINT},nofail 0 0"
COMPAT_LINE="${LOCAL_DIR}/compatdata ${COMPAT_TARGET} none bind,x-systemd.requires-mounts-for=${MOUNT_POINT},nofail 0 0"

if [[ "$DRY_RUN" == true ]]; then
    echo "[DRY RUN] User:        $TARGET_USER ($USER_HOME)"
    echo "[DRY RUN] NAS Export:  ${NAS_IP}:${NFS_EXPORT}"
    echo "[DRY RUN] Mount Point: $MOUNT_POINT (will set chattr +i when unmounted)"
    echo "[DRY RUN] Local Cache: $LOCAL_DIR"
    echo "[DRY RUN] Planned /etc/fstab entries:"
    echo "  $NFS_LINE"
    echo "  $SHADER_LINE"
    echo "  $COMPAT_LINE"
    exit 0
fi

# Pre-flight: abort if Steam is running for the target user
if pgrep -u "$TARGET_USER" -x steam >/dev/null 2>&1; then
    echo "Error: Steam is currently running for '$TARGET_USER'. Close it first (steam -shutdown)." >&2
    exit 1
fi

# Pre-flight: verify NFS TCP port 2049 is reachable before modifying fstab
if ! timeout 3 bash -c "</dev/tcp/${NAS_IP}/2049" 2>/dev/null; then
    echo "Error: Cannot reach NFS port 2049 on ${NAS_IP}. Check network/VLAN or NAS NFS service." >&2
    exit 1
fi

# Prepare local cache directories
mkdir -p "$LOCAL_DIR/shadercache" "$LOCAL_DIR/compatdata"
chown -R "${TARGET_USER}:${USER_GROUP}" "$LOCAL_DIR"

# Tear down child bind mounts first, then parent NFS mount/automount
for sub in "$SHADER_TARGET" "$COMPAT_TARGET"; do
    sub_unit="$(systemd-escape --path --suffix=mount "$sub")"
    systemctl stop "$sub_unit" 2>/dev/null || true
    if mountpoint -q "$sub" 2>/dev/null; then
        umount "$sub"
    fi
done

UNIT_BASE="$(systemd-escape --path "$MOUNT_POINT")"
systemctl stop "${UNIT_BASE}.automount" "${UNIT_BASE}.mount" 2>/dev/null || true
if mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
    umount "$MOUNT_POINT"
fi

# Create mount point, set ownership, and lock with chattr +i to block writes if unmounted
if [[ -d "$MOUNT_POINT" ]] && command -v chattr >/dev/null 2>&1; then
    chattr -i "$MOUNT_POINT" 2>/dev/null || true
fi

mkdir -p "$MOUNT_POINT"
chown "${TARGET_USER}:${USER_GROUP}" "$MOUNT_POINT"

if command -v chattr >/dev/null 2>&1; then
    if chattr +i "$MOUNT_POINT" 2>/dev/null; then
        echo "Locked unmounted directory with chattr +i: $MOUNT_POINT"
    else
        echo "Warning: Could not set chattr +i on $MOUNT_POINT (filesystem may not support it)." >&2
    fi
else
    echo "Warning: 'chattr' not found; skipping dead-mount write protection." >&2
fi

# Backup /etc/fstab
BACKUP="/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
cp /etc/fstab "$BACKUP"
echo "Backed up /etc/fstab to $BACKUP"

# Ensure /etc/fstab ends with a newline before appending
if [[ -s /etc/fstab && "$(tail -c 1 /etc/fstab | wc -l)" -eq 0 ]]; then
    printf '\n' >> /etc/fstab
fi

escape_regex() {
    printf '%s' "$1" | sed 's/[][\.^$*+?(){}|/]/\\&/g'
}

append_if_missing() {
    local target="$1"
    local line="$2"
    local escaped_target
    escaped_target="$(escape_regex "$target")"
    if grep -qE "^[[:space:]]*[^#[:space:]]+[[:space:]]+${escaped_target}([[:space:]]|\$)" /etc/fstab; then
        echo "Skipping (already in /etc/fstab): $target"
    else
        echo "$line" >> /etc/fstab
        echo "Added to /etc/fstab: $target"
    fi
}

append_if_missing "$MOUNT_POINT" "$NFS_LINE"
append_if_missing "$SHADER_TARGET" "$SHADER_LINE"
append_if_missing "$COMPAT_TARGET" "$COMPAT_LINE"

# Check for actual fstab syntax/parse errors (ignoring Bazzite's /home -> /var/home warning)
VERIFY_OUT="$(findmnt --verify --tab-file /etc/fstab 2>&1 || true)"
if grep -q "parse error at line" <<< "$VERIFY_OUT"; then
    echo "Error: /etc/fstab parse error detected. Restoring backup." >&2
    cp "$BACKUP" /etc/fstab
    systemctl daemon-reload
    exit 1
fi

# Reload systemd, start automount, and trigger the NFS mount
systemctl daemon-reload
systemctl start "${UNIT_BASE}.automount"

if ! ls "$MOUNT_POINT" >/dev/null 2>&1 || ! mountpoint -q "$MOUNT_POINT"; then
    echo "Error: NFS share failed to mount at $MOUNT_POINT. Check 'systemctl status ${UNIT_BASE}.mount' and NAS export permissions." >&2
    exit 1
fi

# Ensure bind target directories exist on the share, then apply bind mounts
mkdir -p "$SHADER_TARGET" "$COMPAT_TARGET"
mount "$SHADER_TARGET"
mount "$COMPAT_TARGET"

# Sanity checks for Steam library layout
if [[ -d "${MOUNT_POINT}/SteamLibrary" ]]; then
    echo ""
    echo "Warning: Detected nested '${MOUNT_POINT}/SteamLibrary' folder."
    echo "See the comment block at the top of this script to consolidate it so Steam uses the local bind mounts."
fi

if [[ ! -f "${MOUNT_POINT}/libraryfolder.vdf" ]]; then
    echo ""
    echo "Note: '${MOUNT_POINT}/libraryfolder.vdf' not found. Add this drive in Steam once and move libraryfolder.vdf to '${MOUNT_POINT}/' if Steam creates a SteamLibrary subfolder."
fi

# Verification
echo ""
echo "Active mount layout:"
findmnt -o TARGET,FSTYPE,SOURCE -T "${MOUNT_POINT}/steamapps/common" 2>/dev/null || findmnt -o TARGET,FSTYPE,SOURCE -T "$MOUNT_POINT"
findmnt -o TARGET,FSTYPE,SOURCE -T "$SHADER_TARGET"
findmnt -o TARGET,FSTYPE,SOURCE -T "$COMPAT_TARGET"
