#!/bin/bash
set -euo pipefail

# Clean cloud-init state
cloud-init clean --logs

# Clear machine identity
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id

# Clear apt cache
apt-get clean
rm -rf /var/lib/apt/lists/*

# Clear shell history
unset HISTFILE
rm -f /root/.bash_history /home/*/.bash_history

# Zero free space for better compression
dd if=/dev/zero of=/EMPTY bs=1M 2>/dev/null || true
rm -f /EMPTY
sync
