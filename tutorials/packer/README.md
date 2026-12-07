# Build a Fedora image with Packer on OpenShift Virtualization

Customise a Fedora 41 cloud image with the Packer QEMU builder, upload it to OpenShift Virtualization as a golden image and start a VM from it.

By the end of this tutorial you will have:

- a sealed `fedora41-golden.qcow2` built from the Fedora 41 cloud image;
- the image in a PVC in the `vm-golden-images` namespace;
- an instance type and a preference for the image;
- a VM named `packer-demo-vm` in the `tutorial-consumer` namespace that boots from a clone of the image.

This tutorial builds a clean image natively, not by migrating one from VMware. The [Build a Linux image with Packer for OpenShift Virtualization](../../guides/04-packer-image-builds.md) covers the same tool for Ubuntu and Windows.

![Packer and QEMU on a build machine boot the Fedora cloud qcow2 with a cloud-init CD, run four scripts over SSH and write a sealed qcow2. virtctl image-upload or a CDI HTTP source puts it in a PVC in vm-golden-images. A DataVolume clone gives the consumer VM in tutorial-consumer its disk.](images/packer-fedora41.drawio.svg)

The diagram shows the build and the clone. Callout 1 is the build with Packer and QEMU on a build machine or CI (step 1). Callout 2 is the sealed qcow2 (step 2). Callout 3 is the PVC in `vm-golden-images` (step 3). Callout 4 is the instance type and preference (step 4). Callout 5 is the consumer VM (step 5). The frames are the build machine or CI, the OpenShift cluster, the vm-golden-images namespace and the tutorial-consumer namespace. The virtctl upload or CDI HTTP source is the route in step 3. Bold labels are created on this page. [Download the editable diagram](images/packer-fedora41.drawio.svg).

## Before you begin

- Packer 1.10 or later, QEMU 8.0 or later, `virtctl` that matches the cluster and `oc` that matches the cluster are installed. On macOS, `brew install packer qemu virtctl openshift-cli` installs them. You can also get `virtctl` from the OpenShift console.
- You are signed in to the cluster with `oc`, and the `vm-golden-images` namespace exists.
- You have an SSH public key for the consumer VM.
- The `ocs-storagecluster-ceph-rbd-virtualization` storage class exists, or you replace it in the commands and manifests.

Check the tools:

```bash
packer version
qemu-system-x86_64 --version
virtctl version --client
```

## Terms used in this tutorial

- **Packer:** a HashiCorp tool that builds machine images from a template.
- **QEMU builder:** the Packer plugin that boots a temporary VM in QEMU and exports its disk.
- **cloud-init NoCloud:** a cloud-init data source that reads its settings from a small CD. Packer attaches one that creates a temporary `packer` user.
- **Provisioner:** a script that Packer runs inside the temporary VM.
- **Seal:** remove machine-specific state so that each clone gets its own identity.
- **Golden image:** a configured disk that new VMs clone.
- **CDI HTTP source:** a DataVolume source that makes the cluster download an image from a URL.
- **VirtualMachineInstancetype:** a reusable definition of compute (CPU and memory).
- **VirtualMachinePreference:** a reusable definition of guest defaults (VirtIO, EFI, q35).
- **HVF:** the macOS hypervisor acceleration that QEMU uses on Apple Silicon, in place of KVM.

## The files in this tutorial

```text
packer/
  fedora41.pkr.hcl           # Packer template: QEMU builder and provisioners (printed in Files used in this page)
  apple-silicon.pkrvars.hcl  # variable overrides for Apple Silicon Macs
  scripts/
    01-packages.sh           # install packages for OpenShift Virtualization
    02-cloud-init.sh         # configure cloud-init for the NoCloud datasource
    03-harden.sh             # lock root, disable password SSH
    99-seal.sh               # wipe machine-id, SSH keys, cloud-init state
  manifests/
    datavolume.yaml          # CDI DataVolume, the upload target
    instancetype.yaml        # VirtualMachineInstancetype
    preference.yaml          # VirtualMachinePreference: VirtIO, EFI, q35
    consumer-vm.yaml         # a VM that clones the golden image
```

Unlike an ISO install, this template starts from a pre-built Fedora cloud image. Packer downloads the Fedora Cloud Base qcow2, which has cloud-init enabled and VirtIO natively. It boots the image in QEMU with a cloud-init NoCloud CD that creates the temporary `packer` user, connects over SSH as that user, runs the scripts, shuts the VM down and compresses the output qcow2. This avoids kickstart files and GRUB boot editing, and it works the same on x86_64 and aarch64.

| Script | What it does |
|---|---|
| [01-packages.sh](#f-tutorials-packer-scripts-01-packages-sh) | Runs `dnf update` and installs cloud-init, qemu-guest-agent and growpart |
| [02-cloud-init.sh](#f-tutorials-packer-scripts-02-cloud-init-sh) | Configures the NoCloud datasource, the default user and growpart |
| [03-harden.sh](#f-tutorials-packer-scripts-03-harden-sh) | Disables root SSH and password authentication, and locks the root password |
| [99-seal.sh](#f-tutorials-packer-scripts-99-seal-sh) | Removes the `packer` user, wipes the machine-id, SSH host keys and cloud-init state, and zeroes free space |

The seal step matters. Without it, every VM cloned from the image would share one machine-id and one set of SSH host keys.

## Step 1: Build the image

Initialise the plugins, validate the template and build. The build takes roughly 10 to 15 minutes, depending on network speed.

```bash
cd packer
packer init fedora41.pkr.hcl
packer validate fedora41.pkr.hcl
packer build fedora41.pkr.hcl
```

`packer init` downloads the plugins that the template needs. `packer validate` checks the template syntax. The default build is for x86_64, on an Intel Mac or on Linux with KVM.

On an Apple Silicon Mac (M1 to M4), use the aarch64 variant with HVF acceleration. It produces an aarch64 image. For an x86_64 cluster image, build on a Linux x86_64 host or in CI with `accelerator = "kvm"`.

```bash
packer build -var-file=apple-silicon.pkrvars.hcl fedora41.pkr.hcl
```

On Linux with KVM, set the accelerator on the command line:

```bash
packer build -var 'accelerator=kvm' fedora41.pkr.hcl
```

The build writes `output/fedora41-golden.qcow2`.

## Step 2: Inspect the image

Check the format and size of the output file.

```bash
qemu-img info output/fedora41-golden.qcow2
```

The output reports the file format and the virtual size. Check that the format is `qcow2`.

## Step 3: Upload the image to the cluster

Choose one route. Both write a PVC in `vm-golden-images`.

Option A uploads directly with `virtctl`. First set up TLS trust. `virtctl` checks the certificate of the CDI upload proxy route, which the cluster's ingress certificate authority signs. Find the route host, save the authority's certificate bundle and point `virtctl` at it:

```bash
oc get route cdi-uploadproxy -n openshift-cnv -o jsonpath='{.spec.host}'
oc get configmap default-ingress-cert -n openshift-config-managed \
  -o jsonpath='{.data.ca-bundle\.crt}' > ca-bundle.crt
export SSL_CERT_FILE="$PWD/ca-bundle.crt"
```

Use the host from the first command as `<upload-proxy-host>` in the upload commands that follow. On Linux, `SSL_CERT_FILE` tells `virtctl` which authority to trust. On macOS, Go ignores that variable, so add `ca-bundle.crt` to the system keychain as a trusted certificate instead. If your route uses another certificate, save the authority that signed it as `ca-bundle.crt`.


```bash
oc whoami
oc project vm-golden-images

virtctl image-upload dv fedora41-packer-v1 \
  --namespace vm-golden-images \
  --size 10Gi \
  --image-path output/fedora41-golden.qcow2 \
  --storage-class ocs-storagecluster-ceph-rbd-virtualization \
  --uploadproxy-url https://<upload-proxy-host>
```

`oc whoami` confirms which user you are. `--size` is the PVC size. `--uploadproxy-url` is the upload proxy route, and `virtctl` verifies its certificate.

Option B uses a CDI HTTP source, which fits GitOps. Host the qcow2 on an HTTP server, set its address under `spec.source.http.url` in [manifests/datavolume.yaml](#f-tutorials-packer-manifests-datavolume-yaml), and apply the file:

```yaml
spec:
  source:
    http:
      url: "https://artifacts.example.com/images/fedora41-golden.qcow2"
```

```bash
oc apply -f manifests/datavolume.yaml
```

Check the DataVolume with `oc get dv -n vm-golden-images`. It reaches `Succeeded` when the PVC is ready.

## Step 4: Create the instance type and the preference

The instance type sets the compute size, and the preference sets the guest defaults.

```bash
oc apply -f manifests/instancetype.yaml
oc apply -f manifests/preference.yaml
```

[instancetype.yaml](#f-tutorials-packer-manifests-instancetype-yaml) and [preference.yaml](#f-tutorials-packer-manifests-preference-yaml) hold the definitions. The preference selects VirtIO devices, EFI firmware and the q35 machine type.

## Step 5: Start a VM from the golden image

Edit [manifests/consumer-vm.yaml](#f-tutorials-packer-manifests-consumer-vm-yaml) to replace the SSH key placeholder with your public key, then apply it.

```bash
oc apply -f manifests/consumer-vm.yaml
oc get vm packer-demo-vm -n tutorial-consumer -w
```

The second command watches the VM until it is running. Then open a console or an SSH session:

```bash
virtctl console packer-demo-vm -n tutorial-consumer
virtctl ssh fedora@packer-demo-vm -n tutorial-consumer
```

## Customise the build

- **Add packages.** Edit `scripts/01-packages.sh`, or add a script between `03` and `99`. The scripts run in numeric order.
- **Use a larger disk.** Run `packer build -var 'disk_size=20G' fedora41.pkr.hcl`, then set the DataVolume `storage.resources.requests.storage` to match.
- **Use a different OS.** Replace the cloud image URL and checksum. Most distributions publish cloud images with cloud-init included. For RHEL, use the RHEL KVM Guest Image from the Red Hat CDN. For Ubuntu, use the Ubuntu Cloud Image (`.img`, renamed to `.qcow2`). CentOS Stream images come from the CentOS mirrors.

## Packer build or CDI HTTP import

| | Packer build | CDI HTTP import |
|---|---|---|
| Input | Cloud image (qcow2) | Cloud image (qcow2) |
| Customisation | Full control through provisioner scripts | Limited to cloud-init on first boot |
| Reproducibility | Fully reproducible from source | Depends on the upstream image |
| Build time | About 10 to 15 minutes | Minutes (download only) |
| Fits | Custom hardened images and compliance needs | Standard images where the upstream is trusted |

Use Packer when packages, hardening or configuration must be in the image. [Set up OpenShift GitOps for golden images on ROKS](../gitops-golden-images/gitops-golden-images.md) uses the CDI HTTP import route.

## Next steps

- Delete the consumer VM and its namespace with `oc delete vm packer-demo-vm -n tutorial-consumer` and `oc delete ns tutorial-consumer`. Delete the golden PVC with `oc delete dv fedora41-packer-v1 -n vm-golden-images`.
- Run the build in CI, such as GitHub Actions or Tekton. See [Automate golden image builds with OpenShift Pipelines](../../guides/05-pipeline-image-builds.md).
- Manage the golden images through Git with [Set up OpenShift GitOps for golden images on ROKS](../gitops-golden-images/gitops-golden-images.md).

## Where these come from

This page draws on the files in this folder. The source page cites no vendor URL.

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-fedora41-pkr-hcl"></a>
### `fedora41.pkr.hcl`

Save as `fedora41.pkr.hcl`.

```hcl
packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.0"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

# ──────────────────────────────────────────────
# Variables
# ──────────────────────────────────────────────

variable "cloud_image_url" {
  type    = string
  default = "https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-41-1.4.x86_64.qcow2"
}

variable "cloud_image_checksum" {
  type    = string
  default = "sha256:6205ae0c524b4d1816dbd3573ce29b5c44ed26c9fbc874fbe48c41c89dd0bac2"
}

variable "disk_size" {
  type    = string
  default = "10G"
}

variable "memory" {
  type    = number
  default = 2048
}

variable "cpus" {
  type    = number
  default = 2
}

variable "ssh_password" {
  type      = string
  default   = "packer"
  sensitive = true
}

variable "output_directory" {
  type    = string
  default = "output"
}

variable "accelerator" {
  type        = string
  default     = "hvf"
  description = "QEMU accelerator: hvf (macOS Intel), kvm (Linux), tcg (software emulation)"
}

variable "qemu_binary" {
  type        = string
  default     = "qemu-system-x86_64"
  description = "QEMU binary: qemu-system-x86_64 or qemu-system-aarch64"
}

variable "machine_type" {
  type        = string
  default     = ""
  description = "QEMU machine type. Leave empty for x86_64 default. Set to 'virt,gic-version=max' for aarch64."
}

variable "efi_boot" {
  type        = bool
  default     = false
  description = "Enable EFI boot. Required for aarch64, optional for x86_64."
}

variable "efi_firmware_code" {
  type        = string
  default     = ""
  description = "Path to EFI firmware CODE file (e.g. edk2-aarch64-code.fd)."
}

variable "efi_firmware_vars" {
  type        = string
  default     = ""
  description = "Path to EFI firmware VARS file (e.g. edk2-arm-vars.fd)."
}

variable "cpu_model" {
  type        = string
  default     = ""
  description = "CPU model. Set to 'host' for HVF/KVM acceleration. Leave empty for default."
}

# ──────────────────────────────────────────────
# Source: QEMU builder (cloud image customisation)
# ──────────────────────────────────────────────

source "qemu" "fedora41" {
  # Boot from the cloud image directly — no ISO, no installer, no GRUB editing.
  # Packer copies the image, boots it, SSHes in, runs provisioners, and outputs
  # the modified qcow2.
  iso_url      = var.cloud_image_url
  iso_checksum = var.cloud_image_checksum
  disk_image   = true

  output_directory = var.output_directory
  vm_name          = "fedora41-golden.qcow2"

  format         = "qcow2"
  disk_size      = var.disk_size
  disk_interface = "virtio"
  net_device     = "virtio-net"
  memory         = var.memory
  cpus           = var.cpus
  accelerator    = var.accelerator
  qemu_binary    = var.qemu_binary
  machine_type   = var.machine_type != "" ? var.machine_type : null
  cpu_model      = var.cpu_model != "" ? var.cpu_model : null

  # EFI boot — required for aarch64
  efi_boot          = var.efi_boot
  efi_firmware_code = var.efi_firmware_code != "" ? var.efi_firmware_code : null
  efi_firmware_vars = var.efi_firmware_vars != "" ? var.efi_firmware_vars : null

  headless = true

  # Cloud-init user-data: create a 'packer' user with password auth for SSH.
  # This is injected via a secondary CD (NoCloud datasource).
  cd_content = {
    "meta-data" = ""
    "user-data" = <<-USERDATA
      #cloud-config
      users:
        - name: packer
          sudo: ALL=(ALL) NOPASSWD:ALL
          shell: /bin/bash
          lock_passwd: false
          plain_text_passwd: ${var.ssh_password}
      ssh_pwauth: true
      USERDATA
  }
  cd_label = "cidata"

  # No boot_command needed — the cloud image boots directly with cloud-init.
  boot_wait    = "30s"
  boot_command = []

  # SSH connection — matches cloud-init user config above
  communicator    = "ssh"
  ssh_username    = "packer"
  ssh_password    = var.ssh_password
  ssh_timeout     = "10m"
  shutdown_command = "sudo shutdown -P now"
}

# ──────────────────────────────────────────────
# Build
# ──────────────────────────────────────────────

build {
  sources = ["source.qemu.fedora41"]

  # Phase 1: Base hardening and packages
  provisioner "shell" {
    execute_command = "sudo sh -c '{{ .Vars }} {{ .Path }}'"
    scripts = [
      "scripts/01-packages.sh",
      "scripts/02-cloud-init.sh",
      "scripts/03-harden.sh",
      "scripts/99-seal.sh",
    ]
  }

  # Compress the output image
  post-processor "shell-local" {
    inline = [
      "qemu-img convert -c -O qcow2 ${var.output_directory}/fedora41-golden.qcow2 ${var.output_directory}/fedora41-golden-compressed.qcow2",
      "mv ${var.output_directory}/fedora41-golden-compressed.qcow2 ${var.output_directory}/fedora41-golden.qcow2",
      "echo '==> Image ready: ${var.output_directory}/fedora41-golden.qcow2'",
    ]
  }
}
```

<a id="f-apple-silicon-pkrvars-hcl"></a>
### `apple-silicon.pkrvars.hcl`

Save as `apple-silicon.pkrvars.hcl`.

```hcl
# Variable overrides for building on Apple Silicon (M1/M2/M3/M4) Macs.
# Uses aarch64 Fedora Cloud image with HVF hardware acceleration and EFI boot.
#
# Usage:
#   packer build -var-file=apple-silicon.pkrvars.hcl fedora41.pkr.hcl
#
# Note: This produces an aarch64 image. For x86_64 cluster images,
# build on a Linux x86_64 host or in CI with accelerator = "kvm".

cloud_image_url      = "https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-41-1.4.aarch64.qcow2"
cloud_image_checksum = "sha256:085883b42c7e3b980e366a1fe006cd0ff15877f7e6e984426f3c6c67c7cc2faa"
accelerator          = "hvf"
qemu_binary          = "qemu-system-aarch64"
machine_type         = "virt,gic-version=max"
cpu_model            = "host"
efi_boot             = true
efi_firmware_code    = "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"
efi_firmware_vars    = "/opt/homebrew/share/qemu/edk2-arm-vars.fd"
```

<a id="f-tutorials-packer-scripts-01-packages-sh"></a>
### `scripts/01-packages.sh`

Save as `scripts/01-packages.sh`. In the repository it is `tutorials/packer/scripts/01-packages.sh`.

```bash
#!/usr/bin/env bash
set -euo pipefail

echo "==> Updating packages"
dnf -y update

echo "==> Installing additional packages for OCP Virtualization"
dnf -y install \
  cloud-init \
  cloud-utils-growpart \
  qemu-guest-agent \
  bash-completion \
  vim-minimal

echo "==> Cleaning dnf cache"
dnf clean all
```

<a id="f-tutorials-packer-scripts-02-cloud-init-sh"></a>
### `scripts/02-cloud-init.sh`

Save as `scripts/02-cloud-init.sh`. In the repository it is `tutorials/packer/scripts/02-cloud-init.sh`.

```bash
#!/usr/bin/env bash
set -euo pipefail

echo "==> Configuring cloud-init for OCP Virtualization (NoCloud datasource)"

cat > /etc/cloud/cloud.cfg.d/99-ocp-virt.cfg <<'CLOUD'
# OCP Virtualization provides user-data via NoCloud (cloudInitNoCloud volume).
# Disable datasources that will never be present and slow down boot.
datasource_list: [NoCloud, None]

system_info:
  default_user:
    name: fedora
    lock_passwd: true
    gecos: Fedora
    groups: [wheel, adm, systemd-journal]
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
    shell: /bin/bash

# Grow the root filesystem on first boot to fill the PVC
growpart:
  mode: auto
  devices: ['/']

# Reset the hostname so cloud-init can set it from user-data
preserve_hostname: false
CLOUD

echo "==> cloud-init configured"
```

<a id="f-tutorials-packer-scripts-03-harden-sh"></a>
### `scripts/03-harden.sh`

Save as `scripts/03-harden.sh`. In the repository it is `tutorials/packer/scripts/03-harden.sh`.

```bash
#!/usr/bin/env bash
set -euo pipefail

echo "==> Applying basic hardening"

# Disable root SSH login — cloud-init creates the default user
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config

# Disable password authentication — SSH keys only
sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config

# Lock root password
passwd -l root

echo "==> Hardening complete"
```

<a id="f-tutorials-packer-scripts-99-seal-sh"></a>
### `scripts/99-seal.sh`

Save as `scripts/99-seal.sh`. In the repository it is `tutorials/packer/scripts/99-seal.sh`.

```bash
#!/usr/bin/env bash
set -euo pipefail

# Seal the image so every clone boots as a fresh instance.

echo "==> Sealing image for golden template use"

# Remove the Packer build user — cloud-init creates the real user on first boot
userdel -r packer 2>/dev/null || true

# Reset cloud-init so it runs on next boot
cloud-init clean --logs --seed

# Remove SSH host keys — regenerated on first boot
rm -f /etc/ssh/ssh_host_*

# Clear machine-id — systemd regenerates this on boot
truncate -s 0 /etc/machine-id
rm -f /var/lib/dbus/machine-id

# Clear authorized_keys for all users
find /home -name authorized_keys -delete 2>/dev/null || true
rm -f /root/.ssh/authorized_keys

# Clear logs
journalctl --rotate 2>/dev/null || true
journalctl --vacuum-time=1s 2>/dev/null || true
rm -rf /var/log/*.log /var/log/*.old /var/log/anaconda

# Clear temp and caches
rm -rf /tmp/* /var/tmp/*
dnf clean all
rm -rf /var/cache/dnf

# Zero free space for better compression
dd if=/dev/zero of=/EMPTY bs=1M 2>/dev/null || true
rm -f /EMPTY
sync

echo "==> Image sealed"
```

<a id="f-tutorials-packer-manifests-datavolume-yaml"></a>
### `manifests/datavolume.yaml`

Save as `manifests/datavolume.yaml`. In the repository it is `tutorials/packer/manifests/datavolume.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: fedora41-packer-v1
  namespace: vm-golden-images
  labels:
    os-family: linux
    image-status: current
    build-method: packer
  annotations:
    golden-image/os-version: "Fedora 41"
    golden-image/source: "Packer QEMU build"
    golden-image/sealed-by: "cloud-init clean"
spec:
  source:
    # After building, upload the qcow2 with:
    #   virtctl image-upload dv fedora41-packer-v1 \
    #     --namespace vm-golden-images \
    #     --size 10Gi \
    #     --image-path output/fedora41-golden.qcow2 \
    #     --storage-class ocs-storagecluster-ceph-rbd-virtualization \
    #     --uploadproxy-url https://<upload-proxy-host>
    #
    # Alternatively, host the qcow2 on an HTTP server and use:
    upload: {}
  storage:
    storageClassName: ocs-storagecluster-ceph-rbd-virtualization
    resources:
      requests:
        storage: 10Gi
```

<a id="f-tutorials-packer-manifests-instancetype-yaml"></a>
### `manifests/instancetype.yaml`

Save as `manifests/instancetype.yaml`. In the repository it is `tutorials/packer/manifests/instancetype.yaml`.

```yaml
apiVersion: instancetype.kubevirt.io/v1beta1
kind: VirtualMachineInstancetype
metadata:
  name: fedora-small
  namespace: vm-golden-images
spec:
  cpu:
    guest: 2
  memory:
    guest: 4Gi
```

<a id="f-tutorials-packer-manifests-preference-yaml"></a>
### `manifests/preference.yaml`

Save as `manifests/preference.yaml`. In the repository it is `tutorials/packer/manifests/preference.yaml`.

```yaml
apiVersion: instancetype.kubevirt.io/v1beta1
kind: VirtualMachinePreference
metadata:
  name: fedora41-packer-golden
  namespace: vm-golden-images
spec:
  cpu:
    preferredCPUTopology: preferSockets
  devices:
    preferredDiskBus: virtio
    preferredInterfaceModel: virtio
    preferredNetworkInterfaceMultiQueue: true
  firmware:
    preferredUseEfi: true
    preferredUseSecureBoot: false
  machine:
    preferredMachineType: q35
```

<a id="f-tutorials-packer-manifests-consumer-vm-yaml"></a>
### `manifests/consumer-vm.yaml`

Save as `manifests/consumer-vm.yaml`. In the repository it is `tutorials/packer/manifests/consumer-vm.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: packer-demo-vm
  namespace: tutorial-consumer
spec:
  instancetype:
    kind: VirtualMachineInstancetype
    name: fedora-small
    inferFromVolume: false
  preference:
    kind: VirtualMachinePreference
    name: fedora41-packer-golden
    inferFromVolume: false
  runStrategy: Always
  dataVolumeTemplates:
    - metadata:
        name: packer-demo-vm-rootdisk
      spec:
        source:
          pvc:
            namespace: vm-golden-images
            name: fedora41-packer-v1
        storage:
          storageClassName: ocs-storagecluster-ceph-rbd-virtualization
          resources:
            requests:
              storage: 10Gi
  template:
    spec:
      domain:
        devices:
          disks:
            - name: rootdisk
              disk:
                bus: virtio
          interfaces:
            - name: default
              masquerade: {}
        resources: {}
      networks:
        - name: default
          pod: {}
      volumes:
        - name: rootdisk
          dataVolume:
            name: packer-demo-vm-rootdisk
        - name: cloudinitdisk
          cloudInitNoCloud:
            userData: |
              #cloud-config
              hostname: packer-demo-vm
              ssh_authorized_keys:
                - ssh-rsa AAAAB3_REPLACE_WITH_YOUR_KEY user@workstation
              runcmd:
                - echo "Packer-built golden image clone successful" > /var/log/clone-status.txt
```
