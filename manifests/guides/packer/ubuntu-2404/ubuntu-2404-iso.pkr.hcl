packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

variable "ubuntu_iso_url" {
  type    = string
  default = "https://releases.ubuntu.com/24.04/ubuntu-24.04-live-server-amd64.iso"
}

variable "ubuntu_iso_checksum" {
  type    = string
  default = "file:https://releases.ubuntu.com/24.04/SHA256SUMS"
}

source "qemu" "ubuntu-2404-iso" {
  iso_url           = var.ubuntu_iso_url
  iso_checksum      = var.ubuntu_iso_checksum
  disk_size         = "30G"
  format            = "qcow2"
  accelerator       = "kvm"
  vm_name           = "ubuntu-2404-golden.qcow2"
  net_device        = "virtio-net"
  disk_interface    = "virtio"
  headless          = true
  ssh_username      = "admin"
  ssh_password      = "packer"
  ssh_timeout       = "30m"
  # Delete the build user's passwordless sudo file, then power off
  shutdown_command   = "sudo sh -c 'rm -f /etc/sudoers.d/90-packer-build; shutdown -h now'"
  boot_wait         = "5s"
  boot_command = [
    "c<wait>",
    "linux /casper/vmlinuz --- autoinstall ds='nocloud-net;s=http://{{ .HTTPIP }}:{{ .HTTPPort }}/'<enter><wait>",
    "initrd /casper/initrd<enter><wait>",
    "boot<enter>"
  ]
  http_directory    = "http"
  memory            = 4096
  cpus              = 2
}

build {
  sources = ["source.qemu.ubuntu-2404-iso"]

  provisioner "shell" {
    scripts = [
      "scripts/base.sh",
      "scripts/qemu-guest-agent.sh",
      "scripts/hardening.sh",
      "scripts/seal.sh"
    ]
    environment_vars = ["BUILD_USER=admin"]
    execute_command  = "{{ .Vars }} sudo -E bash '{{ .Path }}'"
  }
}
