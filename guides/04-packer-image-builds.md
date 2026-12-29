# Build a Linux image with Packer for OpenShift Virtualization

Define an Ubuntu 24.04 golden image as code with Packer, build the qcow2 on a Linux machine and import it into OpenShift Virtualization as a boot source.

This is part 1 of 2. Part 1 builds a Linux image. [Part 2: Build Windows images with Packer on OpenShift Virtualization](04-packer-image-builds-2-windows.md) builds a Windows image. By the end of this tutorial you will have:

- a Packer template and four provisioner scripts that build Ubuntu 24.04;
- a sealed `ubuntu-2404-golden.qcow2` file;
- the image imported into the cluster and registered as a `DataSource`.

Hand-built templates are manual, hard to reproduce and impossible to code-review. Packer runs the whole process from a file: install, packages, hardening, sealing. It produces the same qcow2 each time. Packer does not run in the cluster. It runs on a build machine, a workstation, a CI runner or a build server, and you import the result.

![Packer on a build machine downloads the Ubuntu cloud image, boots it in QEMU, runs four scripts, and writes a sealed qcow2. The qcow2 is pushed to a registry or HTTP server, or uploaded with virtctl, and CDI imports it into the golden-images namespace, where a DataSource names it.](images/04-packer-image-builds.drawio.svg)

The diagram shows the build and the import. Callout 1 is the build machine with Packer and QEMU (step 1). Callout 2 is the template and scripts in the `ubuntu-2404` folder (steps 2 and 3). Callout 3 is the sealed qcow2 that the build writes (step 4). Callout 4 is the registry, HTTP server or direct upload that carries the file to the cluster (step 5). Callout 5 is the DataVolume and DataSource in the golden-images namespace (step 6). The frames are the build machine, the registry, HTTP server or direct upload route, and the OpenShift cluster. Bold labels are created on this page. [Download the editable diagram](images/04-packer-image-builds.drawio.svg).

## Before you begin

- Read [Understand golden images in OpenShift Virtualization](01-golden-images.md).
- You have a Linux build machine with `/dev/kvm`. A build machine that is itself a VM must support nested virtualisation. Without KVM, QEMU falls back to software emulation and builds are extremely slow.
- The build machine has outbound access to download the cloud image, packages and updates, and about 10 to 20 GB of free disk for Ubuntu.
- You are signed in to the cluster with `oc` and `virtctl`, and the `golden-images` namespace exists.

## Terms used in this tutorial

- **Packer:** a HashiCorp tool that builds machine images from a template file.
- **HCL2:** the HashiCorp configuration language that Packer templates use. Packer 1.9 or later reads it.
- **QEMU builder:** the Packer plugin that boots a temporary VM in QEMU and exports its disk.
- **Provisioner:** a step in the build that runs inside the temporary VM, such as a shell script.
- **cloud-init NoCloud:** a data source that gives cloud-init its settings from a small CD labelled `cidata`.
- **Seal:** remove machine-specific state, so that every clone gets its own identity.
- **qcow2:** the QEMU disk image format.
- **CDI:** the Containerized Data Importer, which imports disks into PVCs.
- **DataSource:** a CDI resource that gives a disk a stable name that VMs clone from.

## Step 1: Prepare the build machine

Packer needs QEMU with KVM on the machine that runs it.

```bash
sudo dnf install -y qemu-kvm packer
```

That command is for RHEL and Fedora. On Ubuntu or Debian, run `sudo apt-get install -y qemu-kvm qemu-utils` and install Packer from the [HashiCorp install page](https://developer.hashicorp.com/packer/install). Check that `/dev/kvm` exists before you continue.

## Step 2: Get the template and scripts

Every file of the Packer template and its scripts is printed in [Files used in this page](#files-used-in-this-page). Create a folder `ubuntu-2404` on the build machine and save each file in it at the path shown in the layout. The layout is:

```text
ubuntu-2404/
  ubuntu-2404.pkr.hcl       # Packer template, cloud image source
  ubuntu-2404-iso.pkr.hcl   # Packer template, ISO source
  http/user-data            # autoinstall config, ISO method only
  files/99-custom-motd      # file to inject; you create it
  scripts/
    base.sh                 # base packages
    qemu-guest-agent.sh     # install and enable qemu-ga
    hardening.sh            # SSH hardening, remove build password
    seal.sh                 # clean up for cloning
```

The template [ubuntu-2404.pkr.hcl](#f-manifests-guides-packer-ubuntu-2404-ubuntu-2404-pkr-hcl) starts from the Ubuntu cloud image. These are the settings that matter:

- `iso_url` and `iso_checksum` point at the Ubuntu 24.04 cloud image and its `SHA256SUMS` file. Packer verifies the download against the checksum.
- `disk_image = true` tells Packer that the source is a ready disk to boot, not an installer ISO.
- `accelerator = "kvm"` uses KVM acceleration. `disk_size = "30G"` and `format = "qcow2"` set the output.
- `net_device = "virtio-net"` and `disk_interface = "virtio"` give the temporary VM the same virtual hardware as OpenShift Virtualization.
- `cd_content` and `cd_label = "cidata"` build a cloud-init NoCloud CD. Its user data sets a temporary password and turns on password SSH, so Packer can connect. Password login exists only for the build: `hardening.sh` turns it off before the image is sealed.
- `ssh_username`, `ssh_password` and `ssh_timeout` are how Packer connects to the temporary VM and how long it waits (10 minutes).
- `shutdown_command` powers the VM off cleanly when the scripts finish.
- The `build` block runs the four scripts as root through `execute_command`, copies `files/99-custom-motd` into the VM (create that file with your message of the day, or remove the two provisioners that use it), and writes a SHA-256 checksum file with the `checksum` post-processor.

## Step 3: Review the provisioner scripts

The four scripts run in the order the template lists them.

| Script | What it does |
|---|---|
| [base.sh](#f-manifests-guides-packer-ubuntu-2404-scripts-base-sh) | Runs `apt-get update` and `upgrade`, installs `openssh-server`, `curl`, `vim`, `ca-certificates`, `gnupg` and `lsb-release`, and enables SSH |
| [qemu-guest-agent.sh](#f-manifests-guides-packer-ubuntu-2404-scripts-qemu-guest-agent-sh) | Installs and enables `qemu-guest-agent` |
| [hardening.sh](#f-manifests-guides-packer-ubuntu-2404-scripts-hardening-sh) | Disables root login and password authentication in `sshd_config`, deletes the cloud-init drop-in that enabled password login, sets `ssh_pwauth: false` for cloned VMs, then deletes and locks the password of the build user, which the template passes in `BUILD_USER` (`ubuntu`, or `admin` for the ISO build). Add your organisation's hardening here |
| [seal.sh](#f-manifests-guides-packer-ubuntu-2404-scripts-seal-sh) | Runs `cloud-init clean --logs`, truncates `/etc/machine-id`, clears the apt cache and shell history, and zeroes free space for better compression |

Without the seal, every VM cloned from the image would share one machine identity. The finished image has no password login: SSH accepts keys only, and the build user is locked. Each cloned VM receives its SSH keys from cloud-init user data when it is created.

## Step 4: Build the image

`packer init` downloads the QEMU plugin that the template requires. `packer build` runs the build.

```bash
cd ubuntu-2404/
packer init .
packer build .
```

The build writes `output-ubuntu-2404/ubuntu-2404-golden.qcow2`. Check that the file exists.

## Step 5: Carry the image to the cluster

Choose one of three routes.

**Registry.** Wrap the qcow2 in a container image with [Containerfile](#f-manifests-guides-packer-import-containerfile). The `--chown=107:107` is the `qemu` user that KubeVirt runs the VM process as.

```bash
podman build -t registry.example.com/golden/ubuntu-2404:v2024.04.16 .
podman push registry.example.com/golden/ubuntu-2404:v2024.04.16
podman tag registry.example.com/golden/ubuntu-2404:v2024.04.16 registry.example.com/golden/ubuntu-2404:latest
podman push registry.example.com/golden/ubuntu-2404:latest
```

Then apply [datavolume-registry.yaml](#f-manifests-guides-packer-import-datavolume-registry-yaml), which imports `docker://registry.example.com/golden/ubuntu-2404:latest` into a 30 GiB PVC.

**HTTP or S3.** Upload the file, for example `aws s3 cp output-ubuntu-2404/ubuntu-2404-golden.qcow2 s3://golden-images/ubuntu-2404/latest.qcow2`, then apply [datavolume-http.yaml](#f-manifests-guides-packer-import-datavolume-http-yaml).

**Direct upload.** For a one-off import from a workstation:

```bash
virtctl image-upload dv ubuntu-2404-golden \
  --size=30Gi \
  --image-path=./output-ubuntu-2404/ubuntu-2404-golden.qcow2 \
  --storage-class=ocs-storagecluster-ceph-rbd \
  --uploadproxy-url=https://cdi-uploadproxy-openshift-cnv.apps.cluster.example.com \
  --namespace=golden-images
```

`virtctl` verifies the TLS certificate of the upload proxy. If your workstation does not trust the cluster's ingress certificate authority, point `SSL_CERT_FILE` at its bundle, which you can save with `oc get configmap default-ingress-cert -n openshift-config-managed -o jsonpath='{.data.ca-bundle\.crt}' > ca-bundle.crt`.

Whichever route you use, the DataVolume reaches `Succeeded` when the import finishes. Check it with `oc get dv ubuntu-2404-golden -n golden-images`.

## Step 6: Register the image as a data source

A `DataSource` gives the PVC a stable name that VMs clone from. Apply [datasource.yaml](#f-manifests-guides-packer-import-datasource-yaml).

```bash
oc apply -f datasource.yaml
```

New VMs can now name `ubuntu-2404-golden` in `sourceRef`, as in [Understand golden images in OpenShift Virtualization](01-golden-images.md).

## Build from the installer ISO instead

Use this route for full control over partitioning, file system layout and the installation. [ubuntu-2404-iso.pkr.hcl](#f-manifests-guides-packer-ubuntu-2404-ubuntu-2404-iso-pkr-hcl) boots the Ubuntu 24.04 live server ISO, with `boot_command` entries that pass `autoinstall ds='nocloud-net;s=http://{{ .HTTPIP }}:{{ .HTTPPort }}/'` to the kernel. Packer serves the `http` directory at that address. The autoinstall answer file is [http/user-data](#f-manifests-guides-packer-ubuntu-2404-http-user-data): locale, keyboard, DHCP on VirtIO interfaces, LVM storage, an `admin` build user, `openssh-server` and `qemu-guest-agent`. Create an empty `http/meta-data` file with `touch http/meta-data`. The `ssh_timeout` is 30 minutes because the installer is slower than a cloud image. Replace the placeholder password hash in `user-data` with your own, and set the same password in `ssh_password` in the template.

Packer connects to the build VM with the `admin` password, so `user-data` keeps `allow-pw: true` and gives `admin` passwordless `sudo` through the file `/etc/sudoers.d/90-packer-build`. Both exist only for the build. `hardening.sh` turns off password login and locks `admin`, and the template's `shutdown_command` deletes the sudo file as it powers the VM off. The image keeps cloud-init enabled, so each VM gets its SSH keys from cloud-init user data.

## Name and version each build

Name each build so that you can trace it. These tag patterns apply to registry images:

```text
registry.example.com/golden/<os>:<YYYY.MM.DD>      # dated build
registry.example.com/golden/<os>:latest            # most recent
registry.example.com/golden/<os>:<short-id>        # one build; the pipeline uses a random id
```

Use the short Git SHA of your templates as `<short-id>` if you want the tag to trace to source. Set it yourself, because the [build pipeline](05-pipeline-image-builds.md) does not.

A `DataImportCron` pointed at the `:latest` tag picks up each new Packer build.

## What Packer replaces and what it does not

Packer replaces the manual build-and-seal process. It does not replace cloud-init or sysprep, which still apply per-VM settings at deploy time. It does not replace a `DataImportCron`, which still pulls updated images into the cluster. It does not replace instancetypes and preferences, which still define compute and OS defaults. Packer also has an Ansible provisioner, so a team that already uses Ansible can reuse its playbooks.

## Next steps

- To delete the image, delete the `ubuntu-2404-golden` data source and data volume in `golden-images`, and remove the `output-ubuntu-2404` folder from the build machine.
- Build a Windows image in [Part 2: Build Windows images with Packer on OpenShift Virtualization](04-packer-image-builds-2-windows.md).
- Run builds from a pipeline in [Automate golden image builds with OpenShift Pipelines](05-pipeline-image-builds.md).

## Where these come from

- [HashiCorp Packer install page](https://developer.hashicorp.com/packer/install)
- [Ubuntu 24.04 cloud image](https://cloud-images.ubuntu.com/noble/current/)
- [Ubuntu 24.04 server ISO](https://releases.ubuntu.com/24.04/)

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-manifests-guides-packer-ubuntu-2404-ubuntu-2404-pkr-hcl"></a>
### `ubuntu-2404/ubuntu-2404.pkr.hcl`

Save as `ubuntu-2404/ubuntu-2404.pkr.hcl`. In the repository it is `manifests/guides/packer/ubuntu-2404/ubuntu-2404.pkr.hcl`.

```hcl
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
```

<a id="f-manifests-guides-packer-ubuntu-2404-scripts-base-sh"></a>
### `ubuntu-2404/scripts/base.sh`

Save as `ubuntu-2404/scripts/base.sh`. In the repository it is `manifests/guides/packer/ubuntu-2404/scripts/base.sh`.

```bash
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
```

<a id="f-manifests-guides-packer-ubuntu-2404-scripts-qemu-guest-agent-sh"></a>
### `ubuntu-2404/scripts/qemu-guest-agent.sh`

Save as `ubuntu-2404/scripts/qemu-guest-agent.sh`. In the repository it is `manifests/guides/packer/ubuntu-2404/scripts/qemu-guest-agent.sh`.

```bash
#!/bin/bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

apt-get install -y qemu-guest-agent
systemctl enable qemu-guest-agent
```

<a id="f-manifests-guides-packer-ubuntu-2404-scripts-hardening-sh"></a>
### `ubuntu-2404/scripts/hardening.sh`

Save as `ubuntu-2404/scripts/hardening.sh`. In the repository it is `manifests/guides/packer/ubuntu-2404/scripts/hardening.sh`.

```bash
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
```

<a id="f-manifests-guides-packer-ubuntu-2404-scripts-seal-sh"></a>
### `ubuntu-2404/scripts/seal.sh`

Save as `ubuntu-2404/scripts/seal.sh`. In the repository it is `manifests/guides/packer/ubuntu-2404/scripts/seal.sh`.

```bash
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
```

<a id="f-manifests-guides-packer-import-containerfile"></a>
### `import/Containerfile`

Save as `import/Containerfile`. In the repository it is `manifests/guides/packer/import/Containerfile`.

```
FROM scratch
ADD --chown=107:107 ubuntu-2404-golden.qcow2 /disk/
```

<a id="f-manifests-guides-packer-import-datavolume-registry-yaml"></a>
### `import/datavolume-registry.yaml`

Save as `import/datavolume-registry.yaml`. In the repository it is `manifests/guides/packer/import/datavolume-registry.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: ubuntu-2404-golden
  namespace: golden-images
spec:
  source:
    registry:
      url: "docker://registry.example.com/golden/ubuntu-2404:latest"
  storage:
    resources:
      requests:
        storage: 30Gi
```

<a id="f-manifests-guides-packer-import-datavolume-http-yaml"></a>
### `import/datavolume-http.yaml`

Save as `import/datavolume-http.yaml`. In the repository it is `manifests/guides/packer/import/datavolume-http.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: ubuntu-2404-golden
  namespace: golden-images
spec:
  source:
    http:
      url: "https://artefacts.example.com/golden-images/ubuntu-2404/latest.qcow2"
  storage:
    resources:
      requests:
        storage: 30Gi
```

<a id="f-manifests-guides-packer-import-datasource-yaml"></a>
### `import/datasource.yaml`

Save as `import/datasource.yaml`. In the repository it is `manifests/guides/packer/import/datasource.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataSource
metadata:
  name: ubuntu-2404-golden
  namespace: golden-images
spec:
  source:
    pvc:
      name: ubuntu-2404-golden
      namespace: golden-images
```

<a id="f-manifests-guides-packer-ubuntu-2404-ubuntu-2404-iso-pkr-hcl"></a>
### `ubuntu-2404/ubuntu-2404-iso.pkr.hcl`

Save as `ubuntu-2404/ubuntu-2404-iso.pkr.hcl`. In the repository it is `manifests/guides/packer/ubuntu-2404/ubuntu-2404-iso.pkr.hcl`.

```hcl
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
```

<a id="f-manifests-guides-packer-ubuntu-2404-http-user-data"></a>
### `ubuntu-2404/http/user-data`

Save as `ubuntu-2404/http/user-data`. In the repository it is `manifests/guides/packer/ubuntu-2404/http/user-data`.

```
#cloud-config
autoinstall:
  version: 1
  locale: en_US.UTF-8
  keyboard:
    layout: us
  network:
    network:
      version: 2
      ethernets:
        id0:
          match:
            driver: virtio*
          dhcp4: true
  storage:
    layout:
      name: lvm
      sizing-policy: all
  identity:
    hostname: packer-build
    username: admin
    password: "$6$rounds=4096$randomsalt$hashedpassword"
  ssh:
    install-server: true
    # Build only: Packer logs in with the build user's password. The seal
    # script turns password login off and locks the user before shutdown.
    allow-pw: true
  packages:
    - qemu-guest-agent
    - openssh-server
  late-commands:
    - curtin in-target -- systemctl enable qemu-guest-agent
    # Build only: lets Packer run its scripts with sudo. The shutdown command
    # in the template deletes this file.
    - echo 'admin ALL=(ALL) NOPASSWD:ALL' > /target/etc/sudoers.d/90-packer-build
    - chmod 440 /target/etc/sudoers.d/90-packer-build
```
