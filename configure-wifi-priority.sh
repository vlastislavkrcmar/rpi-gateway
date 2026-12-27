#!/bin/bash

# Install the Raspberry Pi Wi-Fi priority script and its systemd integration.
# Re-running this installer replaces all three project files.
set -e

if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi


# ============================================================================
# Configuration
# ============================================================================

# Network and source configuration.
WLAN_NAME='wlan0'
FILE_NETPLAN='/etc/netplan/60-rpi-gateway.yaml'
FILE_WPA="/run/netplan/wpa-${WLAN_NAME}.conf"

# Installed runtime script.
DIR_SBIN='/usr/local/sbin'
FILE_SCRIPT="$DIR_SBIN/rpi-wifi-priority.sh"

# systemd units and drop-in.
DIR_SYSTEMD='/etc/systemd/system'
PRIORITY_SERVICE='rpi-wifi-priority.service'
NETPLAN_WPA_SERVICE="netplan-wpa-${WLAN_NAME}.service"
FILE_SERVICE="$DIR_SYSTEMD/$PRIORITY_SERVICE"
DIR_DROPIN="$DIR_SYSTEMD/$NETPLAN_WPA_SERVICE.d"
FILE_DROPIN="$DIR_DROPIN/10-rpi-wifi-priority.conf"


# ============================================================================
# Check network configuration
# ============================================================================

# This installer is intended to run after Netplan has configured Wi-Fi.
if [ ! -f "$FILE_NETPLAN" ] || [ ! -f "$FILE_WPA" ]; then
    echo "ERROR: Netplan or generated WPA configuration is missing." >&2
    echo "  $FILE_NETPLAN" >&2
    echo "  $FILE_WPA" >&2
    exit 1
fi


# ============================================================================
# Install runtime script
# ============================================================================

install -d -m 0755 "$DIR_SBIN" "$DIR_DROPIN"

# The source below is the tested rpi-wifi-priority-fixed.sh logic.
# Write the paths from the configuration section into its header, then copy
# the rest verbatim. The quoted heredocs prevent premature shell expansion.
{
    cat <<'RPI_RUNTIME_HEADER'
#!/bin/bash

# Apply project Wi-Fi priorities from Netplan comments to wpa_supplicant.
# Run after Netplan has generated its WPA configuration.
set -e

if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi

# ============================================================================
# Configuration
# ============================================================================

RPI_RUNTIME_HEADER

    printf 'WLAN_NAME=%q\nFILE_NETPLAN=%q\nFILE_WPA=%q\n' \
        "$WLAN_NAME" "$FILE_NETPLAN" "$FILE_WPA"

    cat <<'RPI_RUNTIME_BODY'

# Priority annotations are generated as:
#   "MyWiFi": # rpi-wpa-priority: 150
# SSID is kept in its quoted form to match Netplan's WPA configuration.
PRIORITY_PATTERN='^[[:space:]]*(".*"):[[:space:]]*#[[:space:]]*rpi-wpa-priority:[[:space:]]*([0-9]+)[[:space:]]*$'
SSID_PATTERN='^[[:space:]]*ssid=P?(".*")[[:space:]]*$'

declare -A WIFI_PRIORITY

declare -A USED_PRIORITY

# Escape an SSID exactly as configure-network-priority.sh does in YAML.
yaml_quote() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '"%s"' "$value"
}

# ============================================================================
# Read priorities from Netplan (without reading or printing passwords)
# ============================================================================

if [ ! -f "$FILE_NETPLAN" ] || [ ! -f "$FILE_WPA" ]; then
    echo "ERROR: Netplan or generated WPA configuration is missing." >&2
    echo "  $FILE_NETPLAN" >&2
    echo "  $FILE_WPA" >&2
    exit 1
fi

while IFS= read -r LINE || [ -n "$LINE" ]; do

    # Only parse our project's priority annotations.
    if [[ "$LINE" != *rpi-wpa-priority:* ]]; then
        continue
    fi

    # Capture groups must come from a successful, non-negated regex match.
    if [[ "$LINE" =~ $PRIORITY_PATTERN ]]; then
        SSID_KEY="${BASH_REMATCH[1]}"
        PRIORITY="${BASH_REMATCH[2]}"
    else
        echo "ERROR: Invalid rpi-wpa-priority annotation in Netplan." >&2
        exit 1
    fi

    if ! (( 10#$PRIORITY >= 100 && 10#$PRIORITY <= 950 && 10#$PRIORITY % 50 == 0 )); then
        echo "ERROR: Invalid priority $PRIORITY for $SSID_KEY (100-950, step 50)." >&2
        exit 1
    fi

    if [[ -n "${WIFI_PRIORITY[$SSID_KEY]+present}" || -n "${USED_PRIORITY[$PRIORITY]+present}" ]]; then
        echo "ERROR: Duplicate SSID or priority in Netplan: $SSID_KEY / $PRIORITY" >&2
        exit 1
    fi

    WIFI_PRIORITY["$SSID_KEY"]="$PRIORITY"
    USED_PRIORITY["$PRIORITY"]=1

done < "$FILE_NETPLAN"

if [ "${#WIFI_PRIORITY[@]}" -eq 0 ]; then
    echo "ERROR: No Wi-Fi priority annotations found in $FILE_NETPLAN." >&2
    exit 1
fi

# ============================================================================
# Update the generated WPA configuration before wpa_supplicant starts
# ============================================================================

# /run/netplan is generated anew by Netplan; do not edit the YAML itself.
# The temporary file contains Wi-Fi credentials, so keep mode 0600.
FILE_TMP=$(mktemp "${FILE_WPA}.XXXXXX")
trap 'rm -f "$FILE_TMP"' EXIT
chmod 600 "$FILE_TMP"

declare -A FOUND_SSID

IN_NETWORK=false
SSID_KEY=''
NETWORK_COUNT=0

while IFS= read -r LINE || [ -n "$LINE" ]; do

    if [[ "$LINE" =~ ^[[:space:]]*network=\{[[:space:]]*$ ]]; then
        IN_NETWORK=true
        SSID_KEY=''
        printf '%s\n' "$LINE" >> "$FILE_TMP"

    elif [ "$IN_NETWORK" = true ] && [[ "$LINE" =~ $SSID_PATTERN ]]; then
        SSID_KEY="${BASH_REMATCH[1]}"
        printf '%s\n' "$LINE" >> "$FILE_TMP"

    elif [ "$IN_NETWORK" = true ] && [[ "$LINE" =~ ^[[:space:]]*priority= ]]; then
        # Replace an existing priority instead of appending a duplicate.
        continue

    elif [ "$IN_NETWORK" = true ] && [[ "$LINE" =~ ^[[:space:]]*\}[[:space:]]*$ ]]; then
        if [[ -z "${WIFI_PRIORITY[$SSID_KEY]+present}" || -n "${FOUND_SSID[$SSID_KEY]+present}" ]]; then
            echo "ERROR: Missing or duplicate SSID in generated WPA configuration: $SSID_KEY" >&2
            exit 1
        fi

        printf '  priority=%s\n' "${WIFI_PRIORITY[$SSID_KEY]}" >> "$FILE_TMP"
        printf '%s\n' "$LINE" >> "$FILE_TMP"
        FOUND_SSID["$SSID_KEY"]=1
        NETWORK_COUNT=$((NETWORK_COUNT + 1))
        IN_NETWORK=false

    else
        printf '%s\n' "$LINE" >> "$FILE_TMP"
    fi

done < "$FILE_WPA"

if [ "$IN_NETWORK" = true ] || [ "$NETWORK_COUNT" -ne "${#WIFI_PRIORITY[@]}" ]; then
    echo "ERROR: Netplan priorities do not match the generated WPA networks." >&2
    echo "Apply the updated Netplan configuration before running this script." >&2
    exit 1
fi

# Rewrite only if something actually changed.
if ! cmp -s "$FILE_TMP" "$FILE_WPA"; then
    mv -f "$FILE_TMP" "$FILE_WPA"
    echo "Updated: $FILE_WPA"
else
    echo "WPA configuration is already up to date."
fi

# ============================================================================
# Update an already running wpa_supplicant (no connection restart)
# ============================================================================

if command -v wpa_cli >/dev/null 2>&1 &&
   [ "$(wpa_cli -i "$WLAN_NAME" ping 2>/dev/null)" = 'PONG' ]; then

    NETWORK_LIST=$(wpa_cli -i "$WLAN_NAME" list_networks)
    UPDATED=0

    # wpa_cli lists network IDs and SSIDs separated by tabs.
    while IFS=$'\t' read -r NETWORK_ID SSID _; do
        [[ "$NETWORK_ID" =~ ^[0-9]+$ ]] || continue

        SSID_KEY=$(yaml_quote "$SSID")
        if [[ -z "${WIFI_PRIORITY[$SSID_KEY]+present}" ]]; then
            continue
        fi

        RESPONSE=$(wpa_cli -i "$WLAN_NAME" set_network "$NETWORK_ID" priority "${WIFI_PRIORITY[$SSID_KEY]}")
        if [ "$RESPONSE" != 'OK' ]; then
            echo "ERROR: Cannot set priority for $SSID (network ID $NETWORK_ID): $RESPONSE" >&2
            exit 1
        fi

        echo "  $SSID -> ${WIFI_PRIORITY[$SSID_KEY]}"
        UPDATED=$((UPDATED + 1))
    done <<< "$NETWORK_LIST"

    if [ "$UPDATED" -ne "${#WIFI_PRIORITY[@]}" ]; then
        echo "ERROR: Not all configured SSIDs were found in the running wpa_supplicant." >&2
        echo "Apply Netplan first if SSIDs or passwords have changed." >&2
        exit 1
    fi

    echo "Wi-Fi priorities applied to the running wpa_supplicant."
    WPA_STATUS='running; priorities applied'
else
    echo "wpa_supplicant is not running on $WLAN_NAME; only the generated file was updated."
    WPA_STATUS='not running; file updated'
fi

# ============================================================================
# Runtime summary
# ============================================================================

echo
echo "Wi-Fi priority configuration completed successfully."
echo
printf '%-32s | %s\n' 'Parameter' 'Value'
printf '%-32s-+-%s\n' '--------------------------------' '----------------------------------------'
printf '%-32s | %s\n' 'Wi-Fi interface' "$WLAN_NAME"
printf '%-32s | %s\n' 'Netplan configuration' "$FILE_NETPLAN"
printf '%-32s | %s\n' 'Generated WPA configuration' "$FILE_WPA"
printf '%-32s | %s\n' 'wpa_supplicant' "$WPA_STATUS"
echo
echo 'Configured Wi-Fi networks (sorted by SSID):'
printf '%-32s | %8s\n' 'SSID' 'Priority'
printf '%-32s-+-%8s\n' '--------------------------------' '--------'
while IFS= read -r SSID_KEY; do
    # Strip surrounding Netplan quotes; never display Wi-Fi passwords.
    DISPLAY_SSID="${SSID_KEY:1:${#SSID_KEY}-2}"
    printf '%-32s | %8s\n' "$DISPLAY_SSID" "${WIFI_PRIORITY[$SSID_KEY]}"
done < <(printf '%s\n' "${!WIFI_PRIORITY[@]}" | LC_ALL=C sort)
RPI_RUNTIME_BODY
} > "$FILE_SCRIPT"

chown root:root "$FILE_SCRIPT"
chmod 0755 "$FILE_SCRIPT"

# bash -n does not check the contents of the heredocs above.
bash -n "$FILE_SCRIPT"


# ============================================================================
# Install systemd service
# ============================================================================

cat > "$FILE_SERVICE" <<EOF
[Unit]
Description=Apply Raspberry Pi Wi-Fi priorities
After=netplan-configure.service

[Service]
Type=oneshot
ExecStart=$FILE_SCRIPT
EOF

chown root:root "$FILE_SERVICE"
chmod 0644 "$FILE_SERVICE"


# ============================================================================
# Order Wi-Fi startup after priority configuration
# ============================================================================

# Keep Netplan's generated service unchanged. A persistent drop-in works
# with the newly generated unit on every boot.
# Wants= ensures a priority error does not block Wi-Fi startup.
cat > "$FILE_DROPIN" <<EOF
[Unit]
Wants=$PRIORITY_SERVICE
After=$PRIORITY_SERVICE
EOF

chown root:root "$FILE_DROPIN"
chmod 0644 "$FILE_DROPIN"


# ============================================================================
# Validate and start
# ============================================================================

systemd-analyze verify "$FILE_SERVICE"
systemctl daemon-reload

# This oneshot service can be started manually any time. No netplan apply,
# Wi-Fi restart or separate systemctl enable command is needed.
systemctl start "$PRIORITY_SERVICE"


# ============================================================================
# Installation summary
# ============================================================================

echo
echo 'Wi-Fi priority installation completed successfully.'
echo
printf '%-32s | %s\n' 'Parameter' 'Value'
printf '%-32s-+-%s\n' '--------------------------------' '----------------------------------------'
printf '%-32s | %s\n' 'Wi-Fi interface' "$WLAN_NAME"
printf '%-32s | %s\n' 'Netplan configuration' "$FILE_NETPLAN"
printf '%-32s | %s\n' 'Generated WPA configuration' "$FILE_WPA"
printf '%-32s | %s\n' 'Runtime script' "$FILE_SCRIPT"
printf '%-32s | %s\n' 'Priority service' "$FILE_SERVICE"
printf '%-32s | %s\n' 'Netplan WPA drop-in' "$FILE_DROPIN"
printf '%-32s | %s\n' 'Runtime script syntax' 'validated (bash -n)'
printf '%-32s | %s\n' 'systemd service' 'validated and started successfully'
printf '%-32s | %s\n' 'Boot order' "priorities before $NETPLAN_WPA_SERVICE"
echo
echo 'Apply priorities after manually editing Netplan comments:'
echo "  sudo systemctl start $PRIORITY_SERVICE"
echo
echo 'Inspect priority results:'
echo "  journalctl -u $PRIORITY_SERVICE -b --no-pager"
