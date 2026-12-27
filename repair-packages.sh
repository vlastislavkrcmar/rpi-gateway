#!/bin/bash

# Stop the script immediately if any command fails.
set -e

# Require root privileges.
if [ "$EUID" -ne 0 ]; then
    echo "Please run this script using sudo."
    exit 1
fi

# Remove all downloaded .deb packages from the local APT cache.
# Required packages will be downloaded again when needed.
apt clean

# Remove locally cached repository package lists.
# The next "apt update" will download fresh copies.
rm -rf /var/lib/apt/lists/*

# Download fresh package lists from configured repositories.
apt update

# Repair broken or incomplete package dependencies first.
apt --fix-broken install

# Complete configuration of any unpacked or partially configured packages.
dpkg --configure -a

# Upgrade all installed packages to their latest available versions.
apt upgrade


# ============================================================================
# Summary
# ============================================================================

echo
echo "Package repair completed successfully."
echo
printf '%-32s | %s\n' 'Parameter' 'Value'
printf '%-32s-+-%s\n' '--------------------------------' '----------------------------------------------'
printf '%-32s | %s\n' 'APT package cache' 'cleaned'
printf '%-32s | %s\n' 'APT repository lists' 'refreshed'
printf '%-32s | %s\n' 'Broken dependencies' 'apt --fix-broken install completed'
printf '%-32s | %s\n' 'Pending package configuration' 'dpkg --configure -a completed'
printf '%-32s | %s\n' 'Package upgrades' 'apt upgrade completed'
printf '%-32s | %s\n' 'Automatic APT update settings' 'unchanged'
