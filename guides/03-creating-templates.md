# Choose a template method in OpenShift Virtualization

OpenShift Virtualization has five ways to create a golden disk for new VMs. This page compares them and gives the commands and shared steps.

In VMware you build a VM, install the OS, configure it and convert it to a template. In OpenShift Virtualization the end result is the same, a golden disk that new VMs clone, but the route differs by operating system and by how much you want to automate. Read [Understand golden images in OpenShift Virtualization](01-golden-images.md) first for the resources that these methods produce.

![Five ways to create a golden disk (cloud image import, ISO install in a build VM, containerDisk, libguestfs customisation and Packer) all end as a golden disk DataVolume with a DataSource. New VMs clone from the DataSource.](images/03-creating-templates.drawio.svg)

The diagram shows the five methods and what they produce. Callouts 1 to 5 are the methods, in the order of the sections on this page. Callout 6 is the golden disk and its DataSource, which every method produces. A new VM clones from it. [Download the editable diagram](images/03-creating-templates.drawio.svg).

## Terms used in this page

- **Cloud image:** a pre-built disk image that an operating system vendor publishes, with cloud-init enabled.
- **DataVolume:** a CDI resource that imports or clones a disk into a persistent volume claim.
- **DataSource:** a CDI resource that gives a disk a stable name. VMs clone from it.
- **DataImportCron:** a CDI resource that imports an image on a schedule and moves a data source to the newest import.
- **cloud-init:** the guest tool that applies first-boot settings on Linux.
- **sysprep:** the Windows tool that removes machine-specific data so that an image can be cloned.
- **libguestfs:** a set of tools, including `virt-customize` and `virt-builder`, that change a disk image without booting it.
- **containerDisk:** a disk image packaged inside a container image and stored in a container registry.
- **Instancetype and preference:** reusable definitions of compute size and of guest operating system defaults.
- **virtio-win:** the Red Hat package of VirtIO drivers and guest tools for Windows.

## Which method fits

The table compares the five methods. Windows has no vendor cloud image, so a Windows template starts from an ISO install or a Packer build.

| Method | Ubuntu | Windows | Automation | Keeps state | Use it for |
|---|---|---|---|---|---|
| 1. Cloud image | Yes | No | High | Yes | A fast start from a standard image |
| 2. ISO install | Yes | Yes | Medium, with autoinstall or Autounattend | Yes | Full control, and Windows builds |
| 3. libguestfs | Yes | Limited | High | Yes | CI pipelines and offline changes |
| 4. containerDisk | Yes | Possible | High | No | Stateless or ephemeral VMs |
| 5. Red Hat templates | Yes | Yes | High | Yes | Self-service with guardrails |

## Method 1: Create a template from a vendor cloud image

Import a vendor image, customise it with cloud-init and register it. Ubuntu publishes qcow2 cloud images at [Ubuntu 22.04](https://cloud-images.ubuntu.com/jammy/current/) and [Ubuntu 24.04](https://cloud-images.ubuntu.com/noble/current/). Microsoft publishes no cloud-init image for Windows.

1. Import the image with [ubuntu-cloud-image-datavolume.yaml](#f-manifests-guides-templates-ubuntu-cloud-image-datavolume-yaml). It imports the Ubuntu 24.04 image over HTTP into a 30 GiB PVC. Watch it with `oc get dv ubuntu-2404-golden -n golden-images -w` until it reaches `Succeeded`.
2. Boot a one-off VM to validate the image and apply what cloud-init cannot. [ubuntu-build-vm.yaml](#f-manifests-guides-templates-ubuntu-build-vm-yaml) clones the disk, sets the hostname `golden-build` and installs `qemu-guest-agent` and `openssh-server`.
3. Seal the VM and stop it. Connect with `virtctl ssh ubuntu-2404-build -n golden-images` and run:

   ```bash
   sudo cloud-init clean --logs
   sudo truncate -s 0 /etc/machine-id
   sudo rm -f /var/lib/dbus/machine-id
   sudo shutdown -h now
   ```

   The `cloud-init clean` command removes first-boot state, so cloud-init runs again on each clone. Truncating `/etc/machine-id` gives every clone its own identity.
4. Register the root PVC with [ubuntu-datasource.yaml](#f-manifests-guides-templates-ubuntu-datasource-yaml). New VMs can now clone from the data source.

To keep the image current, [ubuntu-dataimportcron.yaml](#f-manifests-guides-templates-ubuntu-dataimportcron-yaml) imports the newest image at 04:00 every Monday (`schedule: "0 4 * * 1"`) and updates the data source. For custom packages, agents or hardening, combine the cron with a customisation pipeline instead of using the raw vendor image.

## Method 2: Create a template from an ISO

Boot an installer from an ISO, install the OS, configure it and seal it. This is the familiar VMware workflow, and the route for Windows.

1. Import or upload the ISO. [windows-iso-datavolume.yaml](#f-manifests-guides-templates-windows-iso-datavolume-yaml) imports a Windows Server 2022 ISO over HTTP (`contentType: archive`, 6 GiB). To upload a local file instead, use `virtctl image-upload`:

   ```bash
   virtctl image-upload dv ubuntu-2404-iso \
     --size=2Gi \
     --image-path=./ubuntu-24.04-live-server-amd64.iso \
     --uploadproxy-url=https://cdi-uploadproxy-openshift-cnv.apps.cluster.example.com \
     --namespace=golden-images
   ```

   `virtctl` verifies the certificate of the upload proxy route. If it does not trust the certificate, set `SSL_CERT_FILE` to the cluster's ingress certificate authority bundle, as [Build golden images with Tekton pipelines](05-pipeline-image-builds.md) shows in step 3.

2. Create an empty boot disk with [windows-blank-root-datavolume.yaml](#f-manifests-guides-templates-windows-blank-root-datavolume-yaml), a blank 60 GiB DataVolume.
3. Boot the installer VM. For Windows use [windows-build-vm.yaml](#f-manifests-guides-templates-windows-build-vm-yaml): 4 cores, 8 GiB, the blank disk, the ISO and a `virtio-win` container disk as a second CD-ROM, plus Hyper-V enlightenments. For Ubuntu use [ubuntu-iso-build-vm.yaml](#f-manifests-guides-templates-ubuntu-iso-build-vm-yaml).
4. Open the console: `virtctl vnc win2022-build -n golden-images` for a graphical console, which Windows needs, or `virtctl console win2022-build -n golden-images` for serial. The OpenShift console also has a VNC console under **Virtualization > VirtualMachines**.
5. Install the OS. During Windows Setup the disk list is empty until you load the storage driver. Select **Load driver**, browse the VirtIO CD-ROM to `viostor\2k22\amd64` for the storage driver, then `NetKVM\2k22\amd64` for the network driver.
6. Prepare the image. On Windows, open PowerShell as administrator in the VM and run:

   ```powershell
   D:\virtio-win-gt-x64.msi /quiet /norestart
   Get-Service QEMU-GA
   C:\Windows\System32\Sysprep\sysprep.exe /generalize /oobe /shutdown
   ```

   The first command installs the VirtIO drivers and the guest agent. `Get-Service QEMU-GA` checks that the agent service exists. Sysprep removes machine data and powers the VM off. On Ubuntu, run `apt-get install -y qemu-guest-agent`, `systemctl enable qemu-guest-agent` and the seal commands from method 1.

A Windows build VM that ends with `sysprep /shutdown` needs `runStrategy: RerunOnFailure`. With `running: true`, KubeVirt restarts the VM after sysprep powers it off. [Create a Windows image by hand on OpenShift Virtualization](../tutorials/windows/windows-image-manual.md) walks through the whole procedure, and [Build a BIOS Windows golden image with Tekton pipelines](../tutorials/windows/windows-image-pipeline.md) automates it.

### Make the install unattended

For repeatable Windows builds, put an answer file in a Secret and attach it as a `sysprep` volume on a SATA CD-ROM. The answer file holds the administrator password, so a Secret fits better than a ConfigMap:

```bash
oc create secret generic win2022-autounattend \
  --from-file=Autounattend.xml=./Autounattend.xml \
  -n golden-images
```

The `sysprep` volume presents the Secret as a filesystem that Windows Setup finds. The answer file drives locale, partitioning, product key, administrator password, driver injection and the final `sysprep /generalize /oobe /shutdown`. Set a strong administrator password of your own in the answer file before you create the Secret. The Windows pipeline tutorials use a Secret key named `Autounattend.xml` with a capital A, and they report that a lowercase name is silently ignored.

For Ubuntu, [ubuntu-autoinstall-cloud-init.yaml](#f-manifests-guides-templates-ubuntu-autoinstall-cloud-init-yaml) is an `autoinstall` document in a second `cloudInitNoCloud` volume. It removes the interactive installer.

## Method 3: Customise a disk image offline with libguestfs

`virt-customize` and `virt-builder` change a disk image without a running VM. They install packages, copy files and run scripts. They run on a Linux workstation or in a CI pipeline, not in the cluster.

Install them with `sudo dnf install -y libguestfs-tools` on RHEL or Fedora, or `sudo apt-get install -y libguestfs-tools` on Ubuntu or Debian. Then layer your changes on a vendor image:

```bash
wget https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img

virt-customize -a noble-server-cloudimg-amd64.img \
  --install qemu-guest-agent,openssh-server,curl,vim \
  --run-command 'systemctl enable qemu-guest-agent' \
  --run-command 'systemctl enable ssh' \
  --run-command 'echo "PermitRootLogin no" >> /etc/ssh/sshd_config' \
  --copy-in ./custom-motd:/etc/ \
  --truncate /etc/machine-id \
  --run-command 'cloud-init clean --logs'
```

`virt-builder` downloads a base image and customises it in one step:

```bash
virt-builder ubuntu-24.04 \
  --size 30G \
  --format qcow2 \
  --output ubuntu-2404-golden.qcow2 \
  --install qemu-guest-agent,openssh-server \
  --run-command 'systemctl enable qemu-guest-agent' \
  --truncate /etc/machine-id \
  --run-command 'cloud-init clean --logs'
```

libguestfs has limited Windows support. It can inject files and edit the registry, but it cannot run PowerShell or install MSIs, so use it on Windows only to copy files, for example `virt-customize -a win2022-golden.qcow2 --copy-in ./unattend.xml:/Windows/Panther/`.

Upload the result into the cluster, then register a data source as in method 1:

```bash
virtctl image-upload dv ubuntu-2404-golden \
  --size=30Gi \
  --image-path=./ubuntu-2404-golden.qcow2 \
  --storage-class=ocs-storagecluster-ceph-rbd \
  --uploadproxy-url=https://cdi-uploadproxy-openshift-cnv.apps.cluster.example.com \
  --namespace=golden-images
```

You can also import the file with CDI from an HTTP or S3 address. libguestfs fits adding packages, agents and files to a Linux image, CI pipelines on a schedule, and one-off tweaks. It does not fit a full OS install or Windows work beyond file injection.

## Method 4: Boot stateless VMs from a containerDisk

A `containerDisk` is a disk image inside a container image in a registry. The disk is pulled on every VM start and changes are lost at shutdown, so it fits stateless services, CI runners and test environments.

| Aspect | PVC-based golden image | containerDisk |
|---|---|---|
| Persistence | A cloned PVC keeps state across reboots | Reset on every boot |
| Storage | Cluster storage (CSI) | Pulled from the registry, held in memory or `emptyDir` |
| Distribution | CDI import or DataImportCron | A container registry (pull, tag, push) |
| Live migration | Supported | Supported, with the image cached on the node |

Package a qcow2 from any method with this Containerfile. The owner `107:107` is the `qemu` user that KubeVirt runs the VM process as.

```dockerfile
FROM scratch
ADD --chown=107:107 ubuntu-2404-golden.qcow2 /disk/
```

Build and push it with `podman build -t registry.example.com/golden/ubuntu-2404:latest .` and `podman push registry.example.com/golden/ubuntu-2404:latest`. [containerdisk-vm.yaml](#f-manifests-guides-templates-containerdisk-vm-yaml) boots a VM from the image and sets its hostname with cloud-init on each boot.

Windows images are 10 to 30 GB compressed. They work as containerDisks, but they pull slowly, need registry space and almost always need persistent state such as activation, domain join and profiles. Method 1 or 2 with PVC cloning fits Windows better. To update a containerDisk, push a new tag and restart the VM. Because the tag is in the VM manifest, the update goes through the same review as an application change.

## Method 5: Customise a Red Hat-provided template

OpenShift Virtualization ships pre-built templates for RHEL, CentOS, Fedora, Windows Server and Windows desktop. Each has CPU and memory defaults for the OS, VirtIO disk and network configuration, Hyper-V enlightenments for Windows, cloud-init or sysprep volume stubs, and a matching instancetype and preference.

List them:

```bash
oc get templates -n openshift | grep vm-template
oc get templates -n openshift -l template.kubevirt.io/type=base
oc get templates -n openshift -l os.template.kubevirt.io/win2k22=true
```

The templates in the `openshift` namespace are read-only. Export one, edit it and apply it in your own namespace:

```bash
oc get template ubuntu-server-medium -n openshift -o yaml > ubuntu-golden-template.yaml
```

[ubuntu-template.yaml](#f-manifests-guides-templates-ubuntu-template-yaml) is an edited Ubuntu template with parameters `NAME` and `DISK_SIZE`. [windows-template.yaml](#f-manifests-guides-templates-windows-template-yaml) is the Windows version, with a `SYSPREP_CONFIG` parameter for the ConfigMap that holds `unattend.xml`. Apply a template with `oc apply -f`, then make a VM from it:

```bash
oc process ubuntu-2404-golden -n golden-images \
  -p NAME=webserver-01 \
  -p DISK_SIZE=50Gi \
  | oc apply -f -
```

### Templates compared with instancetypes and preferences

| Mechanism | What it defines |
|---|---|
| Template (OpenShift Template) | A full VM spec with parameters: disk sources, volumes, cloud-init |
| Instancetype | CPU, memory and IO threads |
| Preference | Guest OS defaults: disk bus, NIC model, EFI or BIOS, machine type |

A template is an end-to-end blueprint. Instancetypes and preferences are building blocks that a template, or a standalone VM manifest, references. Because they are separate, you update compute sizing without touching the image, and OS defaults without touching the sizing.

## Steps every golden image needs

Whichever method you use, every golden image needs four things.

1. The QEMU guest agent is installed and enabled. It is the KubeVirt equivalent of VMware Tools.
2. The image is sealed: `cloud-init clean` and a truncated `/etc/machine-id` for Linux, `sysprep /generalize /oobe /shutdown` for Windows.
3. The image is registered as a DataSource, so VMs can clone it with `sourceRef`.
4. The image is tested. Boot a VM from it, check that the guest agent reports in, check that cloud-init or sysprep customisation works, then stop and discard the test VM.

## Next steps

- To build images as code, follow [Build a Linux image with Packer for OpenShift Virtualization](04-packer-image-builds.md).
- To run builds on a schedule in the cluster, follow [Automate golden image builds with OpenShift Pipelines](05-pipeline-image-builds.md).

## Where these come from

- [Ubuntu 22.04 cloud images](https://cloud-images.ubuntu.com/jammy/current/)
- [Ubuntu 24.04 cloud images](https://cloud-images.ubuntu.com/noble/current/)

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-manifests-guides-templates-ubuntu-cloud-image-datavolume-yaml"></a>
### `templates/ubuntu-cloud-image-datavolume.yaml`

Save as `templates/ubuntu-cloud-image-datavolume.yaml`. In the repository it is `manifests/guides/templates/ubuntu-cloud-image-datavolume.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: ubuntu-2404-golden
  namespace: golden-images
spec:
  source:
    http:
      url: "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
  storage:
    resources:
      requests:
        storage: 30Gi
```

<a id="f-manifests-guides-templates-ubuntu-build-vm-yaml"></a>
### `templates/ubuntu-build-vm.yaml`

Save as `templates/ubuntu-build-vm.yaml`. In the repository it is `manifests/guides/templates/ubuntu-build-vm.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: ubuntu-2404-build
  namespace: golden-images
spec:
  running: true
  instancetype:
    name: u1.medium
  preference:
    name: ubuntu
  dataVolumeTemplates:
    - metadata:
        name: ubuntu-2404-build-root
      spec:
        sourceRef:
          kind: DataSource
          name: ubuntu-2404-golden
        storage:
          resources:
            requests:
              storage: 30Gi
  template:
    spec:
      volumes:
        - dataVolume:
            name: ubuntu-2404-build-root
          name: rootdisk
        - cloudInitNoCloud:
            userData: |
              #cloud-config
              hostname: golden-build
              package_update: true
              packages:
                - qemu-guest-agent
                - openssh-server
              runcmd:
                - systemctl enable --now qemu-guest-agent
          name: cloudinit
```

<a id="f-manifests-guides-templates-ubuntu-datasource-yaml"></a>
### `templates/ubuntu-datasource.yaml`

Save as `templates/ubuntu-datasource.yaml`. In the repository it is `manifests/guides/templates/ubuntu-datasource.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataSource
metadata:
  name: ubuntu-2404-golden
  namespace: golden-images
spec:
  source:
    pvc:
      name: ubuntu-2404-build-root
      namespace: golden-images
```

<a id="f-manifests-guides-templates-ubuntu-dataimportcron-yaml"></a>
### `templates/ubuntu-dataimportcron.yaml`

Save as `templates/ubuntu-dataimportcron.yaml`. In the repository it is `manifests/guides/templates/ubuntu-dataimportcron.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataImportCron
metadata:
  name: ubuntu-2404-updates
  namespace: golden-images
spec:
  schedule: "0 4 * * 1"
  managedDataSource: ubuntu-2404-golden
  template:
    spec:
      source:
        http:
          url: "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
      storage:
        resources:
          requests:
            storage: 30Gi
```

<a id="f-manifests-guides-templates-windows-iso-datavolume-yaml"></a>
### `templates/windows-iso-datavolume.yaml`

Save as `templates/windows-iso-datavolume.yaml`. In the repository it is `manifests/guides/templates/windows-iso-datavolume.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: win2022-iso
  namespace: golden-images
spec:
  source:
    http:
      url: "https://your-repo.example.com/isos/windows-server-2022.iso"
  storage:
    resources:
      requests:
        storage: 6Gi
  contentType: archive
```

<a id="f-manifests-guides-templates-windows-blank-root-datavolume-yaml"></a>
### `templates/windows-blank-root-datavolume.yaml`

Save as `templates/windows-blank-root-datavolume.yaml`. In the repository it is `manifests/guides/templates/windows-blank-root-datavolume.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: win2022-golden-root
  namespace: golden-images
spec:
  source:
    blank: {}
  storage:
    resources:
      requests:
        storage: 60Gi
```

<a id="f-manifests-guides-templates-windows-build-vm-yaml"></a>
### `templates/windows-build-vm.yaml`

Save as `templates/windows-build-vm.yaml`. In the repository it is `manifests/guides/templates/windows-build-vm.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: win2022-build
  namespace: golden-images
spec:
  running: true
  template:
    spec:
      domain:
        cpu:
          cores: 4
        memory:
          guest: 8Gi
        devices:
          disks:
            - name: rootdisk
              disk:
                bus: virtio
            - name: iso
              cdrom:
                bus: sata
            - name: virtio-drivers
              cdrom:
                bus: sata
          interfaces:
            - name: default
              masquerade: {}
        features:
          hyperv:
            spinlocks:
              spinlocks: 8191
            relaxed: {}
            vapic: {}
      networks:
        - name: default
          pod: {}
      volumes:
        - name: rootdisk
          dataVolume:
            name: win2022-golden-root
        - name: iso
          dataVolume:
            name: win2022-iso
        - name: virtio-drivers
          containerDisk:
            image: registry.redhat.io/container-native-virtualization/virtio-win-rhel9:latest
```

<a id="f-manifests-guides-templates-ubuntu-iso-build-vm-yaml"></a>
### `templates/ubuntu-iso-build-vm.yaml`

Save as `templates/ubuntu-iso-build-vm.yaml`. In the repository it is `manifests/guides/templates/ubuntu-iso-build-vm.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: ubuntu-2404-build
  namespace: golden-images
spec:
  running: true
  template:
    spec:
      domain:
        cpu:
          cores: 2
        memory:
          guest: 4Gi
        devices:
          disks:
            - name: rootdisk
              disk:
                bus: virtio
            - name: iso
              cdrom:
                bus: sata
          interfaces:
            - name: default
              masquerade: {}
      networks:
        - name: default
          pod: {}
      volumes:
        - name: rootdisk
          dataVolume:
            name: ubuntu-2404-golden-root
        - name: iso
          dataVolume:
            name: ubuntu-2404-iso
```

<a id="f-manifests-guides-templates-ubuntu-autoinstall-cloud-init-yaml"></a>
### `templates/ubuntu-autoinstall-cloud-init.yaml`

Save as `templates/ubuntu-autoinstall-cloud-init.yaml`. In the repository it is `manifests/guides/templates/ubuntu-autoinstall-cloud-init.yaml`.

```yaml
- cloudInitNoCloud:
    userData: |
      #cloud-config
      autoinstall:
        version: 1
        locale: en_US.UTF-8
        keyboard:
          layout: us
        storage:
          layout:
            name: lvm
        identity:
          hostname: golden-build
          username: admin
          password: "<password-hash>"
        ssh:
          install-server: true
        packages:
          - qemu-guest-agent
        late-commands:
          - curtin in-target -- systemctl enable qemu-guest-agent
  name: cloudinit
```

<a id="f-manifests-guides-templates-containerdisk-vm-yaml"></a>
### `templates/containerdisk-vm.yaml`

Save as `templates/containerdisk-vm.yaml`. In the repository it is `manifests/guides/templates/containerdisk-vm.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: stateless-worker-01
  namespace: workloads
spec:
  running: true
  instancetype:
    name: u1.medium
  preference:
    name: ubuntu
  template:
    spec:
      volumes:
        - containerDisk:
            image: registry.example.com/golden/ubuntu-2404:latest
          name: rootdisk
        - cloudInitNoCloud:
            userData: |
              #cloud-config
              hostname: worker-01
              packages:
                - qemu-guest-agent
              runcmd:
                - systemctl enable --now qemu-guest-agent
          name: cloudinit
      domain:
        devices:
          disks:
            - name: rootdisk
              disk:
                bus: virtio
            - name: cloudinit
              disk:
                bus: virtio
```

<a id="f-manifests-guides-templates-ubuntu-template-yaml"></a>
### `templates/ubuntu-template.yaml`

Save as `templates/ubuntu-template.yaml`. In the repository it is `manifests/guides/templates/ubuntu-template.yaml`.

```yaml
apiVersion: template.openshift.io/v1
kind: Template
metadata:
  name: ubuntu-2404-golden
  namespace: golden-images
  labels:
    os.template.kubevirt.io/ubuntu: "true"
    workload.template.kubevirt.io/server: "true"
  annotations:
    description: "Ubuntu 24.04 golden image — org standard build"
objects:
  - apiVersion: kubevirt.io/v1
    kind: VirtualMachine
    metadata:
      name: "${NAME}"
    spec:
      running: false
      instancetype:
        name: u1.medium
      preference:
        name: ubuntu
      dataVolumeTemplates:
        - metadata:
            name: "${NAME}-root"
          spec:
            sourceRef:
              kind: DataSource
              name: ubuntu-2404-golden
              namespace: golden-images
            storage:
              resources:
                requests:
                  storage: "${DISK_SIZE}"
      template:
        spec:
          volumes:
            - dataVolume:
                name: "${NAME}-root"
              name: rootdisk
            - cloudInitNoCloud:
                userData: |
                  #cloud-config
                  hostname: ${NAME}
                  packages:
                    - qemu-guest-agent
                  runcmd:
                    - systemctl enable --now qemu-guest-agent
              name: cloudinit
parameters:
  - name: NAME
    description: VM name
    required: true
  - name: DISK_SIZE
    description: Root disk size
    value: "30Gi"
```

<a id="f-manifests-guides-templates-windows-template-yaml"></a>
### `templates/windows-template.yaml`

Save as `templates/windows-template.yaml`. In the repository it is `manifests/guides/templates/windows-template.yaml`.

```yaml
apiVersion: template.openshift.io/v1
kind: Template
metadata:
  name: win2022-golden
  namespace: golden-images
  labels:
    os.template.kubevirt.io/win2k22: "true"
    workload.template.kubevirt.io/server: "true"
  annotations:
    description: "Windows Server 2022 golden image — org standard build"
objects:
  - apiVersion: kubevirt.io/v1
    kind: VirtualMachine
    metadata:
      name: "${NAME}"
    spec:
      running: false
      instancetype:
        name: u1.large
      preference:
        name: windows.2k22
      dataVolumeTemplates:
        - metadata:
            name: "${NAME}-root"
          spec:
            sourceRef:
              kind: DataSource
              name: win2022-golden
              namespace: golden-images
            storage:
              resources:
                requests:
                  storage: "${DISK_SIZE}"
      template:
        spec:
          domain:
            features:
              hyperv:
                spinlocks:
                  spinlocks: 8191
                relaxed: {}
                vapic: {}
                synic: {}
                synictimer:
                  direct: {}
                frequencies: {}
                reenlightenment: {}
                tlbflush: {}
                ipi: {}
          volumes:
            - dataVolume:
                name: "${NAME}-root"
              name: rootdisk
            - sysprep:
                configMap:
                  name: "${SYSPREP_CONFIG}"
              name: sysprep
parameters:
  - name: NAME
    description: VM name
    required: true
  - name: DISK_SIZE
    description: Root disk size
    value: "60Gi"
  - name: SYSPREP_CONFIG
    description: ConfigMap containing unattend.xml for Windows customisation
    value: "win2022-default-sysprep"
```
