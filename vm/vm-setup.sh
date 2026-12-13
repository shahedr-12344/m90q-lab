#!/usr/bin/env bash
# vm-setup.sh - run INSIDE the Kali Hyper-V VM:  sudo bash vm-setup.sh
# Hardens the VM, installs Docker, sets up the targets stack. Safe to re-run.
# KEEP_SSH=1 sudo -E bash vm-setup.sh  -> keeps SSH open to the Windows host only (Hyper-V Default Switch range)
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo"; exit 1; }
USER_NAME="${SUDO_USER:-kali}"
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

echo "== Change the default password for $USER_NAME (kali/kali is public knowledge)"
if passwd -S "$USER_NAME" >/dev/null 2>&1; then passwd "$USER_NAME"; fi

echo "== Grow the root filesystem to fill the disk"
apt-get update
apt-get install -y cloud-guest-utils
ROOT_SRC=$(findmnt -no SOURCE /)
DISK="/dev/$(lsblk -no PKNAME "$ROOT_SRC")"
PART_NUM=$(echo "$ROOT_SRC" | grep -o '[0-9]*$')
growpart "$DISK" "$PART_NUM" || true
resize2fs "$ROOT_SRC" || true

echo "== Full upgrade"
DEBIAN_FRONTEND=noninteractive apt-get -y full-upgrade

echo "== Firewall: nothing inbound"
apt-get install -y ufw
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
if [[ "${KEEP_SSH:-0}" == "1" ]]; then
  ufw allow from 172.16.0.0/12 to any port 22 proto tcp comment 'SSH from Windows host (Default Switch)'
fi
ufw --force enable

echo "== Make sure nothing listens on the network"
if [[ "${KEEP_SSH:-0}" == "1" ]]; then
  systemctl enable ssh
else
  systemctl disable --now ssh 2>/dev/null || true
fi
systemctl disable --now avahi-daemon 2>/dev/null || true

echo "== Docker Engine + compose"
DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io docker-compose
systemctl enable --now docker
usermod -aG docker "$USER_NAME"
# Docker publishes ports by editing iptables directly and bypasses ufw; force loopback-only by default
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "ip": "127.0.0.1",
  "no-new-privileges": true,
  "live-restore": true,
  "log-driver": "local"
}
EOF
systemctl restart docker

echo "== Atomic Red Team definitions (for planning; run Windows atomics in Windows Sandbox, not here)"
[[ -d /opt/atomic-red-team ]] || git clone --depth 1 https://github.com/redcanaryco/atomic-red-team.git /opt/atomic-red-team

echo "== Extra tool sets (most tools are already in Kali)"
DEBIAN_FRONTEND=noninteractive apt-get install -y seclists || true

echo
echo "Done. Reboot, then:"
echo "  cd $REPO_DIR/vm && docker-compose -f targets-compose.yml up -d    # practice targets"
echo "  Juice Shop: http://127.0.0.1:3000   DVWA: http://127.0.0.1:8081"
echo "Then shut down and take the '01-clean' checkpoint from Windows."
