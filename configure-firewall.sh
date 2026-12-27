#!/bin/bash

# Stop immediately if any command fails.
set -e

# Require root privileges.
if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi


# ============================================================================
# Paths and file names
# ============================================================================

# nftables configuration directory.
DIR_NFTABLES="/etc/nftables.d"

# Raspberry Pi gateway host firewall configuration.
FILE_NFTABLES_FIREWALL="$DIR_NFTABLES/rpi-gateway-firewall.conf"

# Main nftables configuration file.
FILE_NFTABLES_MAIN="/etc/nftables.conf"


# ============================================================================
# Network defaults
# ============================================================================

# Default LAN interface.
ETH_NAME="eth0"

# Default WAN interface.
WLAN_NAME="wlan0"

# SSH port used by the gateway.
SSH_PORT=22


# ============================================================================
# Functions
# ============================================================================

# Create a timestamped backup of an existing file.
backup_file() {
    local FILE_NAME="$1"
    local NOW

    if [ ! -f "$FILE_NAME" ]; then
        return 0
    fi

    NOW=$(date +"%Y%m%d-%H%M%S")

    cp -a "$FILE_NAME" "${FILE_NAME}.${NOW}.bak"

    echo "Backup created: ${FILE_NAME}.${NOW}.bak"
}


# ============================================================================
# Select network interfaces
# ============================================================================

echo
echo "WARNING: This script does not rename network interfaces."
echo "The LAN and WAN interface names must already exist under their final"
echo "persistent names before this script is run."
echo
echo "Available network interfaces:"
echo

ip -br link

echo


# Ask for the LAN interface name. Press Enter to keep the default.
while true; do

    IFS= read -r -p "LAN interface name [$ETH_NAME]: " INPUT_ETH_NAME

    if [ -z "$INPUT_ETH_NAME" ]; then
        INPUT_ETH_NAME="$ETH_NAME"
    fi

    if ip link show "$INPUT_ETH_NAME" >/dev/null 2>&1; then
        ETH_NAME="$INPUT_ETH_NAME"
        break
    fi

    echo "ERROR: Network interface '$INPUT_ETH_NAME' does not exist."
    echo "Select one of the interfaces listed above."

done


# Ask for the WAN interface name. Press Enter to keep the default.
while true; do

    IFS= read -r -p "WAN/WLAN interface name [$WLAN_NAME]: " INPUT_WLAN_NAME

    if [ -z "$INPUT_WLAN_NAME" ]; then
        INPUT_WLAN_NAME="$WLAN_NAME"
    fi

    if ! ip link show "$INPUT_WLAN_NAME" >/dev/null 2>&1; then
        echo "ERROR: Network interface '$INPUT_WLAN_NAME' does not exist."
        echo "Select one of the interfaces listed above."
        continue
    fi

    if [ "$ETH_NAME" = "$INPUT_WLAN_NAME" ]; then
        echo "ERROR: LAN and WAN interfaces cannot use the same name."
        continue
    fi

    WLAN_NAME="$INPUT_WLAN_NAME"
    break

done


# ============================================================================
# Detect active LAN IPv4 network
# ============================================================================

# Read the current global IPv4 address from the selected LAN interface.
# The current gateway design supports a single /24 LAN network.
LAN_ADDRESS=$(
    ip -4 -o addr show dev "$ETH_NAME" scope global \
        | awk '{ print $4; exit }'
)

if [ -z "$LAN_ADDRESS" ]; then
    echo "ERROR: No global IPv4 address found on LAN interface '$ETH_NAME'."
    echo "Configure and apply the LAN address before running this script."
    exit 1
fi

HOST_IP="${LAN_ADDRESS%/*}"
LAN_PREFIX="${LAN_ADDRESS#*/}"

if [ "$LAN_PREFIX" -ne 24 ]; then
    echo "ERROR: Current gateway configuration supports only a /24 LAN."
    echo "Detected LAN address: $LAN_ADDRESS"
    exit 1
fi

# The /24 design allows the subnet to be derived from the first three octets.
NETWORK_PREFIX="${HOST_IP%.*}"
LAN_SUBNET="${NETWORK_PREFIX}.0/${LAN_PREFIX}"


echo
echo "Detected network configuration:"
echo "  LAN interface: $ETH_NAME"
echo "  LAN address:   $HOST_IP/$LAN_PREFIX"
echo "  LAN subnet:    $LAN_SUBNET"
echo "  WAN interface: $WLAN_NAME"
echo "  SSH port:      $SSH_PORT"
echo


# ============================================================================
# Check nftables installation
# ============================================================================

if ! command -v nft >/dev/null 2>&1; then
    echo "ERROR: nftables is not installed."
    echo
    echo "Install it using:"
    echo "  apt update"
    echo "  apt install nftables"
    exit 1
fi


# ============================================================================
# Create configuration directory
# ============================================================================

mkdir -p "$DIR_NFTABLES"


# ============================================================================
# Back up existing configuration
# ============================================================================

backup_file "$FILE_NFTABLES_FIREWALL"
backup_file "$FILE_NFTABLES_MAIN"


# ============================================================================
# Generate nftables host firewall configuration
# ============================================================================

cat > "$FILE_NFTABLES_FIREWALL" <<EOF
# Raspberry Pi gateway host firewall.
#
# Protect services running directly on the Raspberry Pi.
#
# INPUT policy:
#   - allow established and related traffic,
#   - drop invalid traffic,
#   - allow loopback traffic,
#   - allow required LAN services,
#   - allow WAN DHCPv4 replies,
#   - drop everything else.
#
# LAN interface: $ETH_NAME
# LAN subnet:    $LAN_SUBNET
# WAN interface: $WLAN_NAME


table inet rpi_gateway_firewall {

    chain input {
        type filter hook input priority filter;
        policy drop;

        # Drop invalid connection tracking states.
        ct state invalid drop

        # Allow packets belonging to established or related connections.
        ct state established,related accept

        # Allow local communication between services.
        iifname "lo" accept


        # ====================================================================
        # WAN
        # ====================================================================

        # Allow DHCPv4 replies from the upstream DHCP server.
        # A DHCP client may receive traffic before it has an IPv4 address,
        # therefore this rule must not depend on the current WAN address.
        iifname "$WLAN_NAME" udp sport 67 udp dport 68 accept


        # ====================================================================
        # LAN
        # ====================================================================

        # Allow DHCPv4 requests from LAN clients.
        # A client may initially use 0.0.0.0 before receiving a lease, so this
        # rule intentionally does not restrict the source IPv4 address.
        iifname "$ETH_NAME" udp sport 68 udp dport 67 accept

        # Allow DNS queries from the configured LAN network.
        iifname "$ETH_NAME" ip saddr $LAN_SUBNET udp dport 53 accept
        iifname "$ETH_NAME" ip saddr $LAN_SUBNET tcp dport 53 accept

        # Allow SSH administration only from the configured LAN network.
        iifname "$ETH_NAME" ip saddr $LAN_SUBNET tcp dport $SSH_PORT accept

        # Allow IPv4 ICMP from the LAN for diagnostics and normal network
        # operation. New ICMP traffic from the WAN remains blocked.
        iifname "$ETH_NAME" ip saddr $LAN_SUBNET ip protocol icmp accept
    }
}
EOF


# ============================================================================
# Set firewall file permissions
# ============================================================================

chown root:root "$FILE_NFTABLES_FIREWALL"
chmod 644 "$FILE_NFTABLES_FIREWALL"


# ============================================================================
# Validate firewall module
# ============================================================================

echo
echo "Validating host firewall configuration..."

nft -c -f "$FILE_NFTABLES_FIREWALL"

echo "Host firewall configuration syntax OK."


# ============================================================================
# Create main nftables configuration if it does not exist
# ============================================================================

if [ ! -f "$FILE_NFTABLES_MAIN" ]; then

    echo
    echo "Creating $FILE_NFTABLES_MAIN..."

    cat > "$FILE_NFTABLES_MAIN" <<EOF
#!/usr/sbin/nft -f

flush ruleset
EOF

    chown root:root "$FILE_NFTABLES_MAIN"
    chmod 644 "$FILE_NFTABLES_MAIN"

fi


# ============================================================================
# Add firewall configuration to main nftables configuration
# ============================================================================

INCLUDE_FIREWALL="include \"$FILE_NFTABLES_FIREWALL\""

if ! grep -Fqx "$INCLUDE_FIREWALL" "$FILE_NFTABLES_MAIN"; then

    echo
    echo "Adding firewall include to $FILE_NFTABLES_MAIN..."

    printf '\n# Raspberry Pi gateway host firewall.\n%s\n' \
        "$INCLUDE_FIREWALL" >> "$FILE_NFTABLES_MAIN"

else

    echo
    echo "Firewall include already exists in $FILE_NFTABLES_MAIN."

fi


# ============================================================================
# Validate complete nftables configuration
# ============================================================================

echo
echo "Validating complete nftables configuration..."

nft -c -f "$FILE_NFTABLES_MAIN"

echo "Complete nftables configuration syntax OK."


# ============================================================================
# Display generated configuration before applying
# ============================================================================

echo
echo "=== $FILE_NFTABLES_FIREWALL ==="
cat "$FILE_NFTABLES_FIREWALL"


# ============================================================================
# Apply configuration
# ============================================================================

echo
echo "WARNING:"
echo "Applying the firewall changes the INPUT policy to DROP."
echo "Only explicitly allowed traffic will be accepted by this firewall."
echo
echo "Allowed inbound traffic:"
echo "  loopback                         -> all"
echo "  established/related             -> all"
echo "  $WLAN_NAME DHCP server replies     -> UDP 67 -> 68"
echo "  $ETH_NAME DHCP client requests     -> UDP 68 -> 67"
echo "  $ETH_NAME from $LAN_SUBNET -> DNS UDP/53"
echo "  $ETH_NAME from $LAN_SUBNET -> DNS TCP/53"
echo "  $ETH_NAME from $LAN_SUBNET -> SSH TCP/$SSH_PORT"
echo "  $ETH_NAME from $LAN_SUBNET -> IPv4 ICMP"
echo
echo "All other new INPUT traffic will be dropped."
echo
echo "The generated configuration has already been validated."
echo

read -r -p \
    "Apply the new firewall configuration now? [y/N]: " \
    APPLY_FIREWALL

APPLIED_FIREWALL=false

case "$APPLY_FIREWALL" in
    [Yy]|[Yy][Ee][Ss])

        echo
        echo "Enabling nftables service..."

        systemctl enable nftables

        echo
        echo "Loading nftables configuration..."

        systemctl restart nftables

        APPLIED_FIREWALL=true

        ;;

    *)

        echo
        echo "The new firewall configuration was not applied."
        echo
        echo "The generated files remain on disk."
        echo
        echo "They may be applied later using:"
        echo "  systemctl restart nftables"
        echo
        echo "NOTE:"
        echo "Because the firewall is included from the persistent nftables"
        echo "configuration, it may become active after a future reboot if the"
        echo "nftables service is already enabled."

        ;;

esac


# ============================================================================
# Verify active configuration
# ============================================================================

if [ "$APPLIED_FIREWALL" = true ]; then

    echo
    echo "nftables service status:"

    systemctl is-enabled nftables
    systemctl is-active nftables

    echo
    echo "=== Host firewall table ==="

    nft list table inet rpi_gateway_firewall

fi


# ============================================================================
# Summary
# ============================================================================
# Report the generated configuration without confusing it with active rules.
if [ "$APPLIED_FIREWALL" = true ]; then
    CONFIGURATION_STATE="applied"
    INPUT_POLICY_STATE="drop (active)"
    NFTABLES_SERVICE_STATE="enabled and restarted"
else
    CONFIGURATION_STATE="generated and validated, not applied"
    INPUT_POLICY_STATE="drop (configured, not applied)"
    NFTABLES_SERVICE_STATE="unchanged"
fi

echo
echo "Host firewall configuration completed successfully."
echo
printf '%-32s | %s\n' "Parameter" "Value"
printf '%s\n' '---------------------------------+----------------------------------------------'
printf '%-32s | %s\n' "LAN interface" "$ETH_NAME"
printf '%-32s | %s\n' "LAN IPv4 address" "$HOST_IP/$LAN_PREFIX"
printf '%-32s | %s\n' "LAN subnet" "$LAN_SUBNET"
printf '%-32s | %s\n' "WAN interface" "$WLAN_NAME"
printf '%-32s | %s\n' "Firewall scope" "INPUT (traffic to the gateway)"
printf '%-32s | %s\n' "INPUT policy" "$INPUT_POLICY_STATE"
printf '%-32s | %s\n' "Invalid connections" "dropped"
printf '%-32s | %s\n' "Established / related" "allowed"
printf '%-32s | %s\n' "Loopback" "allowed"
printf '%-32s | %s\n' "WAN DHCPv4 replies" "UDP 67 -> 68 via $WLAN_NAME"
printf '%-32s | %s\n' "LAN DHCPv4 requests" "UDP 68 -> 67 via $ETH_NAME"
printf '%-32s | %s\n' "LAN DNS" "UDP/TCP 53 from $LAN_SUBNET"
printf '%-32s | %s\n' "LAN SSH" "TCP $SSH_PORT from $LAN_SUBNET"
printf '%-32s | %s\n' "LAN IPv4 ICMP" "allowed from $LAN_SUBNET"
printf '%-32s | %s\n' "FORWARD / NAT" "not modified by this script"
printf '%-32s | %s\n' "Host firewall configuration" "$FILE_NFTABLES_FIREWALL"
printf '%-32s | %s\n' "Main nftables configuration" "$FILE_NFTABLES_MAIN"
printf '%-32s | %s\n' "nftables service" "$NFTABLES_SERVICE_STATE"
printf '%-32s | %s\n' "Configuration validation" "passed"
printf '%-32s | %s\n' "Configuration state" "$CONFIGURATION_STATE"
