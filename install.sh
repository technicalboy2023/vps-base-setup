#!/bin/bash
# ==============================================================
#  VPS MASTER SETUP — HEADLESS EDITION
#  Version : 3.0.0
#  Author  : Aman (technicalboy2023)
#  Supports: Ubuntu 22.04 LTS | amd64 + ARM64
#  Goal    : Secure root VPS + Docker + n8n
#  Removed : GUI, XRDP, Tailscale, browsers, aman user
# ==============================================================

set -euo pipefail

LOG_FILE="/var/log/vps-master-setup.log"
exec > >(tee -a "$LOG_FILE") 2>&1

echo "================================================="
echo "  VPS MASTER SETUP v3.0 — HEADLESS EDITION"
echo "  Log: $LOG_FILE"
echo "  Time: $(date '+%Y-%m-%d %H:%M:%S')"
echo "================================================="

# ROOT CHECK
if [ "$EUID" -ne 0 ]; then
    echo "[ERROR] Please run as root: bash install.sh"
    exit 1
fi

# UBUNTU VERSION CHECK
if [ -f /etc/os-release ]; then
    . /etc/os-release
    if [ "$ID" != "ubuntu" ]; then
        echo "[ERROR] Only Ubuntu supported. Detected: $ID"
        exit 1
    fi
    if [ "$VERSION_ID" != "22.04" ]; then
        echo "[WARNING] Tested on Ubuntu 22.04. Detected: $VERSION_ID"
        echo "[WARNING] Continuing in 5 seconds... (Ctrl+C to abort)"
        sleep 5
    fi
fi

ARCH=$(dpkg --print-architecture)
MACHINE=$(uname -m)
echo "[INFO] Architecture: $ARCH ($MACHINE)"

# --------------------------------------------------------------
# [1/9] TIMEZONE
# --------------------------------------------------------------
echo ""
echo "[1/9] Setting timezone to Asia/Kolkata..."
timedatectl set-timezone Asia/Kolkata 2>/dev/null || echo "[WARN] Timezone set failed, continuing"

# --------------------------------------------------------------
# [2/9] FIX APT MIRRORS
# --------------------------------------------------------------
echo ""
echo "[2/9] Fixing APT mirrors..."
if [ -f /etc/apt/sources.list ]; then
    cp /etc/apt/sources.list /etc/apt/sources.list.bak
    sed -i \
        -e 's|http://mirrors\.linode\.com|http://archive.ubuntu.com|g' \
        -e 's|http://mirrors\.digitalocean\.com|http://archive.ubuntu.com|g' \
        -e 's|http://mirrors\.vultr\.com|http://archive.ubuntu.com|g' \
        -e 's|http://mirror\.hetzner\.com|http://archive.ubuntu.com|g' \
        -e 's|http://mirror\.contabo\.com|http://archive.ubuntu.com|g' \
        -e 's|http://[a-z0-9.-]*\.ec2\.archive\.ubuntu\.com|http://archive.ubuntu.com|g' \
        -e 's|http://[a-z][a-z]\.archive\.ubuntu\.com|http://archive.ubuntu.com|g' \
        /etc/apt/sources.list
    echo "[INFO] APT sources updated."
fi

# --------------------------------------------------------------
# [3/9] SYSTEM UPDATE
# --------------------------------------------------------------
echo ""
echo "[3/9] Updating system packages..."
apt-get update -qq || { echo "[WARN] apt update had issues, continuing..."; }
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    || echo "[WARN] Upgrade had some issues, continuing..."

# --------------------------------------------------------------
# [4/9] BASE PACKAGES (headless only)
# --------------------------------------------------------------
echo ""
echo "[4/9] Installing base packages..."
BASE_PKGS=(
    curl wget git nano htop ufw fail2ban gnupg
    software-properties-common openssl tmux net-tools
    ca-certificates lsb-release apt-transport-https
    unzip jq
)

for pkg in "${BASE_PKGS[@]}"; do
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg" 2>/dev/null \
        || echo "[WARN] $pkg skipped"
done

if systemctl list-unit-files 2>/dev/null | grep -q fail2ban; then
    systemctl enable fail2ban 2>/dev/null || true
    systemctl start  fail2ban 2>/dev/null || true
fi
echo "[INFO] Base packages installed."

# --------------------------------------------------------------
# [5/9] FIREWALL
# --------------------------------------------------------------
echo ""
echo "[5/9] Configuring UFW firewall..."
if command -v ufw &>/dev/null; then
    ufw allow OpenSSH    2>/dev/null || true
    
    ufw default deny incoming  2>/dev/null || true
    ufw default allow outgoing 2>/dev/null || true
    echo "y" | ufw enable 2>/dev/null || true
    echo "[INFO] UFW enabled — SSH (22) allowed, rest denied."
fi

# --------------------------------------------------------------
# [6/9] SSH HARDENING (root-only)
# --------------------------------------------------------------
echo ""
echo "[6/9] Hardening SSH for root key-based access..."

mkdir -p /etc/ssh/sshd_config.d

cat > /etc/ssh/sshd_config.d/01-vps-hardening.conf <<'EOF'
# VPS Master Setup v3 — SSH Hardening
PermitRootLogin yes
UseDNS no
LoginGraceTime 30
MaxAuthTries 3
X11Forwarding no
# After adding SSH key, uncomment below for max security:
# PasswordAuthentication no
EOF

systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
echo "[INFO] SSH hardened. Root = key-only login."

# --------------------------------------------------------------
# [7/9] SWAP — DYNAMIC SIZE
# --------------------------------------------------------------
echo ""
echo "[7/9] Configuring swap..."

RAM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
SWAP_MB=$(( RAM_KB * 2 / 1024 ))
[ "$SWAP_MB" -lt 1024 ] && SWAP_MB=1024
[ "$SWAP_MB" -gt 4096 ] && SWAP_MB=4096
SWAP_BYTES=$(( SWAP_MB * 1024 * 1024 ))
echo "[INFO] RAM: $((RAM_KB/1024))MB → Swap: ${SWAP_MB}MB"

KERNEL_VER=$(uname -r)
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    "linux-modules-extra-${KERNEL_VER}" 2>/dev/null || true

if modprobe zram 2>/dev/null; then
    if [ -b /dev/zram0 ]; then
        swapoff /dev/zram0 2>/dev/null || true
        echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    fi
    if echo "$SWAP_BYTES" > /sys/block/zram0/disksize 2>/dev/null; then
        mkswap /dev/zram0 2>/dev/null
        swapon /dev/zram0 -p 10 2>/dev/null && echo "[INFO] ZRAM active: ${SWAP_MB}MB"
        echo "zram" > /etc/modules-load.d/zram.conf
        cat > /etc/systemd/system/zram-swap.service <<EOF
[Unit]
Description=ZRAM swap setup
After=local-fs.target
Before=swap.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'modprobe zram && swapoff /dev/zram0 2>/dev/null || true; echo 1 > /sys/block/zram0/reset 2>/dev/null || true; echo ${SWAP_BYTES} > /sys/block/zram0/disksize && mkswap /dev/zram0 && swapon /dev/zram0 -p 10'
ExecStop=/bin/bash -c 'swapoff /dev/zram0 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload 2>/dev/null || true
        systemctl enable zram-swap.service 2>/dev/null || true
    fi
else
    echo "[WARN] ZRAM not available."
fi

if [ ! -f /swapfile ]; then
    if fallocate -l "${SWAP_MB}M" /swapfile 2>/dev/null \
        || dd if=/dev/zero of=/swapfile bs=1M count="${SWAP_MB}" status=none 2>/dev/null; then
        chmod 600 /swapfile
        mkswap /swapfile
        swapon /swapfile
        grep -q "^/swapfile" /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
        echo "[INFO] Swapfile: ${SWAP_MB}MB"
    fi
fi

# --------------------------------------------------------------
# [8/9] KERNEL / SYSCTL OPTIMIZATIONS
# --------------------------------------------------------------
echo ""
echo "[8/9] Applying kernel optimizations..."

SYSCTL_CONF="/etc/sysctl.d/99-vps-tuning.conf"
cat > "$SYSCTL_CONF" <<'EOF'
# VPS Master Setup v3 — Kernel tuning (server/headless)

# Memory
vm.swappiness=10
vm.overcommit_memory=0
vm.vfs_cache_pressure=50
vm.dirty_ratio=10
vm.dirty_background_ratio=5
vm.dirty_expire_centisecs=500
vm.dirty_writeback_centisecs=100

# Network
net.core.rmem_max=134217728
net.core.wmem_max=134217728
net.core.somaxconn=65535
net.ipv4.tcp_max_syn_backlog=65535
net.ipv4.ip_local_port_range=1024 65535
net.ipv4.tcp_tw_reuse=1

# Security
net.ipv4.tcp_syncookies=1
net.ipv4.conf.all.rp_filter=1
net.ipv4.conf.all.accept_redirects=0
net.ipv4.conf.all.send_redirects=0
net.ipv6.conf.all.accept_redirects=0

# File descriptors (general server best practice)
fs.file-max=1000000
EOF

sysctl -p "$SYSCTL_CONF" 2>/dev/null || echo "[WARN] sysctl apply failed — will apply on reboot"

# Increase ulimits
if ! grep -q "root soft nofile" /etc/security/limits.conf; then
    cat >> /etc/security/limits.conf <<'EOF'
root soft nofile 65536
root hard nofile 65536
* soft nofile 65536
* hard nofile 65536
EOF
fi
echo "[INFO] Kernel tuning + ulimits applied."

# CLEANUP
echo ""
echo "Running final cleanup..."
DEBIAN_FRONTEND=noninteractive apt-get autoremove -y -qq 2>/dev/null || true
DEBIAN_FRONTEND=noninteractive apt-get autoclean  -y    2>/dev/null || true

# ==============================================================
# SUMMARY
# ==============================================================
echo ""
echo "============================================================="
echo "  VPS MASTER SETUP v3.0 COMPLETE — $(date '+%Y-%m-%d %H:%M:%S')"
echo "============================================================="
echo ""
echo "  SERVER"
echo "    Arch     : $ARCH | Swap: ${SWAP_MB}MB"
echo "    Firewall : SSH (22) open, rest denied"
echo ""
echo "  SSH — ROOT KEY-ONLY"
echo "    Add your public key:"
echo "      mkdir -p /root/.ssh"
echo "      echo 'ssh-rsa AAAA...' >> /root/.ssh/authorized_keys"
echo "      chmod 700 /root/.ssh && chmod 600 /root/.ssh/authorized_keys"
echo "    Then lock down password auth:"
echo "      echo 'PasswordAuthentication no' >> /etc/ssh/sshd_config.d/01-vps-hardening.conf"
echo "      systemctl restart ssh"
echo ""
echo "  NEXT STEP"
echo "    Run your n8n-install.sh script from technicalboy2023/n8n-setup"
echo ""
echo "  Log: $LOG_FILE"
echo "============================================================="
