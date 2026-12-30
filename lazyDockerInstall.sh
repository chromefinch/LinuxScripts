#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Please run this script with sudo: sudo $0"
  exit 1
fi

TARGET_USER="${SUDO_USER:-$USER}"

# Source OS info
# shellcheck source=/dev/null
. /etc/os-release

case "$ID" in
  ubuntu)
    DOCKER_DISTRO="ubuntu"
    DOCKER_CODENAME="$VERSION_CODENAME"
    ;;
  debian)
    DOCKER_DISTRO="debian"
    DOCKER_CODENAME="$VERSION_CODENAME"
    ;;
  kali)
    # Docker does not host a Kali repo; use current Debian stable (13 = trixie)
    DOCKER_DISTRO="debian"
    DOCKER_CODENAME="trixie"
    ;;
  *)
    echo "Unsupported OS: $ID"
    exit 1
    ;;
esac

echo "Detected $ID -> using Docker repo: $DOCKER_DISTRO ($DOCKER_CODENAME)"

echo "1. Installing prerequisites..."
apt-get update -qq
apt-get install -y -qq ca-certificates curl

echo "2. Adding Docker's official GPG key..."
install -m 0755 -d /etc/apt/keyrings
curl -fsSL "https://download.docker.com/linux/${DOCKER_DISTRO}/gpg" -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

echo "3. Adding Docker repository to Apt sources..."
ARCH="$(dpkg --print-architecture)"
echo \
  "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${DOCKER_DISTRO} ${DOCKER_CODENAME} stable" | \
  tee /etc/apt/sources.list.d/docker.list > /dev/null

echo "4. Installing Docker Engine and plugins..."
apt-get update -qq
apt-get install -y -qq \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

echo "5. Enabling and starting Docker service..."
systemctl enable --now docker

echo "6. Adding '$TARGET_USER' to the docker group..."
usermod -aG docker "$TARGET_USER"

echo "7. Verifying installation..."
docker --version
docker compose version
systemctl is-active --quiet docker && echo "Docker service is running."

echo ""
echo "Done! Log out and back in (or run 'newgrp docker') to use Docker without sudo."
