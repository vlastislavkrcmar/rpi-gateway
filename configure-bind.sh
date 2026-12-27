#!/bin/bash

# Stop immediately if any command fails.
set -e


# ============================================================================
# Require root privileges
# ============================================================================

# The script installs packages, writes BIND configuration files,
# changes file ownership and permissions, and manages systemd services.
if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi


# ============================================================================
# Host, network and domain configuration
# ============================================================================

# LAN interface used by the DNS server.
ETH_NAME='eth0'

# Current gateway configuration uses a /24 LAN network.
LAN_PREFIX=24

# Hostname of the Raspberry Pi gateway and DNS server.
DNS_HOST_NAME=$(hostnamectl --static)

# External DNS resolver used as the preferred forwarder.
DNS_FORWARDER='8.8.8.8'

# TSIG key name shared between Kea D2 and BIND.
DDNS_KEY_NAME='kea-ddns-key.'


# ============================================================================
# Paths and file names
# ============================================================================

# systemd configuration.
DIR_SYSTEMD='/etc/systemd/system'

# Restart BIND after the system clock has been synchronized by Chrony.
BIND_TIME_SYNC_SERVICE='rpi-gateway-bind-time-sync.service'
FILE_BIND_TIME_SYNC_SERVICE="$DIR_SYSTEMD/$BIND_TIME_SYNC_SERVICE"

# BIND configuration and dynamic data directories.
DIR_BIND='/etc/bind'
DIR_BIND_DYNAMIC='/var/lib/bind'

# Distribution BIND configuration files.
# named.conf itself is intentionally not modified by this script.
FILE_BIND_NAMED="$DIR_BIND/named.conf"
FILE_BIND_OPTIONS="$DIR_BIND/named.conf.options"
FILE_BIND_LOCAL="$DIR_BIND/named.conf.local"

# Project-specific BIND configuration files.
FILE_BIND_ZONES="$DIR_BIND/rpi-gateway-zones.conf"
FILE_BIND_DDNS_KEY="$DIR_BIND/kea-ddns.key"

# Existing Kea TSIG secret.
# This script reads the file but never modifies it.
FILE_KEA_DDNS_TSIG='/etc/kea/kea-ddns-tsig.secret'

# Kea DHCPv4 configuration is not modified by this script.
# The path is used only in the final administrator instructions.
FILE_KEA_DHCP4='/etc/kea/kea-dhcp4.conf'


# ============================================================================
# BIND service account and service name
# ============================================================================

# Ubuntu runs named under the dedicated bind service account.
BIND_USER='bind'
BIND_GROUP='bind'

# Ubuntu 26.04 uses named.service as the actual systemd unit.
BIND_SERVICE='named.service'


# ============================================================================
# Functions
# ============================================================================

# Create a timestamped backup of a file.
#
# The backup is stored next to the original file using the format:
#
#   filename.YYYYMMDD-HHMMSS.bak
backup_file() {
    local FILE_NAME="$1"
    local NOW

    # Nothing needs to be backed up if the file does not exist yet.
    if [ ! -f "$FILE_NAME" ]; then
        return 0
    fi

    NOW=$(date +"%Y%m%d-%H%M%S")

    cp -a "$FILE_NAME" "${FILE_NAME}.${NOW}.bak"

    echo "Backup created: ${FILE_NAME}.${NOW}.bak"
}


# Read the first configured IPv4 address of a Netplan Ethernet interface.
#
# Netplan loads and merges all active YAML files in /etc/netplan before
# returning the requested setting. This keeps the script independent of
# source file ordering and normal manual YAML reformatting.
#
# Example command:
#
#   netplan get ethernets.eth0.addresses
#
# Example output:
#
#   - "192.168.3.250/24"
#
# returns:
#
#   192.168.3.250
get_netplan_ipv4() {
    local INTERFACE_NAME="$1"
    local NETPLAN_OUTPUT
    local IP_ADDRESS

    if ! NETPLAN_OUTPUT=$(netplan get "ethernets.${INTERFACE_NAME}.addresses" 2>/dev/null); then
        echo "ERROR: Cannot read IPv4 addresses for interface '$INTERFACE_NAME' from Netplan." >&2
        return 1
    fi

    # Netplan returns a YAML sequence. Select the first IPv4 CIDR entry and
    # return only the address portion without the prefix length.
    IP_ADDRESS=$(
        printf '%s\n' "$NETPLAN_OUTPUT" \
            | sed -nE 's/^[[:space:]]*-[[:space:]]*"?([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\/[0-9]+"?:?[[:space:]]*$/\1/p' \
            | head -n 1
    )

    if [ -z "$IP_ADDRESS" ]; then
        echo "ERROR: No static IPv4 address found for interface '$INTERFACE_NAME' in Netplan." >&2
        return 1
    fi

    printf '%s\n' "$IP_ADDRESS"
}


# Read the first DNS search domain configured for a Netplan Ethernet interface.
#
# Example command:
#
#   netplan get ethernets.eth0.nameservers.search
#
# Example output:
#
#   - int.example.com
#
# returns:
#
#   int.example.com
get_netplan_search_domain() {
    local INTERFACE_NAME="$1"
    local NETPLAN_OUTPUT
    local SEARCH_DOMAIN

    if ! NETPLAN_OUTPUT=$(netplan get "ethernets.${INTERFACE_NAME}.nameservers.search" 2>/dev/null); then
        echo "ERROR: Cannot read DNS search domains for interface '$INTERFACE_NAME' from Netplan." >&2
        return 1
    fi

    # Netplan returns a YAML sequence. Read the first item.
    SEARCH_DOMAIN=$(
        printf '%s\n' "$NETPLAN_OUTPUT" \
            | sed -nE 's/^[[:space:]]*-[[:space:]]*(.*)$/\1/p' \
            | head -n 1
    )

    # Remove optional YAML quotes around the scalar value.
    SEARCH_DOMAIN="${SEARCH_DOMAIN#\"}"
    SEARCH_DOMAIN="${SEARCH_DOMAIN%\"}"
    SEARCH_DOMAIN="${SEARCH_DOMAIN#\'}"
    SEARCH_DOMAIN="${SEARCH_DOMAIN%\'}"

    if [ -z "$SEARCH_DOMAIN" ]; then
        echo "ERROR: No DNS search domain found for interface '$INTERFACE_NAME' in Netplan." >&2
        return 1
    fi

    printf '%s\n' "$SEARCH_DOMAIN"
}


# Validate the internal DNS domain read from Netplan.
validate_domain() {
    local DOMAIN="$1"
    local -a LABELS
    local LABEL

    DOMAIN="${DOMAIN%.}"

    if [ -z "$DOMAIN" ] || [ "${#DOMAIN}" -gt 253 ]; then
        return 1
    fi

    # The project uses a multi-label internal DNS domain such as
    # int.example.com rather than a single-label search suffix.
    [[ "$DOMAIN" == *.* ]] || return 1

    IFS='.' read -r -a LABELS <<< "$DOMAIN"

    for LABEL in "${LABELS[@]}"; do
        if [ -z "$LABEL" ] || [ "${#LABEL}" -gt 63 ]; then
            return 1
        fi

        if [[ ! "$LABEL" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]; then
            return 1
        fi
    done

    return 0
}


# Set ownership and permissions for a BIND configuration file.
#
# Normal configuration files use mode 0644, while files containing secrets
# such as the TSIG key use mode 0640.
set_bind_config_privileges() {
    local FILE_NAME="$1"
    local FILE_MODE="${2:-0644}"

    if [ ! -f "$FILE_NAME" ]; then
        echo "ERROR: File not found: $FILE_NAME"
        return 1
    fi

    chown root:"$BIND_GROUP" "$FILE_NAME"
    chmod "$FILE_MODE" "$FILE_NAME"

    if ! runuser -u "$BIND_USER" -- test -r "$FILE_NAME"; then
        echo "ERROR: BIND service user cannot read file: $FILE_NAME"
        return 1
    fi

    echo "BIND permissions set: $FILE_NAME"
}


# Set ownership and permissions for a dynamically updated BIND zone file.
#
# Dynamic zone data must be writable by named so it can maintain DDNS journal
# files in /var/lib/bind.
set_bind_zone_privileges() {
    local FILE_NAME="$1"

    if [ ! -f "$FILE_NAME" ]; then
        echo "ERROR: Zone file not found: $FILE_NAME"
        return 1
    fi

    chown "$BIND_USER:$BIND_GROUP" "$FILE_NAME"
    chmod 0640 "$FILE_NAME"

    if ! runuser -u "$BIND_USER" -- test -r "$FILE_NAME"; then
        echo "ERROR: BIND cannot read zone file: $FILE_NAME"
        return 1
    fi

    if ! runuser -u "$BIND_USER" -- test -w "$FILE_NAME"; then
        echo "ERROR: BIND cannot write zone file: $FILE_NAME"
        return 1
    fi

    echo "BIND zone permissions set: $FILE_NAME"
}


# ============================================================================
# Read LAN and domain configuration from Netplan
# ============================================================================

# Netplan must be available because it is used as the authoritative source of
# the merged network configuration.
if ! command -v netplan >/dev/null 2>&1; then
    echo "ERROR: Netplan is not installed or not available in PATH."
    exit 1
fi

# Read the LAN IPv4 address from the merged Netplan configuration.
HOST_IP=$(get_netplan_ipv4 "$ETH_NAME")

# Read the first DNS search domain configured for the LAN interface.
DOMAIN_SEARCH=$(get_netplan_search_domain "$ETH_NAME")

# Normalize and validate the domain before using it in BIND configuration.
DOMAIN_SEARCH="${DOMAIN_SEARCH%.}"
DOMAIN_SEARCH="${DOMAIN_SEARCH,,}"

if ! validate_domain "$DOMAIN_SEARCH"; then
    echo "ERROR: Invalid internal DNS search domain returned by Netplan: $DOMAIN_SEARCH"
    exit 1
fi

# BIND zone names use an absolute domain terminated by a trailing dot.
DOMAIN_NAME="${DOMAIN_SEARCH}."

# BIND will immediately listen on HOST_IP, so verify that the address declared
# by Netplan is already active on the LAN interface.
if ! ip -4 -o addr show dev "$ETH_NAME" scope global \
    | awk '{ split($4, address, "/"); print address[1] }' \
    | grep -Fxq "$HOST_IP"; then

    echo "ERROR: Netplan LAN address $HOST_IP is not currently active on $ETH_NAME."
    echo "Apply the Netplan configuration or reboot before configuring BIND."
    exit 1
fi


echo
echo "Configuration loaded from Netplan:"
echo "  Interface:     $ETH_NAME"
echo "  LAN IP:        $HOST_IP"
echo "  DNS domain:    $DOMAIN_NAME"
echo "  Search domain: $DOMAIN_SEARCH"
echo


# ============================================================================
# Derive DNS network values
# ============================================================================

# Extract the first three IPv4 octets.
NETWORK_PREFIX="${HOST_IP%.*}"

# Extract the host octet used for the gateway PTR record.
HOST_OCTET="${HOST_IP##*.}"

# Build the LAN subnet used by BIND access-control rules.
LAN_SUBNET="${NETWORK_PREFIX}.0/${LAN_PREFIX}"

# Build the reverse DNS zone for the current /24 LAN.
REVERSE_DDNS_DOMAIN=$(
    awk -F. \
        '{ print $3 "." $2 "." $1 ".in-addr.arpa." }' \
        <<< "$NETWORK_PREFIX"
)

# Build the fully qualified DNS name of the gateway.
DNS_SERVER_FQDN="${DNS_HOST_NAME}.${DOMAIN_NAME}"

# Build dynamic zone file names.
REVERSE_ZONE_ID="${REVERSE_DDNS_DOMAIN%.in-addr.arpa.}"
FILE_BIND_ZONE_FORWARD="$DIR_BIND_DYNAMIC/db.${DOMAIN_NAME%.}"
FILE_BIND_ZONE_REVERSE="$DIR_BIND_DYNAMIC/db.$REVERSE_ZONE_ID"

# Generate the initial SOA serial used only when a new zone file is created.
ZONE_SERIAL="$(date +"%Y%m%d")01"


# ============================================================================
# Display derived configuration
# ============================================================================

echo
echo "BIND configuration:"
echo "  Interface:       $ETH_NAME"
echo "  DNS server IP:   $HOST_IP"
echo "  LAN subnet:      $LAN_SUBNET"
echo "  DNS hostname:    $DNS_SERVER_FQDN"
echo "  Forward zone:    $DOMAIN_NAME"
echo "  Reverse zone:    $REVERSE_DDNS_DOMAIN"
echo "  DNS forwarder:   $DNS_FORWARDER"
echo


# ============================================================================
# Install BIND and Chrony
# ============================================================================

apt update
apt install bind9 bind9-dnsutils chrony


# ============================================================================
# Verify required files and directories
# ============================================================================

if [ ! -d "$DIR_BIND" ]; then
    echo "ERROR: BIND configuration directory not found: $DIR_BIND"
    exit 1
fi

if [ ! -d "$DIR_BIND_DYNAMIC" ]; then
    echo "ERROR: BIND dynamic data directory not found: $DIR_BIND_DYNAMIC"
    exit 1
fi

# Kea must be configured first because it creates the shared TSIG secret.
if [ ! -s "$FILE_KEA_DDNS_TSIG" ]; then
    echo "ERROR: Kea TSIG secret not found or empty:"
    echo "  $FILE_KEA_DDNS_TSIG"
    exit 1
fi

# Verify that named can write to the directory used for dynamic zone data.
if ! runuser -u "$BIND_USER" -- test -w "$DIR_BIND_DYNAMIC"; then
    echo "ERROR: BIND service user cannot write to: $DIR_BIND_DYNAMIC"
    exit 1
fi


# ============================================================================
# Back up existing BIND configuration
# ============================================================================

backup_file "$FILE_BIND_OPTIONS"
backup_file "$FILE_BIND_LOCAL"
backup_file "$FILE_BIND_ZONES"
backup_file "$FILE_BIND_DDNS_KEY"
backup_file "$FILE_BIND_TIME_SYNC_SERVICE"


# ============================================================================
# Create BIND TSIG key
# ============================================================================

# Kea stores only the Base64-encoded secret. BIND uses the same secret inside
# a key declaration. The secret is never printed by this script.
TSIG_SECRET=$(tr -d '\r\n' < "$FILE_KEA_DDNS_TSIG")

if [ -z "$TSIG_SECRET" ]; then
    echo "ERROR: Kea TSIG secret is empty: $FILE_KEA_DDNS_TSIG"
    exit 1
fi

cat <<EOF > "$FILE_BIND_DDNS_KEY"
key "$DDNS_KEY_NAME" {
    algorithm hmac-sha256;
    secret "$TSIG_SECRET";
};
EOF

set_bind_config_privileges "$FILE_BIND_DDNS_KEY" 0640

# Remove the secret from the shell variable after generating the key file.
unset TSIG_SECRET


# ============================================================================
# Generate BIND global options
# ============================================================================

cat <<EOF > "$FILE_BIND_OPTIONS"
options {
    directory "/var/cache/bind";

    listen-on {
        127.0.0.1;
        $HOST_IP;
    };

    listen-on-v6 {
        none;
    };

    allow-query {
        localhost;
        $LAN_SUBNET;
    };

    recursion yes;

    allow-recursion {
        localhost;
        $LAN_SUBNET;
    };

    allow-transfer {
        none;
    };

    forwarders {
        $DNS_FORWARDER;
    };

    forward first;

    dnssec-validation auto;
};
EOF

set_bind_config_privileges "$FILE_BIND_OPTIONS"


# ============================================================================
# Generate BIND zone configuration
# ============================================================================

cat <<EOF > "$FILE_BIND_ZONES"
zone "$DOMAIN_NAME" {
    type primary;
    file "$FILE_BIND_ZONE_FORWARD";

    update-policy {
        grant $DDNS_KEY_NAME zonesub A DHCID;
    };
};

zone "$REVERSE_DDNS_DOMAIN" {
    type primary;
    file "$FILE_BIND_ZONE_REVERSE";

    update-policy {
        grant $DDNS_KEY_NAME zonesub PTR DHCID;
    };
};
EOF

set_bind_config_privileges "$FILE_BIND_ZONES"


# ============================================================================
# Include project configuration from named.conf.local
# ============================================================================

INCLUDE_DDNS_KEY="include \"$FILE_BIND_DDNS_KEY\";"
INCLUDE_GATEWAY_ZONES="include \"$FILE_BIND_ZONES\";"

if ! grep -Fqx "$INCLUDE_DDNS_KEY" "$FILE_BIND_LOCAL"; then
    printf '\n%s\n' "$INCLUDE_DDNS_KEY" >> "$FILE_BIND_LOCAL"
fi

if ! grep -Fqx "$INCLUDE_GATEWAY_ZONES" "$FILE_BIND_LOCAL"; then
    printf '%s\n' "$INCLUDE_GATEWAY_ZONES" >> "$FILE_BIND_LOCAL"
fi

set_bind_config_privileges "$FILE_BIND_LOCAL"


# ============================================================================
# Create forward DNS zone
# ============================================================================

# Existing non-empty dynamic zone data is preserved.
if [ -s "$FILE_BIND_ZONE_FORWARD" ]; then

    echo "Existing forward zone preserved:"
    echo "  $FILE_BIND_ZONE_FORWARD"

else

    cat <<EOF > "$FILE_BIND_ZONE_FORWARD"
\$TTL 3600

@   IN  SOA $DNS_SERVER_FQDN hostmaster.$DOMAIN_NAME (
        $ZONE_SERIAL
        3600
        900
        604800
        3600
)

    IN  NS  $DNS_SERVER_FQDN

$DNS_HOST_NAME  IN  A  $HOST_IP
EOF

    echo "Forward zone created:"
    echo "  $FILE_BIND_ZONE_FORWARD"

fi

set_bind_zone_privileges "$FILE_BIND_ZONE_FORWARD"


# ============================================================================
# Create reverse DNS zone
# ============================================================================

# Existing non-empty dynamic zone data is preserved.
if [ -s "$FILE_BIND_ZONE_REVERSE" ]; then

    echo "Existing reverse zone preserved:"
    echo "  $FILE_BIND_ZONE_REVERSE"

else

    cat <<EOF > "$FILE_BIND_ZONE_REVERSE"
\$TTL 3600

@   IN  SOA $DNS_SERVER_FQDN hostmaster.$DOMAIN_NAME (
        $ZONE_SERIAL
        3600
        900
        604800
        3600
)

    IN  NS  $DNS_SERVER_FQDN

$HOST_OCTET  IN  PTR  $DNS_SERVER_FQDN
EOF

    echo "Reverse zone created:"
    echo "  $FILE_BIND_ZONE_REVERSE"

fi

set_bind_zone_privileges "$FILE_BIND_ZONE_REVERSE"


# ============================================================================
# Validate BIND configuration
# ============================================================================

named-checkconf "$FILE_BIND_NAMED"

named-checkzone \
    "$DOMAIN_NAME" \
    "$FILE_BIND_ZONE_FORWARD"

named-checkzone \
    "$REVERSE_DDNS_DOMAIN" \
    "$FILE_BIND_ZONE_REVERSE"


# ============================================================================
# Enable and restart BIND
# ============================================================================

systemctl enable "$BIND_SERVICE"
systemctl restart "$BIND_SERVICE"


# ============================================================================
# Verify BIND service state
# ============================================================================

systemctl is-enabled "$BIND_SERVICE"
systemctl is-active "$BIND_SERVICE"


# ============================================================================
# Test DNS operation
# ============================================================================

echo
echo "Testing forward zone:"

dig \
    @"$HOST_IP" \
    "$DNS_SERVER_FQDN" \
    A \
    +short

echo
echo "Testing reverse zone:"

dig \
    @"$HOST_IP" \
    -x "$HOST_IP" \
    +short

echo
echo "Testing external DNS resolution:"

dig \
    @"$HOST_IP" \
    ubuntu.com \
    A \
    +short


# ============================================================================
# Display active DNS listeners
# ============================================================================

echo
echo "Active DNS listeners:"

ss -lntup \
    | grep ':53' \
    || true


# ============================================================================
# Restart BIND after time synchronization
# ============================================================================

# Raspberry Pi may start with an incorrect system clock after power loss.
# BIND can start before Chrony synchronizes the clock, causing DNSSEC
# validation to fail.
#
# This separate service waits for Chrony synchronization and then restarts
# BIND once without blocking normal named.service startup.
cat <<EOF > "$FILE_BIND_TIME_SYNC_SERVICE"
[Unit]
Description=Restart BIND after system clock synchronization
Documentation=man:chronyc(1) man:named(8)
Wants=chrony.service named.service
After=chrony.service named.service

[Service]
Type=simple
ExecStart=/bin/bash -c 'echo "Waiting for system clock synchronization..."; /usr/bin/chronyc -h 127.0.0.1,::1 waitsync 0 0.1 0.0 1 && echo "System clock synchronized. Restarting named.service..." && /usr/bin/systemctl restart named.service'

[Install]
WantedBy=multi-user.target
EOF

chown root:root "$FILE_BIND_TIME_SYNC_SERVICE"
chmod 0644 "$FILE_BIND_TIME_SYNC_SERVICE"


# ============================================================================
# Validate and enable BIND time synchronization service
# ============================================================================

systemd-analyze verify "$FILE_BIND_TIME_SYNC_SERVICE"

systemctl daemon-reload

systemctl enable --now "$BIND_TIME_SYNC_SERVICE"


# ============================================================================
# Final information
# ============================================================================

echo
echo "BIND configuration completed successfully."
echo
printf '%-33s | %s\n' "Parameter" "Value"
printf '%-33s-+-%s\n' "---------------------------------" "--------------------------------------------------"
printf '%-33s | %s\n' "LAN interface" "$ETH_NAME"
printf '%-33s | %s\n' "Gateway LAN IPv4" "$HOST_IP/$LAN_PREFIX"
printf '%-33s | %s\n' "LAN subnet" "$LAN_SUBNET"
printf '%-33s | %s\n' "DNS server hostname" "$DNS_SERVER_FQDN"
printf '%-33s | %s\n' "DNS search domain" "$DOMAIN_SEARCH"
printf '%-33s | %s\n' "Forward DNS zone" "$DOMAIN_NAME"
printf '%-33s | %s\n' "Reverse DNS zone" "$REVERSE_DDNS_DOMAIN"
printf '%-33s | %s\n' "DNS listeners" "127.0.0.1, $HOST_IP (IPv4)"
printf '%-33s | %s\n' "Recursion" "localhost and $LAN_SUBNET"
printf '%-33s | %s\n' "External DNS forwarder" "$DNS_FORWARDER"
printf '%-33s | %s\n' "Forwarding mode" "forward first"
printf '%-33s | %s\n' "DNSSEC validation" "auto (requires correct system time)"
printf '%-33s | %s\n' "Dynamic DNS updates" "configured in BIND; Kea settings unchanged"
printf '%-33s | %s\n' "TSIG key name" "$DDNS_KEY_NAME"
printf '%-33s | %s\n' "TSIG secret source" "$FILE_KEA_DDNS_TSIG (read only)"
printf '%-33s | %s\n' "BIND service" "$BIND_SERVICE (enabled, restarted, active)"
printf '%-33s | %s\n' "Time sync service" "$BIND_TIME_SYNC_SERVICE (enabled, started)"
printf '%-33s | %s\n' "Time sync behavior" "waits for Chrony, then restarts BIND"
printf '%-33s | %s\n' "Configuration validation" "passed (named-checkconf, named-checkzone)"
printf '%-33s | %s\n' "DNS lookup tests" "executed (inspect output above)"
printf '%-33s | %s\n' "BIND options" "$FILE_BIND_OPTIONS"
printf '%-33s | %s\n' "BIND local includes" "$FILE_BIND_LOCAL"
printf '%-33s | %s\n' "Gateway zone definitions" "$FILE_BIND_ZONES"
printf '%-33s | %s\n' "BIND TSIG key file" "$FILE_BIND_DDNS_KEY"
printf '%-33s | %s\n' "Forward zone file" "$FILE_BIND_ZONE_FORWARD"
printf '%-33s | %s\n' "Reverse zone file" "$FILE_BIND_ZONE_REVERSE"
printf '%-33s | %s\n' "Time sync systemd unit" "$FILE_BIND_TIME_SYNC_SERVICE"
echo
# BIND is configured for Kea DDNS, but enabling updates in Kea is a separate
# administrator step after verifying that the DNS server works correctly.
echo "IMPORTANT: Kea DHCP-DDNS integration has NOT been enabled automatically."
echo "Review: $FILE_KEA_DHCP4"
echo
echo "To enable Kea -> D2 -> BIND dynamic DNS updates, change:"
echo
printf '%-30s | %-12s | %s\n' "Parameter" "From value" "To value"
printf '%-30s-+-%-12s-+-%s\n' "------------------------------" "------------" "-------------------------"
printf '%-30s | %-12s | %s\n' "enable-updates" "false" "true"
printf '%-30s | %-12s | %s\n' "ddns-send-updates" "false" "true"
printf '%-30s | %-12s | %s\n' "ddns-override-client-update" "false" "true"
printf '%-30s | %-12s | %s\n' "domain-name-servers" "external" "$HOST_IP"
echo
echo "After editing Kea, validate the configuration before restarting:"
echo "  runuser -u _kea -- /usr/sbin/kea-dhcp4 -t $FILE_KEA_DHCP4"
echo
echo "Then restart Kea DHCPv4:"
echo "  systemctl restart kea-dhcp4-server.service"
