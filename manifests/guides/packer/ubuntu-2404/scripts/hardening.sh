#!/bin/bash
set -euo pipefail

# The user Packer logs in as during the build. Set by the template.
BUILD_USER="${BUILD_USER:?BUILD_USER must name the Packer build user}"

# Disable root login
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config

# Disable password auth (keys only). Drop-in files are read before
# sshd_config and the first value wins, so delete the file that cloud-init
# wrote for the build and add one that turns passwords off.
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
rm -f /etc/ssh/sshd_config.d/50-cloud-init.conf
echo 'PasswordAuthentication no' > /etc/ssh/sshd_config.d/00-no-password.conf

# Cloned VMs must not turn password login back on at first boot
echo 'ssh_pwauth: false' > /etc/cloud/cloud.cfg.d/99-no-password.cfg

# Make sure cloud-init runs in every cloned VM, so SSH keys arrive per VM.
# The ISO installer disables it.
rm -f /etc/cloud/cloud-init.disabled /etc/cloud/cloud.cfg.d/99-installer.cfg

# Remove the build-time password and lock the account. The Packer session
# that is already open keeps working; no new password login is possible.
passwd -d "$BUILD_USER"
passwd -l "$BUILD_USER"

# Add your organisation's hardening steps here
