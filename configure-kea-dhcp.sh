#!/bin/bash

# Stop immediately if any command fails.
set -e


# ============================================================================
# Require root privileges
# ============================================================================

# The script installs packages, writes system configuration files,
# changes file ownership and permissions, and manages systemd services.
if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi


# ============================================================================
# Host, network and domain configuration
# ============================================================================

# Default hostname used by the gateway reservation template.
HOST_NAME=$(hostnamectl --static)

# LAN interface used by the DHCPv4 server.
ETH_NAME='eth0'

# HOST_MAC, DOMAIN_SEARCH and DOMAIN_NAME are derived later from the current
# interface and Netplan configuration instead of being stored in the script.

# DNS server currently distributed to DHCP clients.
DOMAIN_NAME_SERVER='8.8.8.8'

# Kea subnet identifier.
SUBNET_ID=1

# Current LAN network prefix.
LAN_PREFIX=24

# DHCP address range inside the LAN subnet.
DHCP_RANGE_MIN=101
DHCP_RANGE_MAX=199


# ============================================================================
# Paths and file names
# ============================================================================

DIR_KEA="/etc/kea"

# Main Kea DHCPv4 configuration file.
FILE_KEA_DHCP4=$DIR_KEA'/kea-dhcp4.conf'

# Kea DHCP-DDNS (D2) configuration file.
FILE_KEA_DHCP4_DDNS=$DIR_KEA'/kea-dhcp-ddns.conf'

# Shared TSIG secret used for Kea D2 -> BIND dynamic DNS updates.
FILE_KEA_DDNS_TSIG=$DIR_KEA'/kea-ddns-tsig.secret'

# Separate DHCP host reservation configuration included by kea-dhcp4.conf.
FILE_KEA_DHCP4_RESERVATION=$DIR_KEA'/kea-dhcp4-reservations.conf'


# ============================================================================
# Kea service account
# ============================================================================

# Ubuntu Kea services run under the dedicated _kea service account.
KEA_GROUP='_kea'
KEA_USER='_kea'


# ============================================================================
# Functions
# ============================================================================

# Set secure ownership and permissions for a file used by Kea.
#
# Kea services on Ubuntu run under the dedicated "_kea" service account.
# The /etc/kea directory is typically owned by _kea:_kea and may use mode 0750,
# so ordinary users cannot traverse or read its contents.
#
# During testing, running kea-dhcp4 directly as root caused:
#
#   Unable to open file /etc/kea/kea-dhcp4.conf
#
# even though root normally bypasses standard UNIX DAC permissions.
#
# The reason was the AppArmor profile applied to the Kea executable. The profile
# denied CAP_DAC_OVERRIDE and CAP_DAC_READ_SEARCH, so the manually started Kea
# process could not rely on root privileges to bypass directory permissions.
#
# Running the same validation command as the actual Kea service user worked:
#
#   runuser -u _kea -- kea-dhcp4 -t /etc/kea/kea-dhcp4.conf
#
# Therefore, files consumed by Kea should be explicitly readable by the "_kea"
# account instead of relying on root permission bypasses.
#
# This function:
#   - keeps root as the file owner,
#   - assigns the "_kea" group,
#   - applies restrictive permissions,
#   - verifies that the "_kea" service account can actually read the file.
#
# The default mode 0640 means:
#   root  -> read/write
#   _kea  -> read
#   other -> no access
#
# The function intentionally does not modify /etc/kea directory permissions.
set_kea_privileges() {
    local FILE_NAME="$1"
    local FILE_MODE="${2:-0640}"

    # Verify that the file exists before changing its permissions.
    if [ ! -f "$FILE_NAME" ]; then
        echo "ERROR: File not found: $FILE_NAME"
        return 1
    fi

    # Keep root as the owner and allow the Kea service group to read the file.
    chown root:"$KEA_GROUP" "$FILE_NAME"

    # Apply restrictive permissions.
    chmod "$FILE_MODE" "$FILE_NAME"

    # Verify access using the same service account used by Kea systemd units.
    if ! runuser -u "$KEA_USER" -- test -r "$FILE_NAME"; then
        echo "ERROR: Kea service user cannot read file: $FILE_NAME"
        return 1
    fi

    echo "Kea permissions set: $FILE_NAME"
}


# Create a timestamped backup of a file.
#
# The backup is stored next to the original file using the format:
#
#   filename.YYYYMMDD-HHMMSS.bak
backup_file() {
    local FILE_NAME="$1"
    local NOW

    # Nothing needs to be backed up during the first installation.
    if [ ! -f "$FILE_NAME" ]; then
        return 0
    fi

    # Generate a timestamp in YYYYMMDD-HHMMSS format.
    NOW=$(date +"%Y%m%d-%H%M%S")

    # Create the backup next to the original file.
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

    # Netplan returns a YAML sequence. Read the first item and remove optional
    # YAML quotes generated around the scalar value.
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


# Read and validate the current MAC address of a network interface.
get_interface_mac() {
    local INTERFACE_NAME="$1"
    local FILE_ADDRESS="/sys/class/net/$INTERFACE_NAME/address"
    local MAC_ADDRESS

    if [ ! -r "$FILE_ADDRESS" ]; then
        echo "ERROR: Cannot read MAC address for interface '$INTERFACE_NAME'." >&2
        return 1
    fi

    MAC_ADDRESS=$(cat "$FILE_ADDRESS")
    MAC_ADDRESS="${MAC_ADDRESS,,}"

    if [[ ! "$MAC_ADDRESS" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]; then
        echo "ERROR: Invalid MAC address detected for interface '$INTERFACE_NAME': $MAC_ADDRESS" >&2
        return 1
    fi

    printf '%s\n' "$MAC_ADDRESS"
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

# Normalize and validate the domain before using it in Kea configuration.
DOMAIN_SEARCH="${DOMAIN_SEARCH%.}"
DOMAIN_SEARCH="${DOMAIN_SEARCH,,}"

if ! validate_domain "$DOMAIN_SEARCH"; then
    echo "ERROR: Invalid internal DNS search domain returned by Netplan: $DOMAIN_SEARCH"
    exit 1
fi

# DNS configuration files commonly use an absolute domain name terminated by
# a trailing dot.
DOMAIN_NAME="${DOMAIN_SEARCH}."

# Read the current MAC address of the LAN interface.
HOST_MAC=$(get_interface_mac "$ETH_NAME")

echo
echo "Configuration loaded from Netplan and the LAN interface:"
echo "  Gateway IP:    $HOST_IP"
echo "  LAN MAC:       $HOST_MAC"
echo "  DNS domain:    $DOMAIN_NAME"
echo "  Search domain: $DOMAIN_SEARCH"
echo


# ============================================================================
# Derive DHCP network values
# ============================================================================

# Extract the first three octets from the LAN gateway address.
#
# Example:
#   HOST_IP=192.168.3.250
#   NETWORK_PREFIX=192.168.3
NETWORK_PREFIX="${HOST_IP%.*}"

# Build the LAN subnet in CIDR notation.
#
# Example:
#   192.168.3.0/24
DHCP_SUBNET="${NETWORK_PREFIX}.0/${LAN_PREFIX}"

# Build the DHCP address pool.
#
# Example:
#   192.168.3.100 - 192.168.3.200
DHCP_POOL="${NETWORK_PREFIX}.${DHCP_RANGE_MIN} - ${NETWORK_PREFIX}.${DHCP_RANGE_MAX}"

# Build the reverse DNS zone for the /24 LAN network.
#
# Example:
#   192.168.3.0/24 -> 3.168.192.in-addr.arpa.
REVERSE_DDNS_DOMAIN=$(
    awk -F. \
        '{ print $3 "." $2 "." $1 ".in-addr.arpa." }' \
        <<< "$NETWORK_PREFIX"
)


# ============================================================================
# Display derived network configuration
# ============================================================================

echo
echo "Kea network configuration:"
echo "  Interface:      $ETH_NAME"
echo "  Gateway:        $HOST_IP"
echo "  Subnet:         $DHCP_SUBNET"
echo "  DHCP pool:      $DHCP_POOL"
echo "  Forward domain: $DOMAIN_NAME"
echo "  Reverse domain: $REVERSE_DDNS_DOMAIN"
echo "  Host MAC:       $HOST_MAC"
echo


# ============================================================================
# Install Kea DHCPv4 and DHCP-DDNS
# ============================================================================

# Refresh APT package metadata.
apt update

# Install the DHCPv4 server and the DHCP-DDNS (D2) service.
apt install kea-dhcp4-server kea-dhcp-ddns-server


# ============================================================================
# Back up existing Kea configuration
# ============================================================================

# Preserve existing Kea configuration files before replacing them.
# Missing files are expected during the first installation and are skipped.
backup_file "$FILE_KEA_DHCP4"
backup_file "$FILE_KEA_DHCP4_DDNS"
backup_file "$FILE_KEA_DHCP4_RESERVATION"


# ============================================================================
# Generate DHCP host reservations
# ============================================================================

# Create a separate reservation fragment included from kea-dhcp4.conf.
#
# Each reservation associates a client MAC address with a fixed IPv4 address
# and hostname. The hostname will later be used for DDNS updates.
cat <<EOF > "$FILE_KEA_DHCP4_RESERVATION"
# Reserve the Raspberry Pi gateway address in Kea.
#
# The gateway uses a static IPv4 address configured by Netplan and normally
# does not obtain this address from DHCP. The reservation exists primarily
# to protect the gateway address from dynamic allocation.
#
# If the DHCP pool is later expanded and includes HOST_IP, Kea will treat
# this entry as an in-pool reservation and prevent the address from being
# dynamically assigned to another client.
#
# Do not enable "reservations-out-of-pool" if HOST_IP may be included
# in the dynamic DHCP pool.
{
    "hw-address": "$HOST_MAC",
    "ip-address": "$HOST_IP",
    "hostname": "$HOST_NAME"
},
{
    "hw-address": "aa:bb:cc:dd:ee:ff",
    "ip-address": "${NETWORK_PREFIX}.101",
    "hostname": "client-1"
}
EOF


# ============================================================================
# Generate Kea DHCPv4 configuration
# ============================================================================

# Configure Kea DHCPv4 to:
#   - listen on the LAN interface,
#   - use the Memfile lease database,
#   - identify reservations by MAC address,
#   - serve the subnet derived from the Netplan LAN address,
#   - distribute the Raspberry Pi address as the default gateway,
#   - distribute the configured DNS server,
#   - load host reservations from a separate include file,
#   - prepare D2 communication while keeping DDNS updates disabled.
cat <<EOF > "$FILE_KEA_DHCP4"
{
    "Dhcp4": {
        "interfaces-config": {
            "interfaces": [
                "$ETH_NAME"
            ]
        },

        "control-socket": {
            "socket-type": "unix",
            "socket-name": "kea4-ctrl-socket"
        },

        "lease-database": {
            "type": "memfile",
            "persist": true,
            "name": "kea-leases4.csv",
            "lfc-interval": 3600
        },

        "renew-timer": 900,
        "rebind-timer": 1800,
        "valid-lifetime": 3600,

        "host-reservation-identifiers": [
            "hw-address"
        ],

        "dhcp-ddns": {
            "enable-updates": false,
            "server-ip": "127.0.0.1",
            "server-port": 53001,
            "ncr-protocol": "UDP",
            "ncr-format": "JSON"
        },

        "ddns-send-updates": false,
        "ddns-override-client-update": false,

        "subnet4": [
            {
                "id": $SUBNET_ID,
                "subnet": "$DHCP_SUBNET",
                "interface": "$ETH_NAME",
                "reservations-out-of-pool": false,

                "ddns-qualifying-suffix": "$DOMAIN_NAME",

                "pools": [
                    {
                        "pool": "$DHCP_POOL"
                    }
                ],

                "option-data": [
                    {
                        "name": "routers",
                        "data": "$HOST_IP"
                    },
                    {
                        "name": "domain-name-servers",
                        "data": "$DOMAIN_NAME_SERVER"
                    },
                    {
                        "name": "domain-name",
                        "data": "$DOMAIN_SEARCH"
                    }
                ],

                "reservations": [
                    <?include "$FILE_KEA_DHCP4_RESERVATION"?>
                ]
            }
        ],

        "loggers": [
            {
                "name": "kea-dhcp4",
                "output-options": [
                    {
                        "output": "stdout",
                        "pattern": "%-5p %m\n"
                    }
                ],
                "severity": "INFO",
                "debuglevel": 0
            }
        ]
    }
}
EOF


# ============================================================================
# Generate Kea DHCP-DDNS (D2) configuration
# ============================================================================

# Configure D2 to:
#   - accept Name Change Requests on localhost UDP port 53001,
#   - use HMAC-SHA256 TSIG authentication,
#   - manage the configured forward DNS domain,
#   - manage the reverse DNS domain derived from the LAN subnet,
#   - send future RFC 2136 updates to BIND on localhost port 53.
#
# DHCPv4 DDNS generation remains disabled until BIND is installed
# and configured in a later step.
cat <<EOF > "$FILE_KEA_DHCP4_DDNS"
{
    "DhcpDdns": {
        "ip-address": "127.0.0.1",
        "port": 53001,
        "dns-server-timeout": 500,
        "ncr-protocol": "UDP",
        "ncr-format": "JSON",

        "control-sockets": [
            {
                "socket-type": "unix",
                "socket-name": "kea-ddns-ctrl-socket"
            }
        ],

        "tsig-keys": [
            {
                "name": "kea-ddns-key.",
                "algorithm": "HMAC-SHA256",
                "secret-file": "$FILE_KEA_DDNS_TSIG"
            }
        ],

        "forward-ddns": {
            "ddns-domains": [
                {
                    "name": "$DOMAIN_NAME",
                    "key-name": "kea-ddns-key.",
                    "dns-servers": [
                        {
                            "ip-address": "127.0.0.1",
                            "port": 53
                        }
                    ]
                }
            ]
        },

        "reverse-ddns": {
            "ddns-domains": [
                {
                    "name": "$REVERSE_DDNS_DOMAIN",
                    "key-name": "kea-ddns-key.",
                    "dns-servers": [
                        {
                            "ip-address": "127.0.0.1",
                            "port": 53
                        }
                    ]
                }
            ]
        },

        "loggers": [
            {
                "name": "kea-dhcp-ddns",
                "output-options": [
                    {
                        "output": "stdout",
                        "pattern": "%-5p %m\n"
                    }
                ],
                "severity": "INFO",
                "debuglevel": 0
            }
        ]
    }
}
EOF


# ============================================================================
# Generate DDNS TSIG secret
# ============================================================================

# Preserve an existing non-empty TSIG secret.
#
# Regenerating this secret after BIND has been configured would break
# authenticated DDNS updates until the same new secret was also installed
# in the BIND configuration.
if [ -s "$FILE_KEA_DDNS_TSIG" ]; then

    echo "Existing TSIG secret found: $FILE_KEA_DDNS_TSIG"
    echo "A new TSIG key was not generated."

else

    # Create the TSIG secret file with restrictive initial permissions.
    install \
        -o root \
        -g "$KEA_GROUP" \
        -m 0640 \
        /dev/null \
        "$FILE_KEA_DDNS_TSIG"

    # Generate a random 256-bit TSIG secret encoded as Base64.
    openssl rand -base64 32 > "$FILE_KEA_DDNS_TSIG"

    echo "New TSIG key created: $FILE_KEA_DDNS_TSIG"

fi


# ============================================================================
# Set Kea file permissions
# ============================================================================

# Apply consistent ownership and restrictive permissions and verify that
# the _kea service account can read every required configuration file.
set_kea_privileges "$FILE_KEA_DHCP4"
set_kea_privileges "$FILE_KEA_DHCP4_RESERVATION"
set_kea_privileges "$FILE_KEA_DHCP4_DDNS"
set_kea_privileges "$FILE_KEA_DDNS_TSIG"


# ============================================================================
# Validate generated Kea configuration
# ============================================================================

# Validate DHCPv4 using the same account as the systemd service.
runuser -u "$KEA_USER" -- \
    /usr/sbin/kea-dhcp4 \
    -t "$FILE_KEA_DHCP4"

# Validate DHCP-DDNS using the same account as the systemd service.
runuser -u "$KEA_USER" -- \
    /usr/sbin/kea-dhcp-ddns \
    -t "$FILE_KEA_DHCP4_DDNS"


# ============================================================================
# Enable and restart Kea services
# ============================================================================

# Enable both services for automatic startup during boot.
systemctl enable kea-dhcp4-server.service
systemctl enable kea-dhcp-ddns-server.service

# Restart both services with the generated configuration.
systemctl restart kea-dhcp4-server.service
systemctl restart kea-dhcp-ddns-server.service


# ============================================================================
# Verify Kea service state
# ============================================================================

# Check whether the Kea DHCPv4 service is enabled at boot.
systemctl is-enabled kea-dhcp4-server.service

# Check whether the Kea DHCPv4 service is currently running.
systemctl is-active kea-dhcp4-server.service

# Check whether the Kea DHCP-DDNS service is enabled at boot.
systemctl is-enabled kea-dhcp-ddns-server.service

# Check whether the Kea DHCP-DDNS service is currently running.
systemctl is-active kea-dhcp-ddns-server.service


# ============================================================================
# Summary
# ============================================================================

echo
echo "Kea DHCP configuration completed successfully."
echo
printf '%-32s | %s\n' 'Parameter' 'Value'
printf '%-32s-+-%s\n' '--------------------------------' '----------------------------------------------'
printf '%-32s | %s\n' 'LAN interface' "$ETH_NAME"
printf '%-32s | %s\n' 'Gateway hostname' "$HOST_NAME"
printf '%-32s | %s\n' 'Gateway LAN IPv4' "$HOST_IP/$LAN_PREFIX"
printf '%-32s | %s\n' 'Gateway LAN MAC' "$HOST_MAC"
printf '%-32s | %s\n' 'DHCP subnet' "$DHCP_SUBNET"
printf '%-32s | %s\n' 'DHCP pool' "$DHCP_POOL"
printf '%-32s | %s\n' 'DHCP subnet ID' "$SUBNET_ID"
printf '%-32s | %s\n' 'DHCP router option' "$HOST_IP"
printf '%-32s | %s\n' 'DHCP DNS server option' "$DOMAIN_NAME_SERVER (temporary, until BIND)"
printf '%-32s | %s\n' 'DNS search domain' "$DOMAIN_SEARCH"
printf '%-32s | %s\n' 'Forward DDNS domain' "$DOMAIN_NAME"
printf '%-32s | %s\n' 'Reverse DDNS domain' "$REVERSE_DDNS_DOMAIN"
printf '%-32s | %s\n' 'DDNS updates' 'disabled until BIND is configured'
printf '%-32s | %s\n' 'Kea D2 listener' '127.0.0.1:53001/UDP'
printf '%-32s | %s\n' 'Kea DHCPv4 service' 'enabled, active'
printf '%-32s | %s\n' 'Kea DHCP-DDNS service' 'enabled, active'
printf '%-32s | %s\n' 'Configuration validation' 'passed (as _kea)'
printf '%-32s | %s\n' 'DHCPv4 configuration' "$FILE_KEA_DHCP4"
printf '%-32s | %s\n' 'DHCP-DDNS configuration' "$FILE_KEA_DHCP4_DDNS"
printf '%-32s | %s\n' 'DHCP reservations' "$FILE_KEA_DHCP4_RESERVATION"
printf '%-32s | %s\n' 'DDNS TSIG secret file' "$FILE_KEA_DDNS_TSIG"
