# Understand golden images in OpenShift Virtualization

In OpenShift Virtualization a golden image is a disk that new VMs clone, in place of a vCenter template. This page names its parts and shows how a VM is made.

This page is part 1 of the golden image guides. It explains the design. The pages after it are procedures: [Import VMware templates with MTV in OpenShift Virtualization](02-mtv-template-migration.md), [Choose a template method in OpenShift Virtualization](03-creating-templates.md), [Build a Linux image with Packer for OpenShift Virtualization](04-packer-image-builds.md) and [Automate golden image builds with OpenShift Pipelines](05-pipeline-image-builds.md).

## What a golden image is

A golden image is a configured VM disk that is the baseline for new VMs. It has the operating system, the patches, the hardening and the agents (monitoring, backup, the guest agent) that your standard needs. New VMs start as a copy of it, so each one begins in the same state.

In VMware the golden image is a template in vCenter. You convert a configured VM to a template, then deploy new VMs from it with *Clone to Virtual Machine* or *Deploy from Template*. A customization specification sets the hostname, network and domain join at deploy time. A content library publishes a template to other vCenters.

In OpenShift Virtualization (KubeVirt) the same job is split across several Kubernetes resources. Each one does one part of what a vCenter template does.

![A golden image disk is imported once into a golden-images namespace, published as a data source, and cloned into the disk of each new VM in a workload namespace.](images/01-golden-images.drawio.svg)

The diagram shows the design. Callout 1 is the source of the disk image, which is a registry or an HTTP server. Callout 2 is the data volume that holds the golden disk in the golden-images namespace. Callout 3 is the data source that new VMs name when they want a copy. Callout 4 is the VM in a workload namespace, with its own cloned disk. Callout 5 is the instance type and preference that give the VM its size and hardware defaults. The frames are the image source, the OpenShift cluster, the golden-images namespace and a workload namespace. The cloned PVC is the disk that CDI creates for the VM. Bold labels are created on this page. [Download the editable diagram](images/01-golden-images.drawio.svg).

## Terms used in this page

- **Golden image:** a configured VM disk that new VMs clone.
- **KubeVirt:** the open source project that runs VMs on Kubernetes. OpenShift Virtualization is Red Hat's product built on it.
- **Containerized Data Importer (CDI):** the component that imports disk images into persistent volume claims and clones them.
- **DataVolume:** a CDI resource that imports or clones a disk into a persistent volume claim.
- **Persistent volume claim (PVC):** a request for storage. The golden disk is stored in one.
- **DataSource:** a CDI resource that is a stable name for a disk. A VM names the data source, not a particular volume.
- **DataImportCron:** a CDI resource that imports an image on a schedule and keeps a data source pointing at the newest import.
- **VirtualMachineInstancetype:** a reusable definition of compute: virtual CPUs, memory and IO threads.
- **VirtualMachinePreference:** a reusable definition of guest operating system defaults: disk bus, network card model, EFI or BIOS, machine type.
- **cloud-init:** the guest tool that applies first-boot settings on Linux, such as the hostname and SSH keys.
- **sysprep:** the Windows tool that removes machine-specific data so that an image can be cloned.
- **QEMU guest agent (qemu-ga):** the in-guest service that reports to KubeVirt and runs graceful shutdown and filesystem freeze. It is the closest equivalent of VMware Tools.

## How VMware terms map to OpenShift Virtualization

This is an approximate mapping for orientation. The items are not identical.

| VMware | OpenShift Virtualization | What it does |
|---|---|---|
| VM template | VirtualMachine manifest and a boot source | A YAML definition of the VM, paired with a golden disk |
| Template disk (VMDK) | PVC created by a DataVolume | The disk image, stored on any CSI storage class |
| Content library | DataSource and DataImportCron | A stable name for the newest image, updated on a schedule |
| Customization specification | cloud-init or sysprep in the VM manifest | First-boot settings |
| Linked clone | CDI clone (smart clone) | A storage-level copy of the source PVC |
| VM hardware version | Instancetype and preference | Reusable sizing and hardware defaults |
| VMware Tools | QEMU guest agent | Graceful shutdown, filesystem freeze, guest information |

## How a VM is made from a golden image

Five resources take part. The numbers match the callouts in the diagram.

1. **Source.** CDI imports a golden disk from a registry image (`containerDisk` or CDI registry import), from an HTTP or S3 address that serves a qcow2 or raw file, or from an existing PVC. The data volume [datavolume-http.yaml](#f-manifests-guides-golden-images-datavolume-http-yaml) imports a qcow2 over HTTP into a 30 GiB PVC.
2. **Golden disk.** The DataVolume writes the disk into a PVC. The PVC is usable when the DataVolume phase is `Succeeded`.
3. **DataSource.** A DataSource gives the disk a stable name. A DataImportCron keeps it current: on its schedule it imports the newest image and moves the data source to it. [dataimportcron.yaml](#f-manifests-guides-golden-images-dataimportcron-yaml) runs at 04:00 every Monday (`0 4 * * 1`).
4. **VM.** A VM lists the data source under `dataVolumeTemplates` with `sourceRef`. CDI clones the golden PVC into a new PVC for that VM. When the storage class supports smart (CSI) cloning, the clone is near-instant. [virtualmachine-from-golden-image.yaml](#f-manifests-guides-golden-images-virtualmachine-from-golden-image-yaml) is a complete example.
5. **Size and defaults.** The VM names an instance type for compute and a preference for guest defaults. Both are cluster-scoped and reusable, so you change sizing without touching the image.

Guest customisation is part of the VM manifest. The example sets the hostname and an SSH key with a `cloudInitNoCloud` volume. Windows uses a `sysprep` volume instead.

## What stays the same and what changes

| Area | VMware | OpenShift Virtualization |
|---|---|---|
| Definition format | Stored in the vCenter database, edited in the UI | Declarative YAML, stored in etcd or Git |
| Image storage | VMDK on a datastore | PVC on any CSI storage class |
| Image distribution | Content library subscription | DataImportCron with a registry or HTTP source |
| Lifecycle | Convert the template to a VM, patch, re-seal, convert back | Build the image in a pipeline, publish it, and the DataImportCron picks it up |
| Customisation | Customization specification | cloud-init or sysprep in the VM manifest |
| Compute sizing | Hardware settings per template | Instance types, separate from the image |
| Git workflows | Limited | VM definitions are YAML, so they go through version control and review |

These parts of the work are the same on both platforms: you keep one curated base image for each operating system, you apply guest customisation at first boot, you clone instead of installing from scratch, and patching cadence and image hygiene matter equally.

## Why every golden image needs the QEMU guest agent

Without the guest agent, OpenShift Virtualization loses three things. Graceful shutdown falls back to ACPI power-off. Snapshots are crash-consistent only, because the filesystem is not frozen. `virtctl guestosinfo` returns nothing.

On RHEL and CentOS, install it with `dnf install qemu-guest-agent` and enable it with `systemctl enable qemu-guest-agent`. On Windows, the VirtIO guest tools MSI includes the QEMU guest agent service.

## Next steps

- To bring an existing VMware template across, follow [Import VMware templates with MTV in OpenShift Virtualization](02-mtv-template-migration.md).
- To create a new template, read [Choose a template method in OpenShift Virtualization](03-creating-templates.md).

## Where these come from

This page draws on the example manifests printed in [Files used in this page](#files-used-in-this-page). It cites no vendor URL.

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-manifests-guides-golden-images-datavolume-http-yaml"></a>
### `golden-images/datavolume-http.yaml`

Save as `golden-images/datavolume-http.yaml`. In the repository it is `manifests/guides/golden-images/datavolume-http.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: rhel9-golden
spec:
  source:
    http:
      url: "https://image-repo.example.com/rhel9-base.qcow2"
  storage:
    resources:
      requests:
        storage: 30Gi
```

<a id="f-manifests-guides-golden-images-dataimportcron-yaml"></a>
### `golden-images/dataimportcron.yaml`

Save as `golden-images/dataimportcron.yaml`. In the repository it is `manifests/guides/golden-images/dataimportcron.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataImportCron
metadata:
  name: rhel9-updates
spec:
  schedule: "0 4 * * 1"          # weekly Monday 04:00
  managedDataSource: rhel9-golden
  template:
    spec:
      source:
        registry:
          url: "docker://registry.example.com/golden/rhel9:latest"
      storage:
        resources:
          requests:
            storage: 30Gi
```

<a id="f-manifests-guides-golden-images-virtualmachine-from-golden-image-yaml"></a>
### `golden-images/virtualmachine-from-golden-image.yaml`

Save as `golden-images/virtualmachine-from-golden-image.yaml`. In the repository it is `manifests/guides/golden-images/virtualmachine-from-golden-image.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: webserver-01
spec:
  instancetype:
    name: u1.medium
  preference:
    name: rhel.9
  dataVolumeTemplates:
    - metadata:
        name: webserver-01-root
      spec:
        sourceRef:
          kind: DataSource
          name: rhel9-golden
        storage:
          resources:
            requests:
              storage: 30Gi
  template:
    spec:
      volumes:
        - dataVolume:
            name: webserver-01-root
          name: rootdisk
        - cloudInitNoCloud:
            userData: |
              #cloud-config
              hostname: webserver-01
              ssh_authorized_keys:
                - ssh-rsa AAAA...
          name: cloudinit
```
