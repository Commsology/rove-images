#!/bin/bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get upgrade -y
apt-get install -y \
  openssh-server \
  curl \
  vim \
  ca-certificates \
  gnupg \
  lsb-release

# Enable SSH
systemctl enable ssh
