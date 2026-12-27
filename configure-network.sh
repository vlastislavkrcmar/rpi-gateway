#!/bin/bash

# Stop immediately if any command fails.
set -e

# Require root privileges.
if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi


# ============================================================================
# Network interface names
# ============================================================================

ETH_NAME="eth0"
WLAN_NAME="wlan0"


# ============================================================================
# Paths and file names
# ============================================================================

# systemd-network link configuration directory.
DIR_NETWORK="/etc/systemd/network"

# Persistent interface naming files.
FILE_NET_LAN="$DIR_NETWORK/10-rpi-gateway-lan.link"
FILE_NET_WLAN="$DIR_NETWORK/11-rpi-gateway-wlan.link"

# Netplan configuration directory.
DIR_NETPLAN="/etc/netplan"

# Netplan configuration file.
FILE_NETPLAN="$DIR_NETPLAN/60-rpi-gateway.yaml"


# ============================================================================
# Variables
# ============================================================================

declare -A WIFI_CONFIG
declare -A WIFI_PRIORITY


# ============================================================================
# Functions
# ============================================================================

# Validate MAC address syntax.
validate_mac() {
    local mac="$1"

    [[ "$mac" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]
}


# Validate IPv4 address syntax.
validate_ipv4() {
    local ip="$1"
    local -a octets
    local octet

    IFS='.' read -r -a octets <<< "$ip"

    # IPv4 address must contain exactly four octets.
    [ "${#octets[@]}" -eq 4 ] || return 1

    for octet in "${octets[@]}"; do

        # Each octet must contain only decimal digits.
        [[ "$octet" =~ ^[0-9]{1,3}$ ]] || return 1

        # Each octet must be in range 0-255.
        (( 10#$octet <= 255 )) || return 1

    done

    return 0
}


# Validate DNS domain name.
validate_domain() {
    local domain="$1"
    local -a labels
    local label

    # Remove an optional trailing dot.
    domain="${domain%.}"

    # Domain must not be empty and must not exceed 253 characters.
    if [ -z "$domain" ] || [ "${#domain}" -gt 253 ]; then
        return 1
    fi

    # Require at least two DNS labels.
    [[ "$domain" == *.* ]] || return 1

    IFS='.' read -r -a labels <<< "$domain"

    for label in "${labels[@]}"; do

        # Each DNS label must contain 1-63 characters.
        if [ -z "$label" ] || [ "${#label}" -gt 63 ]; then
            return 1
        fi

        # Labels may contain letters, numbers and hyphens,
        # but cannot start or end with a hyphen.
        if [[ ! "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]; then
            return 1
        fi

    done

    return 0
}


# Escape a value for use inside a YAML double-quoted string.
yaml_quote() {
    local value="$1"

    value=${value//\\/\\\\}
    value=${value//\"/\\\"}

    printf '"%s"' "$value"
}


# ============================================================================
# Display available network interfaces
# ============================================================================

echo
echo "Available network interfaces:"
echo

ip -br link

echo


# ============================================================================
# Select MAC address for LAN / eth0
# ============================================================================

while true; do

    IFS= read -r -p "MAC of $ETH_NAME: " ETH0_MAC

    if validate_mac "$ETH0_MAC"; then
        break
    fi

    echo "ERROR: Invalid MAC address format."
    echo "Expected format: aa:bb:cc:dd:ee:ff"

done


# ============================================================================
# Select MAC address for WLAN / wlan0
# ============================================================================

while true; do

    IFS= read -r -p "MAC of $WLAN_NAME: " WLAN0_MAC

    if validate_mac "$WLAN0_MAC"; then
        break
    fi

    echo "ERROR: Invalid MAC address format."
    echo "Expected format: aa:bb:cc:dd:ee:ff"

done


# Convert MAC addresses to lowercase.
ETH0_MAC="${ETH0_MAC,,}"
WLAN0_MAC="${WLAN0_MAC,,}"


# Check that different MAC addresses were selected.
if [ "$ETH0_MAC" = "$WLAN0_MAC" ]; then
    echo "ERROR: $ETH_NAME and $WLAN_NAME cannot use the same MAC address."
    exit 1
fi


echo
echo "Selected interfaces:"
echo "$ETH_NAME  -> $ETH0_MAC"
echo "$WLAN_NAME -> $WLAN0_MAC"
echo


# ============================================================================
# LAN static IP address
# ============================================================================

while true; do

    IFS= read -r -p \
        "Static IPv4 address of $ETH_NAME (without /24): " \
        HOST_IP

    if validate_ipv4 "$HOST_IP"; then
        break
    fi

    echo "ERROR: Invalid IPv4 address."
    echo "Example: 192.168.1.1"

done


# ============================================================================
# Internal DNS search domain
# ============================================================================

while true; do

    IFS= read -r -p \
        "Internal DNS search domain (example: int.example.com): " \
        DOMAIN_SEARCH

    # Remove an optional trailing dot.
    DOMAIN_SEARCH="${DOMAIN_SEARCH%.}"

    if validate_domain "$DOMAIN_SEARCH"; then
        break
    fi

    echo "ERROR: Invalid DNS domain."
    echo "Example: int.example.com"

done

# Normalize the domain to lowercase.
DOMAIN_SEARCH="${DOMAIN_SEARCH,,}"


echo
echo "Internal DNS search domain:"
echo "  $DOMAIN_SEARCH"
echo


# ============================================================================
# Create persistent network interface names
# ============================================================================

# Make sure the systemd-network directory exists.
mkdir -p "$DIR_NETWORK"


# Create persistent LAN interface configuration.
cat > "$FILE_NET_LAN" <<EOF
[Match]
MACAddress=$ETH0_MAC

[Link]
Name=$ETH_NAME
EOF


# Create persistent WLAN interface configuration.
cat > "$FILE_NET_WLAN" <<EOF
[Match]
MACAddress=$WLAN0_MAC

[Link]
Name=$WLAN_NAME
EOF


# Set ownership and permissions of .link files.
chown root:root "$FILE_NET_LAN" "$FILE_NET_WLAN"
chmod 644 "$FILE_NET_LAN" "$FILE_NET_WLAN"


# ============================================================================
# Display generated systemd-network configuration
# ============================================================================

echo
echo "=== $FILE_NET_LAN ==="
cat "$FILE_NET_LAN"

echo
echo "=== $FILE_NET_WLAN ==="
cat "$FILE_NET_WLAN"

echo


# ============================================================================
# Wi-Fi configuration
# ============================================================================

# ============================================================================
# Display available Wi-Fi networks
# ============================================================================

# The "iw" utility is not necessarily installed on a minimal Ubuntu Server
# installation. If available, use it to display detected SSIDs so the
# administrator can enter the network name exactly, including letter case.
#
# The Wi-Fi configuration itself does not depend on this command, so failure
# to scan should not stop the installation.

if command -v iw >/dev/null 2>&1; then

    echo
    echo "Available Wi-Fi networks:"

    iw dev "$WLAN_NAME" scan 2>/dev/null \
        | awk -F'SSID: ' '/SSID:/ && $2 != "" { print $2 }' \
        | sort -u \
        | sed 's/^/  /' \
        || echo "  Unable to scan Wi-Fi networks."

else

    echo
    echo "The 'iw' command is not installed."
    echo "Available Wi-Fi networks cannot be displayed."
    echo
    echo "To enable Wi-Fi scanning, install it using:"
    echo "  apt install iw"

fi


# The priority range 100-950 in steps of 50 provides 18 unique values.
while true; do

    if [ "${#WIFI_CONFIG[@]}" -ge 18 ]; then
        echo "All 18 available Wi-Fi priorities have been assigned."
        break
    fi

    IFS= read -r -p \
        "Enter SSID (or press Enter to finish): " \
        SSID

    # Empty SSID finishes Wi-Fi network entry.
    if [ -z "$SSID" ]; then
        break
    fi

    # Each SSID may appear only once in the generated configuration.
    if [[ -n "${WIFI_CONFIG[$SSID]+present}" ]]; then
        echo "ERROR: SSID '$SSID' has already been configured."
        continue
    fi

    # Ask for priority immediately after SSID, before the Wi-Fi password.
    # Higher numbers mean higher preference; Netplan ignores this metadata.
    while true; do

        IFS= read -r -p \
            "Priority for $SSID [100] (100-950, step 50): " \
            SSID_PRIORITY

        SSID_PRIORITY="${SSID_PRIORITY:-100}"

        if ! [[ "$SSID_PRIORITY" =~ ^[1-9][0-9]{2}$ ]] ||
           ! (( SSID_PRIORITY <= 950 && SSID_PRIORITY % 50 == 0 )); then
            echo "ERROR: Priority must be 100-950 in steps of 50."
            continue
        fi

        # Do not assign the same priority to two different SSIDs.
        PRIORITY_USED=false
        for EXISTING_PRIORITY in "${WIFI_PRIORITY[@]}"; do
            if [ "$EXISTING_PRIORITY" = "$SSID_PRIORITY" ]; then
                PRIORITY_USED=true
                break
            fi
        done

        if [ "$PRIORITY_USED" = true ]; then
            echo "ERROR: Priority $SSID_PRIORITY is already assigned to another Wi-Fi network."
            continue
        fi

        break

    done


    # Ask for Wi-Fi password.
    while true; do

        IFS= read -r -s \
            -p "Enter password for $SSID (8-63 characters): " \
            SSID_PASS

        echo


        IFS= read -r -s \
            -p "Retype password for $SSID: " \
            SSID_PASS_RETYPE

        echo


        # Compare entered passwords.
        if [ "$SSID_PASS" != "$SSID_PASS_RETYPE" ]; then

            echo "Passwords do not match. Please try again."


        # Validate WPA/WPA2 passphrase length.
        elif [[ ${#SSID_PASS} -lt 8 || ${#SSID_PASS} -gt 63 ]]; then

            echo "Passphrase must be between 8 and 63 characters."


        else

            break

        fi

    done

    WIFI_CONFIG["$SSID"]="$SSID_PASS"
    WIFI_PRIORITY["$SSID"]="$SSID_PRIORITY"

done


# At least one Wi-Fi network must be configured.
if [ "${#WIFI_CONFIG[@]}" -eq 0 ]; then
    echo "ERROR: No Wi-Fi networks configured."
    exit 1
fi


# ============================================================================
# Generate Netplan configuration
# ============================================================================

# Make sure the Netplan directory exists.
mkdir -p "$DIR_NETPLAN"

# Create the Netplan file with restrictive permissions before writing any
# Wi-Fi credentials to it.
install \
    -o root \
    -g root \
    -m 0600 \
    /dev/null \
    "$FILE_NETPLAN"


# Generate Netplan YAML configuration.
{
    cat <<EOF
# Raspberry Pi gateway network configuration.
#
# Wi-Fi security note:
#
# During testing on Raspberry Pi 5, a mixed WPA2/WPA3 configuration resulted
# in unreliable Wi-Fi association with the tested access point.
#
# The generated wpa_supplicant configuration previously allowed WPA-PSK,
# WPA-PSK-SHA256 and SAE. In the tested environment, SAE/WPA3 association
# was unreliable while WPA2 remained stable.
#
# For this reason, Wi-Fi networks generated by this configuration explicitly
# use PSK key management and do not enable SAE/WPA3.
#
# If WPA3 is required in the future, this configuration should be reviewed
# and tested with the target access point before enabling SAE.

network:
  version: 2
  renderer: networkd

  ethernets:
    $ETH_NAME:
      dhcp4: false
      dhcp6: false
      accept-ra: false
      link-local: []
      addresses:
        - $HOST_IP/24
      nameservers:
        addresses:
          - $HOST_IP
        search:
          - $DOMAIN_SEARCH
      optional: true

  wifis:
    $WLAN_NAME:
      dhcp4: true
      dhcp6: false
      accept-ra: false
      optional: true
      dhcp4-overrides:
        use-domains: false
      # Wi-Fi priorities: 100-950 in steps of 50 (higher = preferred).
      # Netplan ignores these comments; a separate service will apply them
      # to wpa_supplicant when Wi-Fi priority support is installed.
      access-points:
EOF

    # Add all configured Wi-Fi networks. Priority is project metadata in a
    # YAML comment, not a native Netplan access-point setting.
    for SSID in "${!WIFI_CONFIG[@]}"; do

        printf '        %s: # rpi-wpa-priority: %s\n' \
            "$(yaml_quote "$SSID")" \
            "${WIFI_PRIORITY[$SSID]}"

        printf '          auth:\n'
        printf '            key-management: psk\n'

        printf '            password: %s\n' \
            "$(yaml_quote "${WIFI_CONFIG[$SSID]}")"

    done

} > "$FILE_NETPLAN"

# Ensure ownership and permissions remain restrictive.
chown root:root "$FILE_NETPLAN"
chmod 600 "$FILE_NETPLAN"

# Remove Wi-Fi passwords from shell variables after generating the file.
# Keep WIFI_PRIORITY for the final summary table.
unset SSID_PASS SSID_PASS_RETYPE
unset WIFI_CONFIG
unset SSID_PRIORITY PRIORITY_USED EXISTING_PRIORITY


# ============================================================================
# Validate Netplan configuration
# ============================================================================

# Validate configuration without applying it.
netplan generate


# ============================================================================
# Display generated Netplan configuration status
# ============================================================================

echo
echo "Netplan configuration generated successfully:"
echo "  $FILE_NETPLAN"
echo
echo "NOTE:"
echo "The Netplan file contains Wi-Fi credentials and is not displayed."
echo


# ============================================================================
# Apply Netplan configuration
# ============================================================================

echo "WARNING:"
echo "Applying the Netplan configuration may interrupt the current network"
echo "connection, including an active SSH session."
echo
echo "The configuration has already been validated using:"
echo "  netplan generate"
echo

read -r -p "Apply the new Netplan configuration now? [y/N]: " APPLY_NETPLAN

case "$APPLY_NETPLAN" in
    [Yy]|[Yy][Ee][Ss])

        echo
        echo "Applying Netplan configuration..."

        netplan apply

        echo
        echo "Netplan configuration applied successfully."

        ;;

    *)

        echo
        echo "Netplan configuration was not applied."
        echo "The new configuration will be used after reboot or after running:"
        echo "  netplan apply"

        ;;

esac


# ============================================================================
# Display current WLAN status
# ============================================================================

# Display the current Wi-Fi connection state if wpa_cli is available.
# wpa_cli status does not display the configured Wi-Fi passphrase.
if command -v wpa_cli >/dev/null 2>&1; then

    echo
    echo "=== Current $WLAN_NAME status ==="

    if ! wpa_cli -i "$WLAN_NAME" status; then
        echo "Unable to read the current $WLAN_NAME connection status."
    fi

else

    echo
    echo "The 'wpa_cli' command is not available."
    echo "Current WPA connection details cannot be displayed."

fi


# ============================================================================
# Summary
# ============================================================================

# Report whether the generated Netplan configuration was applied now.
case "$APPLY_NETPLAN" in
    [Yy]|[Yy][Ee][Ss]) NETPLAN_STATUS="applied" ;;
    *)                 NETPLAN_STATUS="generated (not applied)" ;;
esac

echo
echo "Network configuration completed successfully."
echo
printf '%-30s | %s\n' "Parameter" "Value"
printf '%-30s-+-%s\n' "------------------------------" "---------------------------------------------"
printf '%-30s | %s\n' "LAN interface" "$ETH_NAME"
printf '%-30s | %s\n' "LAN MAC address" "$ETH0_MAC"
printf '%-30s | %s\n' "LAN IPv4 address" "$HOST_IP/24 (static)"
printf '%-30s | %s\n' "WAN interface" "$WLAN_NAME"
printf '%-30s | %s\n' "WAN MAC address" "$WLAN0_MAC"
printf '%-30s | %s\n' "WAN IPv4 address" "DHCP"
printf '%-30s | %s\n' "Internal DNS search domain" "$DOMAIN_SEARCH"
printf '%-30s | %s\n' "LAN DNS server" "$HOST_IP via $ETH_NAME"
printf '%-30s | %s\n' "WAN DNS servers" "obtained from DHCP via $WLAN_NAME"
printf '%-30s | %s\n' "Netplan configuration" "$NETPLAN_STATUS"
printf '%-30s | %s\n' "Netplan file" "$FILE_NETPLAN"
printf '%-30s | %s\n' "LAN link file" "$FILE_NET_LAN"
printf '%-30s | %s\n' "WLAN link file" "$FILE_NET_WLAN"
printf '%-30s | %s\n' "Wi-Fi priorities" "stored as Netplan comments"

echo
echo "Configured Wi-Fi networks (sorted by SSID):"
printf '%-32s | %8s\n' "SSID" "Priority"
printf '%-32s-+-%8s\n' "--------------------------------" "--------"

# Display SSIDs in alphabetical order without printing Wi-Fi passwords.
while IFS= read -r SSID; do
    printf '%-32s | %8s\n' "$SSID" "${WIFI_PRIORITY[$SSID]}"
done < <(printf '%s\n' "${!WIFI_PRIORITY[@]}" | LC_ALL=C sort)

unset WIFI_PRIORITY

echo
echo "Wi-Fi priorities are applied separately by configure-wifi-priority.sh."
echo "Reboot the system to apply persistent interface names and ensure the"
echo "generated network configuration is active."
