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

SERIAL=$(date +%s)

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
# 6. Configure Primary Authoritative Server
# ==========================================

cat > /etc/powerdns/pdns.conf <<EOF

# BIND Backend

launch=bind
bind-config=/etc/powerdns/named.conf

# Listening Address and Port

local-address=${PRIMARY_IP},127.0.0.1
local-port=${AUTH_PORT}

# Primary Server Configuration

primary=yes
secondary=no

EOF

# ==========================================
# 7. Create DNS Zone Directory
# ==========================================

mkdir -p /etc/powerdns/zones

# ==========================================
# 8. Configure Primary DNS Zones
# ==========================================

cat > /etc/powerdns/named.conf <<EOF

zone "${DOMAIN}" {
    type master;
    file "/etc/powerdns/zones/${DOMAIN}.zone";
};

zone "${REVERSE_ZONE}" {
    type master;
    file "/etc/powerdns/zones/reverse.zone";
};

EOF

# ==========================================
# 9. Create Forward Lookup Zone
# ==========================================

cat > /etc/powerdns/zones/${DOMAIN}.zone <<EOF

\$ORIGIN ${DOMAIN}.
\$TTL 60

; Start of Authority Record

@ IN SOA ns1.${DOMAIN}. admin.${DOMAIN}. (
    ${SERIAL}
    60
    30
    86400
    60
)

; Name Servers

@          IN NS    ns1.${DOMAIN}.
@          IN NS    ns2.${DOMAIN}.

; DNS Infrastructure

ns1        IN A     ${PRIMARY_IP}
ns2        IN A     ${SECONDARY_IP}
dnsdist    IN A     ${DNSDIST_IP}

; Client and Applications

client     IN A     ${CLIENT_IP}
web        IN A     ${CLIENT_IP}
app        IN A     ${CLIENT_IP}
mail       IN A     ${CLIENT_IP}

; dnsdist Health Check

health     IN A     ${CLIENT_IP}

; dnsdist Policy Testing

blocked    IN A     ${CLIENT_IP}
restricted IN A     ${CLIENT_IP}
redirect   IN A     ${CLIENT_IP}

; CNAME Record

alias      IN CNAME web.${DOMAIN}.

; MX Record

@          IN MX 10 mail.${DOMAIN}.

; TXT Record

@          IN TXT   "PowerDNS dnsdist Lab"

EOF

# ==========================================
# 10. Create Reverse Lookup Zone
# ==========================================

cat > /etc/powerdns/zones/reverse.zone <<EOF

\$ORIGIN ${REVERSE_ZONE}.
\$TTL 60

; Start of Authority Record

@ IN SOA ns1.${DOMAIN}. admin.${DOMAIN}. (
    ${SERIAL}
    60
    30
    86400
    60
)

; Name Servers

@    IN NS  ns1.${DOMAIN}.
@    IN NS  ns2.${DOMAIN}.

; PTR Records

5    IN PTR dnsdist.${DOMAIN}.
10   IN PTR ns1.${DOMAIN}.
20   IN PTR ns2.${DOMAIN}.
100  IN PTR client.${DOMAIN}.

EOF

# ==========================================
# 11. Configure PowerDNS Recursor
# ==========================================

cat > /etc/powerdns/recursor.conf <<EOF

# Listening Address and Port

local-address=${PRIMARY_IP},127.0.0.1
local-port=${RECURSOR_PORT}

# Access Control

allow-from=127.0.0.0/8,${DNSDIST_IP}/32

# Conditional Forwarding

forward-zones=${DOMAIN}=127.0.0.1:${AUTH_PORT},${REVERSE_ZONE}=127.0.0.1:${AUTH_PORT}

# Disable DNSSEC Validation for Lab

dnssec=off

EOF

# ==========================================
# 12. Configure File Permissions
# ==========================================

chmod 755 /etc/powerdns/zones

chmod 644 /etc/powerdns/pdns.conf
chmod 644 /etc/powerdns/named.conf
chmod 644 /etc/powerdns/recursor.conf
chmod 644 /etc/powerdns/zones/*.zone

# ==========================================
# 13. Enable and Start Services
# ==========================================

systemctl enable pdns
systemctl enable pdns-recursor

systemctl restart pdns
systemctl restart pdns-recursor

# ==========================================
# 14. Installation Summary
# ==========================================

echo ""
echo "=========================================="
echo "POWERDNS PRIMARY INSTALLATION COMPLETED"
echo "=========================================="

echo "Server IP       : ${PRIMARY_IP}"
echo "Authoritative   : Primary"
echo "Auth Port       : ${AUTH_PORT}"
echo "Recursor Port   : ${RECURSOR_PORT}"
echo "Secondary DNS   : ${SECONDARY_IP}"
echo "dnsdist Server  : ${DNSDIST_IP}"
echo "Forward Zone    : ${DOMAIN}"
echo "Reverse Zone    : ${REVERSE_ZONE}"
echo "Backend         : BIND"
echo "Backup          : ${BACKUP_DIR}"

echo "=========================================="