#!/bin/bash
# Automates binding an existing LUKS volume to a TPM2 chip on Ubuntu. Use with caution. 

set -e

if [[ $EUID -ne 0 ]]; then
   echo "[-] This script must be run as root (sudo ./tpm-luks-enroll.sh)." 
   exit 1
fi

LOG_FILE="log.txt"

# Install required TPM dependencies for dracut
echo "[*] Installing required TPM dependencies..."
apt-get update -y
apt-get install -y tpm2-tools libtss2-tcti-device0
echo "[+] Dependencies installed."
echo ""

echo "[*] Locating LUKS device from /etc/crypttab..."
CRYPTTAB_ENTRY=$(grep -v '^#' /etc/crypttab | head -n 1)

if [[ -z "$CRYPTTAB_ENTRY" ]]; then
    echo "[-] No active LUKS entry found in /etc/crypttab. Exiting."
    exit 1
fi

# Extract the block device identifier (2nd column)
LUKS_DEV_ID=$(echo "$CRYPTTAB_ENTRY" | awk '{print $2}')

# Resolve UUID to actual block device path if necessary
if [[ "$LUKS_DEV_ID" == UUID=* ]]; then
    LUKS_DEV=$(blkid -U "${LUKS_DEV_ID#UUID=}")
else
    LUKS_DEV="$LUKS_DEV_ID"
fi

# Fallback in case automatic detection fails
if [[ -z "$LUKS_DEV" || ! -b "$LUKS_DEV" ]]; then
    echo "[-] Could not automatically resolve to a valid block device."
    read -p "Please enter the path to your LUKS partition manually (e.g., /dev/nvme0n1p3): " LUKS_DEV
fi

echo "[+] Found target LUKS partition: $LUKS_DEV"
echo ""

# Enroll the TPM (will prompt for current LUKS password)
echo "[*] Enrolling TPM to PCR 7..."
systemd-cryptenroll "$LUKS_DEV" --tpm2-device=auto --tpm2-pcrs=7
echo "[+] TPM enrollment successful."
echo ""

# Generate Recovery Key and capture output
echo "[*] Generating a recovery key..."
echo "====================================================================="
RECOVERY_OUTPUT=$(systemd-cryptenroll "$LUKS_DEV" --recovery-key)
echo "$RECOVERY_OUTPUT"
echo "====================================================================="

# Extract raw recovery key formatted as 8 blocks of 8 characters
RECOVERY_KEY=$(echo "$RECOVERY_OUTPUT" | grep -oE '([a-z0-9]{8}-){7}[a-z0-9]{8}')
HOSTNAME=$(hostname)

if [[ -n "$RECOVERY_KEY" ]]; then
    echo "${HOSTNAME}: ${RECOVERY_KEY}" >> "$LOG_FILE"
    chmod 600 "$LOG_FILE"
    echo "[+] Saved recovery key to $(pwd)/${LOG_FILE} with restricted permissions."
else
    echo "[-] Warning: Failed to parse the recovery key for the log file."
fi
echo ""

# Update crypttab
echo "[*] Updating /etc/crypttab to use TPM..."
if grep -q "tpm2-device=auto" /etc/crypttab; then
    echo "[+] /etc/crypttab is already configured for TPM. Skipping."
else
    cp /etc/crypttab /etc/crypttab.bak
    # Safely append ,tpm2-device=auto to the options (4th column)
    awk '/^[^#]/ { if ($4 !~ /tpm2-device=auto/) $4=$4",tpm2-device=auto" } { print }' /etc/crypttab.bak > /etc/crypttab
    echo "[+] Backup created at /etc/crypttab.bak and configuration updated."
fi
echo ""

# Rebuild initramfs so the early boot environment knows to check the TPM
echo "[*] Rebuilding initramfs (this will take a moment)..."
update-initramfs -u

echo ""
echo "[+] Done! Your system is configured to unlock automatically via the TPM on the next reboot."
