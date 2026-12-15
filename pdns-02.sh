#!/bin/bash

set -euo pipefail

# ==========================================
# 1. Verify Root Access
# ==========================================

if [ "$EUID" -ne 0 ]; then
    echo "Please execute this script using sudo."
    exit 1
fi

# ==========================================
# 2. Define Lab Parameters
# ==========================================

PRIMARY_IP="192.168.0.10"
SECONDARY_IP="192.168.0.20"
DNSDIST_IP="192.168.0.5"
CLIENT_IP="192.168.0.100"

DOMAIN="lab.test"
REVERSE_ZONE="0.168.192.in-addr.arpa"

AUTH_PORT="5300"
RECURSOR_PORT="53"

# ==========================================
# 3. Install Required Packages
# ==========================================

apt-get update

DEBIAN_FRONTEND=noninteractive apt-get install -y \
    pdns-server \
    pdns-backend-bind \
    pdns-recursor \
    dnsutils \
    curl

# ==========================================
# 4. Stop PowerDNS Services
# ==========================================

systemctl stop pdns
systemctl stop pdns-recursor

# ==========================================
# 5. Backup Existing Configuration
# ==========================================

BACKUP_DIR="/root/powerdns-backup-$(date +%Y%m%d-%H%M%S)"

mkdir -p "$BACKUP_DIR"

cp -a /etc/powerdns "$BACKUP_DIR/"

# ==========================================
# 6. Configure Secondary Authoritative Server
# ==========================================

cat > /etc/powerdns/pdns.conf <<EOF

# BIND Backend

launch=bind
bind-config=/etc/powerdns/named.conf

# Listening Address and Port

local-address=${SECONDARY_IP},127.0.0.1
local-port=${AUTH_PORT}

# Secondary Server Configuration

primary=no
secondary=yes

EOF

# ==========================================
# 7. Create Secondary DNS Zone Directory
# ==========================================

mkdir -p /var/lib/powerdns/zones

chown pdns:pdns /var/lib/powerdns/zones

chmod 750 /var/lib/powerdns/zones

# ==========================================
# 8. Create Initial DNS Zone Configuration
# ==========================================

cat > /etc/powerdns/named.conf <<EOF

# Secondary DNS Zone Configuration

EOF

# ==========================================
# 9. Configure PowerDNS Recursor
# ==========================================

cat > /etc/powerdns/recursor.conf <<EOF

# Listening Address and Port

local-address=${SECONDARY_IP},127.0.0.1
local-port=${RECURSOR_PORT}

# Access Control

allow-from=127.0.0.0/8,${DNSDIST_IP}/32

# Conditional Forwarding

forward-zones=${DOMAIN}=127.0.0.1:${AUTH_PORT},${REVERSE_ZONE}=127.0.0.1:${AUTH_PORT}

# Disable DNSSEC for Lab

dnssec=off

EOF

# ==========================================
# 10. Configure File Permissions
# ==========================================

chmod 644 /etc/powerdns/pdns.conf
chmod 644 /etc/powerdns/named.conf
chmod 644 /etc/powerdns/recursor.conf

# ==========================================
# 11. Enable and Start Services
# ==========================================

systemctl enable pdns
systemctl enable pdns-recursor

systemctl restart pdns
systemctl restart pdns-recursor

# ==========================================
# 12. Installation Summary
# ==========================================

echo ""
echo "=========================================="
echo "POWERDNS SECONDARY INSTALLATION COMPLETED"
echo "=========================================="

echo "Server IP       : ${SECONDARY_IP}"
echo "Authoritative   : Secondary"
echo "Auth Port       : ${AUTH_PORT}"
echo "Recursor Port   : ${RECURSOR_PORT}"
echo "Primary DNS     : ${PRIMARY_IP}"
echo "dnsdist Server  : ${DNSDIST_IP}"
echo "Backend         : BIND"
echo "Zone Directory  : /var/lib/powerdns/zones"
echo "Backup          : ${BACKUP_DIR}"

echo "=========================================="