#!/bin/bash

set -e

if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi


# ============================================================================
# Configuration
# ============================================================================

ADMIN_USER="administrator"

# Preserve the system timezone unless manual clock setting is requested.
TIMEZONE=$(timedatectl show --property=Timezone --value)
TIMEZONE_STATUS="unchanged"

if [ -z "$TIMEZONE" ]; then
    echo "ERROR: Unable to determine the current system timezone." >&2
    exit 1
fi

DIR_ADMIN_HOME="/home/$ADMIN_USER"
DIR_ADMIN_SSH="$DIR_ADMIN_HOME/.ssh"

FILE_AUTHORIZED_KEYS="$DIR_ADMIN_SSH/authorized_keys"

# SSH server project configuration (installed only when GitHub keys succeed).
DIR_SSHD_CONFIG="/etc/ssh/sshd_config.d"
FILE_SSHD_CONFIG="$DIR_SSHD_CONFIG/60-rpi-gateway.conf"

# APT configuration used when automatic updates are disabled.
DIR_APT_CONFIG="/etc/apt/apt.conf.d"
FILE_APT_AUTO_UPDATES="$DIR_APT_CONFIG/99-rpi-disable-auto-updates"


# ============================================================================
# GitHub account
# ============================================================================

# Ask for the GitHub account containing the public SSH keys that should be
# installed for the administrator account.
while true; do

    IFS= read -r -p "GitHub username: " GITHUB_USER

    if [ -z "$GITHUB_USER" ]; then
        echo "ERROR: GitHub username cannot be empty."
        continue
    fi

    # GitHub usernames may contain letters, numbers and hyphens.
    # A username cannot start or end with a hyphen.
    if [[ ! "$GITHUB_USER" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]]; then
        echo "ERROR: Invalid GitHub username."
        continue
    fi

    break

done

GITHUB_KEYS_URL="https://github.com/${GITHUB_USER}.keys"


# ============================================================================
# Optional manual system time and timezone
# ============================================================================

MANUAL_TIME_STATUS="not changed"

# The system timezone is preserved unless the administrator chooses to set
# the clock manually. The timezone affects how the entered local time is
# interpreted; synchronization and network protocols rely on absolute time.
# Raspberry Pi without an RTC may boot with an incorrect clock, so an
# approximate manual time can help with HTTPS before NTP is available.
echo
read -r -p "Set system date and time manually? [y/N]: " SET_MANUAL_TIME

case "$SET_MANUAL_TIME" in
    [Yy]|[Yy][Ee][Ss])

        echo
        echo "Current system timezone: $TIMEZONE"
        echo "Enter a timezone for interpreting the manual local time,"
        echo "or press Enter to keep the current system timezone."

        while true; do
            IFS= read -r -p "Timezone [$TIMEZONE]: " INPUT_TIMEZONE
            INPUT_TIMEZONE="${INPUT_TIMEZONE:-$TIMEZONE}"

            if timedatectl list-timezones | grep -Fxq "$INPUT_TIMEZONE"; then
                break
            fi

            echo "ERROR: Unknown timezone: $INPUT_TIMEZONE"
            echo "Use an IANA timezone such as Europe/Prague or Etc/UTC."
        done

        while true; do

            echo
            echo "Enter local time in timezone $INPUT_TIMEZONE."
            IFS= read -r -p \
                "Date and time (YYYY-MM-DD HH:MM:SS): " \
                MANUAL_DATETIME

            # Verify the format and calendar date in the selected timezone.
            if [[ "$MANUAL_DATETIME" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] &&
               [ "$(TZ="$INPUT_TIMEZONE" date -d "$MANUAL_DATETIME" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" = "$MANUAL_DATETIME" ]; then
                break
            fi

            echo "ERROR: Invalid date or time. Example: 2026-11-22 13:00:00"

        done

        # Apply a timezone change only when explicitly requested.
        if [ "$INPUT_TIMEZONE" != "$TIMEZONE" ]; then
            timedatectl set-timezone "$INPUT_TIMEZONE"
            TIMEZONE="$INPUT_TIMEZONE"
            TIMEZONE_STATUS="changed for manual time setting"
        fi

        # timedatectl cannot set the clock while network time is enabled.
        # Network synchronization is enabled again in the next section.
        timedatectl set-ntp false

        if ! timedatectl set-time "$MANUAL_DATETIME"; then
            echo "ERROR: Unable to set system time." >&2
            timedatectl set-ntp true || true
            exit 1
        fi

        echo
        echo "System time set manually:"
        timedatectl status
        MANUAL_TIME_STATUS="set to $MANUAL_DATETIME"

        ;;

    [Nn]|[Nn][Oo]|'')
        echo "Manual time setting skipped. System timezone preserved: $TIMEZONE"
        ;;

    *)
        echo "ERROR: Please answer yes or no." >&2
        exit 1
        ;;
esac


# ============================================================================
# Enable network time synchronization
# ============================================================================

# Let timedatectl manage network time synchronization. The system may use
# Chrony instead of systemd-timesyncd; do not restart either service here.
timedatectl set-ntp true

echo
echo "System time status:"
timedatectl status


# ============================================================================
# Optional disabling of automatic APT updates
# ============================================================================

# Manual apt update / apt upgrade remain available. Disabling automatic
# security updates means the administrator must apply them regularly.
APT_UPDATES_STATUS="unchanged"
echo
read -r -p \
    "Disable automatic APT updates (recommended during initial setup)? [Y/n]: " \
    DISABLE_AUTO_APT

case "$DISABLE_AUTO_APT" in
    [Yy]|[Yy][Ee][Ss]|'')

        # Later-numbered apt.conf.d file overrides Ubuntu's 20auto-upgrades.
        install -d -m 0755 "$DIR_APT_CONFIG"
        cat > "$FILE_APT_AUTO_UPDATES" <<'EOF'
// Raspberry Pi gateway: automatic APT updates are disabled.
// Apply security updates manually while this setting is active.
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Unattended-Upgrade "0";
EOF
        chown root:root "$FILE_APT_AUTO_UPDATES"
        chmod 0644 "$FILE_APT_AUTO_UPDATES"

        # Stop scheduled APT jobs without interrupting a running apt process.
        systemctl disable --now apt-daily.timer apt-daily-upgrade.timer

        echo
        echo "Automatic APT updates disabled."
        echo "Configuration: $FILE_APT_AUTO_UPDATES"
        echo "Remember to install security updates manually."
        APT_UPDATES_STATUS="disabled (project override and systemd timers)"

        ;;

    [Nn]|[Nn][Oo])
        echo "Automatic APT update settings left unchanged."
        ;;

    *)
        echo "ERROR: Please answer yes or no." >&2
        exit 1
        ;;
esac


# ============================================================================
# Create administrator account
# ============================================================================

# Create the administrator account if it does not already exist.
if id "$ADMIN_USER" >/dev/null 2>&1; then

    echo
    echo "User already exists:"
    echo "  $ADMIN_USER"
    ADMIN_ACCOUNT_STATUS="already existed"

else

    adduser "$ADMIN_USER"
    ADMIN_ACCOUNT_STATUS="created"

fi

# Add the administrator account to the sudo group.
usermod -aG sudo "$ADMIN_USER"


# ============================================================================
# Create SSH directory
# ============================================================================

install \
    -d \
    -m 700 \
    -o "$ADMIN_USER" \
    -g "$ADMIN_USER" \
    "$DIR_ADMIN_SSH"


# ============================================================================
# Download and install administrator SSH public keys (optional if unavailable)
# ============================================================================

# The administrator account must exist even if GitHub is unavailable.
# Never replace an existing authorized_keys file with an empty or invalid
# download. A failed download is reported in the final summary.
SSH_TRANSFER_STATUS="not transferred"
SSH_KEY_COUNT=0

FILE_AUTHORIZED_KEYS_TMP=$(mktemp)
trap 'rm -f "$FILE_AUTHORIZED_KEYS_TMP"' EXIT

echo
echo "Downloading SSH public keys from:"
echo "  $GITHUB_KEYS_URL"

if ! curl -fsSL --connect-timeout 10 --max-time 30 \
    "$GITHUB_KEYS_URL" \
    -o "$FILE_AUTHORIZED_KEYS_TMP"; then

    SSH_TRANSFER_STATUS="not transferred (GitHub download failed)"
    echo "WARNING: Unable to download SSH public keys from GitHub."

elif [ ! -s "$FILE_AUTHORIZED_KEYS_TMP" ]; then

    SSH_TRANSFER_STATUS="not transferred (no GitHub SSH keys found)"
    echo "WARNING: No public SSH keys found for GitHub user $GITHUB_USER."

elif ! awk '
    NF == 0 {
        next
    }

    $1 ~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)$/ {
        next
    }

    {
        exit 1
    }
' "$FILE_AUTHORIZED_KEYS_TMP"; then

    SSH_TRANSFER_STATUS="not transferred (invalid downloaded SSH keys)"
    echo "WARNING: Downloaded data does not contain valid SSH public keys."

else

    install \
        -o "$ADMIN_USER" \
        -g "$ADMIN_USER" \
        -m 600 \
        "$FILE_AUTHORIZED_KEYS_TMP" \
        "$FILE_AUTHORIZED_KEYS"

    SSH_KEY_COUNT=$(awk 'NF { count++ } END { print count+0 }' "$FILE_AUTHORIZED_KEYS")
    SSH_TRANSFER_STATUS="installed from GitHub"

    echo
    echo "Installed SSH public keys:"
    cat "$FILE_AUTHORIZED_KEYS"

fi

# Keep existing keys intact if GitHub could not provide valid keys.
if [ "$SSH_TRANSFER_STATUS" != "installed from GitHub" ]; then
    if [ -f "$FILE_AUTHORIZED_KEYS" ]; then
        SSH_FILE_STATUS="existing file preserved"
        echo "Existing SSH authorized_keys was not modified."
    else
        SSH_FILE_STATUS="not created"
        echo "No SSH authorized_keys file was created."
    fi
    echo "WARNING: SSH public-key access for $ADMIN_USER may not be available."
else
    SSH_FILE_STATUS="installed"
fi


# ============================================================================
# Configure SSH public-key authentication (only after GitHub key installation)
# ============================================================================

SSH_CONFIG_STATUS="unchanged (GitHub keys not installed)"

if [ "$SSH_TRANSFER_STATUS" = "installed from GitHub" ]; then

    install -d -m 0755 "$DIR_SSHD_CONFIG"

    # Preserve the previous project drop-in if sshd rejects the new config.
    FILE_SSHD_BACKUP=$(mktemp)
    SSH_CONFIG_EXISTED=false
    if [ -f "$FILE_SSHD_CONFIG" ]; then
        cp -p "$FILE_SSHD_CONFIG" "$FILE_SSHD_BACKUP"
        SSH_CONFIG_EXISTED=true
    fi

    cat > "$FILE_SSHD_CONFIG" <<'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
AuthenticationMethods publickey
EOF

    chown root:root "$FILE_SSHD_CONFIG"
    chmod 0644 "$FILE_SSHD_CONFIG"

    if sshd -t; then
        SSH_CONFIG_STATUS="installed and validated"

        # Apply to an active SSH server without restarting existing sessions.
        if systemctl is-active --quiet ssh.service; then
            if systemctl reload ssh.service; then
                SSH_CONFIG_STATUS="installed, validated and reloaded"
            else
                SSH_CONFIG_STATUS="installed and validated (reload failed)"
                echo "WARNING: SSH service reload failed; check ssh.service." >&2
            fi
        fi

    else
        # Do not leave an invalid project configuration on disk.
        if [ "$SSH_CONFIG_EXISTED" = true ]; then
            cp -p "$FILE_SSHD_BACKUP" "$FILE_SSHD_CONFIG"
        else
            rm -f "$FILE_SSHD_CONFIG"
        fi
        SSH_CONFIG_STATUS="unchanged (sshd validation failed)"
        echo "WARNING: SSH configuration failed validation; previous state restored." >&2
    fi

    rm -f "$FILE_SSHD_BACKUP"

else
    echo "SSH server configuration left unchanged (GitHub keys not installed)."
fi


# ============================================================================
# Verification
# ============================================================================

echo
echo "Administrator account:"
id "$ADMIN_USER"


# ============================================================================
# Summary
# ============================================================================

echo
echo "Administrator configuration completed."
echo
echo "Parameter                      | Value"
echo "------------------------------ | -----------------------------------------"
printf '%-30s | %s\n' "Administrator user" "$ADMIN_USER"
printf '%-30s | %s\n' "Account" "$ADMIN_ACCOUNT_STATUS"
printf '%-30s | %s\n' "sudo group" "membership ensured"
printf '%-30s | %s\n' "Timezone" "$TIMEZONE"
printf '%-30s | %s\n' "Timezone configuration" "$TIMEZONE_STATUS"
printf '%-30s | %s\n' "Manual system time" "$MANUAL_TIME_STATUS"
printf '%-30s | %s\n' "Network time sync" "enabled (synchronization not guaranteed)"
printf '%-30s | %s\n' "Automatic APT updates" "$APT_UPDATES_STATUS"
printf '%-30s | %s\n' "GitHub account" "$GITHUB_USER"
printf '%-30s | %s\n' "GitHub SSH key transfer" "$SSH_TRANSFER_STATUS"
printf '%-30s | %s\n' "Transferred SSH public keys" "$SSH_KEY_COUNT"
printf '%-30s | %s\n' "SSH authorized_keys" "$FILE_AUTHORIZED_KEYS ($SSH_FILE_STATUS)"
printf '%-30s | %s\n' "SSH server configuration" "$SSH_CONFIG_STATUS"
printf '%-30s | %s\n' "SSH project drop-in" "$FILE_SSHD_CONFIG"
