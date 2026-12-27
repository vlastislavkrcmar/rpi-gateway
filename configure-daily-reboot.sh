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

DIR_SYSTEMD="/etc/systemd/system"

FILE_REBOOT_SERVICE="$DIR_SYSTEMD/daily-reboot.service"
FILE_REBOOT_TIMER="$DIR_SYSTEMD/daily-reboot.timer"


# ============================================================================
# Create reboot service
# ============================================================================

cat > "$FILE_REBOOT_SERVICE" <<EOF
[Unit]
Description=Daily system reboot

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl reboot
EOF


# ============================================================================
# Create reboot timer
# ============================================================================

cat > "$FILE_REBOOT_TIMER" <<EOF
[Unit]
Description=Daily reboot at midnight

[Timer]
OnCalendar=*-*-* 00:00:00
AccuracySec=1s
Persistent=false
Unit=daily-reboot.service

[Install]
WantedBy=timers.target
EOF


# ============================================================================
# Set ownership and permissions
# ============================================================================

chown root:root \
    "$FILE_REBOOT_SERVICE" \
    "$FILE_REBOOT_TIMER"

chmod 644 \
    "$FILE_REBOOT_SERVICE" \
    "$FILE_REBOOT_TIMER"


# ============================================================================
# Validate systemd unit files
# ============================================================================

systemd-analyze verify \
    "$FILE_REBOOT_SERVICE" \
    "$FILE_REBOOT_TIMER"


# ============================================================================
# Reload systemd configuration
# ============================================================================

systemctl daemon-reload


# ============================================================================
# Enable and start timer
# ============================================================================

systemctl enable --now daily-reboot.timer


# ============================================================================
# Verification
# ============================================================================

echo
echo "=== $FILE_REBOOT_SERVICE ==="
cat "$FILE_REBOOT_SERVICE"

echo
echo "=== $FILE_REBOOT_TIMER ==="
cat "$FILE_REBOOT_TIMER"

echo
echo "Timer status:"
systemctl status daily-reboot.timer --no-pager

echo
echo "Next scheduled reboot:"
systemctl list-timers daily-reboot.timer --no-pager

echo
# ============================================================================
# Summary
# ============================================================================

TIMER_ENABLED=$(systemctl is-enabled daily-reboot.timer)
TIMER_ACTIVE=$(systemctl is-active daily-reboot.timer)
NEXT_REBOOT=$(systemctl show daily-reboot.timer --property=NextElapseUSecRealtime --value)
NEXT_REBOOT="${NEXT_REBOOT:-not available}"

echo "Daily reboot configuration completed successfully."
echo
printf '%-32s | %s\n' 'Parameter' 'Value'
printf '%-32s-+-%s\n' '--------------------------------' '----------------------------------------------'
printf '%-32s | %s\n' 'Reboot schedule' 'daily at 00:00:00 (local time)'
printf '%-32s | %s\n' 'Timer accuracy' '1 second'
printf '%-32s | %s\n' 'Missed reboots' 'not executed after downtime (Persistent=false)'
printf '%-32s | %s\n' 'Reboot service' "$FILE_REBOOT_SERVICE"
printf '%-32s | %s\n' 'Reboot timer' "$FILE_REBOOT_TIMER"
printf '%-32s | %s\n' 'Unit validation' 'passed (systemd-analyze verify)'
printf '%-32s | %s\n' 'Timer enabled' "$TIMER_ENABLED"
printf '%-32s | %s\n' 'Timer state' "$TIMER_ACTIVE"
printf '%-32s | %s\n' 'Next scheduled reboot' "$NEXT_REBOOT"