packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

variable "ubuntu_image_url" {
  type    = string
  default = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
}

variable "ubuntu_image_checksum" {
  type    = string
  default = "file:https://cloud-images.ubuntu.com/noble/current/SHA256SUMS"
}

source "qemu" "ubuntu-2404" {
  iso_url          = var.ubuntu_image_url
  iso_checksum     = var.ubuntu_image_checksum
  disk_image       = true
  disk_size        = "30G"
  format           = "qcow2"
  accelerator      = "kvm"
  vm_name          = "ubuntu-2404-golden.qcow2"
  net_device       = "virtio-net"
  disk_interface   = "virtio"
  headless         = true
  ssh_username     = "ubuntu"
  ssh_password     = "ubuntu"
  ssh_timeout      = "10m"
  shutdown_command  = "sudo shutdown -h now"

  # cloud-init datasource to set the password and enable SSH
  cd_content = {
    "meta-data" = ""
    "user-data" = <<-EOF
      #cloud-config
      password: ubuntu
      chpasswd:
        expire: false
      ssh_pwauth: true
    EOF
  }
  cd_label = "cidata"
}

build {
  sources = ["source.qemu.ubuntu-2404"]

  provisioner "shell" {
    scripts = [
      "scripts/base.sh",
      "scripts/qemu-guest-agent.sh",
      "scripts/hardening.sh",
      "scripts/seal.sh"
    ]
    environment_vars = ["BUILD_USER=ubuntu"]
    execute_command  = "{{ .Vars }} sudo -E bash '{{ .Path }}'"
  }

  provisioner "file" {
    source      = "files/99-custom-motd"
    destination = "/tmp/99-custom-motd"
  }

  provisioner "shell" {
    inline = ["sudo mv /tmp/99-custom-motd /etc/update-motd.d/99-custom-motd && sudo chmod 755 /etc/update-motd.d/99-custom-motd"]
  }

  post-processor "checksum" {
    checksum_types = ["sha256"]
    output         = "output-ubuntu-2404/ubuntu-2404-golden.sha256"
  }
}
