#!/bin/bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

apt-get install -y qemu-guest-agent
systemctl enable qemu-guest-agent
