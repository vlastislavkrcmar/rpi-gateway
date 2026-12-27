#!/bin/bash

# Stop immediately if any command fails.
set -e


# ============================================================================
# Require root privileges
# ============================================================================

if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi


# ============================================================================
# Paths and file names
# ============================================================================

# sysctl configuration directory.
DIR_SYSCTL="/etc/sysctl.d"

# Raspberry Pi gateway sysctl configuration.
FILE_SYSCTL="$DIR_SYSCTL/60-rpi-gateway.conf"

# nftables configuration directory.
DIR_NFTABLES="/etc/nftables.d"

# Raspberry Pi gateway nftables configuration.
FILE_NFTABLES="$DIR_NFTABLES/rpi-gateway-nftables.conf"

# Main nftables configuration file.
FILE_NFTABLES_MAIN="/etc/nftables.conf"


# ============================================================================
# Network defaults
# ============================================================================

# Default LAN interface.
ETH_NAME="eth0"

# Default WAN interface.
WLAN_NAME="wlan0"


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
echo "The LAN and WAN interface names must already be configured persistently"
echo "and must exist under those names before this script is run."
echo "Configure persistent interface names first (for example with configure-network.sh)"
echo "and reboot before running this script if the names were changed."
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
# Detect LAN IPv4 network
# ============================================================================

# Read the current global IPv4 address from the selected LAN interface.
# The gateway design currently supports a single /24 LAN network.
LAN_ADDRESS=$(
    ip -4 -o addr show dev "$ETH_NAME" scope global \
        | awk '{ print $4; exit }'
)

if [ -z "$LAN_ADDRESS" ]; then
    echo "ERROR: No global IPv4 address found on LAN interface '$ETH_NAME'."
    echo "Configure the LAN address before running this script."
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
echo "Selected network configuration:"
echo "  LAN interface: $ETH_NAME"
echo "  LAN address:   $HOST_IP/$LAN_PREFIX"
echo "  LAN subnet:    $LAN_SUBNET"
echo "  WAN interface: $WLAN_NAME"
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
# Create configuration directories
# ============================================================================

mkdir -p "$DIR_SYSCTL"
mkdir -p "$DIR_NFTABLES"


# ============================================================================
# Back up existing configuration
# ============================================================================

backup_file "$FILE_SYSCTL"
backup_file "$FILE_NFTABLES"
backup_file "$FILE_NFTABLES_MAIN"


# ============================================================================
# Generate IPv4 forwarding configuration
# ============================================================================

cat > "$FILE_SYSCTL" <<EOF
# Raspberry Pi gateway kernel configuration.

# Enable IPv4 packet forwarding.
net.ipv4.ip_forward=1
EOF

chown root:root "$FILE_SYSCTL"
chmod 644 "$FILE_SYSCTL"


# ============================================================================
# Generate nftables gateway configuration
# ============================================================================

cat > "$FILE_NFTABLES" <<EOF
# Raspberry Pi LAN-WAN gateway configuration.
#
# LAN: $ETH_NAME
# WAN: $WLAN_NAME


# ============================================================================
# Packet forwarding
# ============================================================================

table inet rpi_gateway_filter {

    chain forward {
        type filter hook forward priority filter + 10;
        policy drop;

        # Drop invalid connections.
        ct state invalid drop

        # Allow established and related connections.
        ct state established,related accept

        # Allow new connections from LAN to WAN.
        iifname "$ETH_NAME" oifname "$WLAN_NAME" accept
    }
}


# ============================================================================
# IPv4 NAT
# ============================================================================

table ip rpi_gateway_nat {

    chain postrouting {
        type nat hook postrouting priority srcnat;
        policy accept;

        # Masquerade LAN traffic leaving through WAN.
        iifname "$ETH_NAME" oifname "$WLAN_NAME" masquerade
    }
}
EOF


# ============================================================================
# Set nftables file permissions
# ============================================================================

chown root:root "$FILE_NFTABLES"
chmod 644 "$FILE_NFTABLES"


# ============================================================================
# Validate individual nftables module
# ============================================================================

echo
echo "Validating gateway nftables configuration..."

nft -c -f "$FILE_NFTABLES"

echo "Gateway nftables configuration syntax OK."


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
# Add gateway configuration to main nftables configuration
# ============================================================================

INCLUDE_GATEWAY="include \"$FILE_NFTABLES\""

if ! grep -Fqx "$INCLUDE_GATEWAY" "$FILE_NFTABLES_MAIN"; then

    echo
    echo "Adding gateway include to $FILE_NFTABLES_MAIN..."

    printf '\n# Raspberry Pi LAN-WAN gateway.\n%s\n' \
        "$INCLUDE_GATEWAY" >> "$FILE_NFTABLES_MAIN"

else

    echo
    echo "Gateway include already exists in $FILE_NFTABLES_MAIN."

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
echo "=== $FILE_SYSCTL ==="
cat "$FILE_SYSCTL"

echo
echo "=== $FILE_NFTABLES ==="
cat "$FILE_NFTABLES"


# ============================================================================
# Apply configuration
# ============================================================================

echo
echo "WARNING:"
echo "Applying the nftables configuration may interrupt active network"
echo "connections, including the current SSH session."
echo
echo "The generated configuration has already been validated."
echo

read -r -p \
    "Apply the new gateway and nftables configuration now? [y/N]: " \
    APPLY_NFTABLES

APPLIED_NFTABLES=false

case "$APPLY_NFTABLES" in
    [Yy]|[Yy][Ee][Ss])

        echo
        echo "Enabling IPv4 packet forwarding..."

        # Apply forwarding only after all nftables files have passed validation.
        sysctl -p "$FILE_SYSCTL"

        echo
        echo "Enabling nftables service..."

        systemctl enable nftables

        echo
        echo "Loading nftables configuration..."

        systemctl restart nftables

        APPLIED_NFTABLES=true

        ;;

    *)

        echo
        echo "The new gateway and nftables configuration was not applied."
        echo
        echo "The generated files remain on disk."
        echo
        echo "They may be applied later using:"
        echo "  sysctl -p $FILE_SYSCTL"
        echo "  systemctl restart nftables"
        echo
        echo "NOTE:"
        echo "Because these are persistent configuration files, they may also"
        echo "become active after a future reboot if the corresponding services"
        echo "are already enabled."

        ;;

esac


# ============================================================================
# Verify active configuration
# ============================================================================

if [ "$APPLIED_NFTABLES" = true ]; then

    echo
    echo "IPv4 forwarding status:"

    sysctl net.ipv4.ip_forward

    echo
    echo "nftables service status:"

    systemctl is-enabled nftables
    systemctl is-active nftables

    echo
    echo "=== Gateway filter table ==="

    nft list table inet rpi_gateway_filter

    echo
    echo "=== Gateway NAT table ==="

    nft list table ip rpi_gateway_nat

fi


# ============================================================================
# Summary
# ============================================================================

# Report what was configured, distinguishing files on disk from active rules.
if [ "$APPLIED_NFTABLES" = true ]; then
    CONFIGURATION_STATE="applied"
    FORWARDING_STATE="enabled"
    NFTABLES_SERVICE_STATE="enabled and restarted"
else
    CONFIGURATION_STATE="generated and validated, not applied"
    FORWARDING_STATE="configured, not applied"
    NFTABLES_SERVICE_STATE="unchanged"
fi

echo
echo "LAN-WAN gateway configuration completed successfully."
echo
printf '%-32s | %s\n' "Parameter" "Value"
printf '%s\n' '---------------------------------+----------------------------------------------'
printf '%-32s | %s\n' "LAN interface" "$ETH_NAME"
printf '%-32s | %s\n' "LAN IPv4 address" "$HOST_IP/$LAN_PREFIX"
printf '%-32s | %s\n' "LAN subnet" "$LAN_SUBNET"
printf '%-32s | %s\n' "WAN interface" "$WLAN_NAME"
printf '%-32s | %s\n' "IPv4 forwarding" "$FORWARDING_STATE"
printf '%-32s | %s\n' "FORWARD policy" "drop; LAN -> WAN allowed"
printf '%-32s | %s\n' "IPv4 NAT" "masquerade via $WLAN_NAME"
printf '%-32s | %s\n' "sysctl configuration" "$FILE_SYSCTL"
printf '%-32s | %s\n' "Gateway nftables configuration" "$FILE_NFTABLES"
printf '%-32s | %s\n' "Main nftables configuration" "$FILE_NFTABLES_MAIN"
printf '%-32s | %s\n' "nftables service" "$NFTABLES_SERVICE_STATE"
printf '%-32s | %s\n' "Configuration validation" "passed"
printf '%-32s | %s\n' "Configuration state" "$CONFIGURATION_STATE"
