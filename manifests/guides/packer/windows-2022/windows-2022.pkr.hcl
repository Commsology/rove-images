packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

variable "windows_iso_path" {
  type    = string
  default = "./isos/windows-server-2022.iso"
}

variable "virtio_iso_path" {
  type    = string
  default = "./drivers/virtio-win.iso"
}

source "qemu" "windows-2022" {
  iso_url          = var.windows_iso_path
  iso_checksum     = "none"
  disk_size        = "60G"
  format           = "qcow2"
  accelerator      = "kvm"
  vm_name          = "win2022-golden.qcow2"
  net_device       = "virtio-net"
  disk_interface   = "virtio"
  headless         = true
  memory           = 8192
  cpus             = 4

  # Communicate via WinRM, not SSH
  communicator     = "winrm"
  winrm_username   = "Administrator"
  winrm_password   = "REPLACE-WITH-A-STRONG-PASSWORD"
  winrm_timeout    = "60m"
  winrm_use_ssl    = false

  # Mount the VirtIO driver ISO as a second CD-ROM
  cd_files = []
  qemuargs = [
    ["-drive", "file=${var.virtio_iso_path},media=cdrom,index=1"],
    ["-drive", "file=answer_files/autounattend.xml,format=raw,media=cdrom,index=2"],
  ]

  # Use a floppy for the answer file (more reliable for Windows)
  floppy_files = [
    "answer_files/autounattend.xml",
    "scripts/enable-winrm.ps1"
  ]

  shutdown_command  = "shutdown /s /t 10 /f /d p:4:1 /c \"Packer build complete\""
  shutdown_timeout  = "30m"
}

build {
  sources = ["source.qemu.windows-2022"]

  provisioner "powershell" {
    script = "scripts/install-virtio-ga.ps1"
  }

  provisioner "powershell" {
    script = "scripts/configure-base.ps1"
  }

  provisioner "powershell" {
    script = "scripts/install-updates.ps1"
  }

  provisioner "powershell" {
    script = "scripts/seal.ps1"
  }
}
