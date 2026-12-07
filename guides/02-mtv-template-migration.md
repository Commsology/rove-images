# Import VMware templates with MTV in OpenShift Virtualization

Use the Migration Toolkit for Virtualization (MTV) to import patched, approved vCenter templates into OpenShift Virtualization as disks that new VMs can clone.

By the end of this tutorial you will have:

- a provider that connects MTV to your vCenter;
- network and storage mappings from vSphere to OpenShift;
- a migration plan that imports two templates, and the migration that runs it;
- a `DataSource` that new VMs can clone from.

You can import templates instead of rebuilding them. MTV treats a template as a source object, the same as a VM, and writes each of its disks to a persistent volume claim (PVC).

![MTV reads a vCenter template through a provider, converts its disks with virt-v2v, and creates a VirtualMachine and PVCs in the golden-images namespace. A DataSource points at the root PVC.](images/02-mtv-template-migration.drawio.svg)

The diagram shows the result. Callout 1 is the provider and secret that hold the vCenter address and credentials (step 1). Callout 2 is the network and storage maps (step 2). Callout 3 is the plan (step 3). Callout 4 is the migration, which transfers the disks and runs `virt-v2v` (steps 4 and 5). Callout 5 is the VM and PVCs that MTV creates in the `golden-images` namespace. Callout 6 is the data source that makes the root PVC a boot source (step 6). The frames are the VMware vCenter, the OpenShift cluster, the openshift-mtv namespace and the golden-images namespace. Bold labels are created on this page. [Download the editable diagram](images/02-mtv-template-migration.drawio.svg).

## Before you begin

- Read [Understand golden images in OpenShift Virtualization](01-golden-images.md) for the parts that a boot source needs.
- The MTV operator is installed from OperatorHub (`mtv-operator`).
- You have a vCenter account with read access to the templates and their datastores.
- The OpenShift nodes reach the vCenter API and the ESXi hosts on port 443 and the NBD and VDDK ports.
- A VDDK image (the VMware Virtual Disk Development Kit, packaged as a container image) is referenced in the MTV configuration. It speeds up disk transfer, and Windows disk conversion without it is significantly slower.
- A CSI-backed storage class exists. It supports `ReadWriteMany` or `ReadWriteOnce`, depending on whether you need live migration.
- You are signed in with `oc` and the `golden-images` namespace exists.

## Terms used in this tutorial

- **MTV (Migration Toolkit for Virtualization):** a Red Hat operator that migrates VMs from VMware, and other platforms, into OpenShift Virtualization. It converts disks, maps networks and storage, and adapts the guest.
- **virt-v2v:** the tool MTV uses to convert disks and adapt the guest operating system.
- **Provider:** the MTV resource that describes the source vCenter.
- **MoRef ID:** the vCenter identifier of an object, such as `vm-1001`.
- **VDDK:** the VMware Virtual Disk Development Kit, used to read disks from vCenter.
- **PVC:** a persistent volume claim, the Kubernetes request for storage.
- **DataSource:** a CDI resource that gives a disk a stable name. VMs clone from it.
- **qemu-ga:** the QEMU guest agent, the in-guest service that reports to KubeVirt.

## Step 1: Create a provider

The provider tells MTV where the vCenter is and which secret holds its credentials. MTV connects to the vCenter API and inventories its VMs, templates, networks and datastores.

```yaml
apiVersion: forklift.konveyor.io/v1beta1
kind: Provider
metadata:
  name: vcenter-prod
  namespace: openshift-mtv
spec:
  type: vsphere
  url: "https://vcenter.example.com/sdk"
  secret:
    name: vcenter-prod-creds
    namespace: openshift-mtv
---
apiVersion: v1
kind: Secret
metadata:
  name: vcenter-prod-creds
  namespace: openshift-mtv
type: Opaque
stringData:
  user: "svc-mtv@vsphere.local"
  password: "<password>"
  thumbprint: "<vcenter-certificate-thumbprint>"
```

- `spec.type: vsphere` selects the VMware source type.
- `spec.url` is the vCenter SDK address.
- `user` is the account with read access, `password` is its password and `thumbprint` is the SHA-1 thumbprint of the vCenter certificate. Replace the angle-bracket placeholders.

Save the manifest as `provider.yaml` and apply it with `oc apply -f provider.yaml`. After a short wait, templates appear alongside VMs in the MTV console.

## Step 2: Create the network and storage mappings

The mappings translate vSphere objects to OpenShift objects. They are reusable across migrations.

```yaml
apiVersion: forklift.konveyor.io/v1beta1
kind: NetworkMap
metadata:
  name: vmware-to-ocp
  namespace: openshift-mtv
spec:
  provider:
    source:
      name: vcenter-prod
      namespace: openshift-mtv
    destination:
      name: host
      namespace: openshift-mtv
  map:
    - source:
        id: dvportgroup-123
      destination:
        type: pod
---
apiVersion: forklift.konveyor.io/v1beta1
kind: StorageMap
metadata:
  name: vmware-to-ocp
  namespace: openshift-mtv
spec:
  provider:
    source:
      name: vcenter-prod
      namespace: openshift-mtv
    destination:
      name: host
      namespace: openshift-mtv
  map:
    - source:
        id: datastore-456
      destination:
        storageClass: ocs-storagecluster-ceph-rbd
```

- `source.id` in the network map is the vSphere network ID, `dvportgroup-123` here. `destination.type: pod` sends the VM to the pod network. Use `multus` for a secondary network.
- `source.id` in the storage map is the vSphere datastore ID, `datastore-456` here. `destination.storageClass` is the OpenShift storage class that receives the disks.
- `destination.name: host` means the cluster that MTV runs on.

Replace the IDs with your own, and apply both objects with `oc apply -f`.

## Step 3: Create a migration plan

A plan lists what to migrate and which mappings to use. For templates, the workflow is the same as for VMs.

```yaml
apiVersion: forklift.konveyor.io/v1beta1
kind: Plan
metadata:
  name: import-golden-images
  namespace: openshift-mtv
spec:
  provider:
    source:
      name: vcenter-prod
      namespace: openshift-mtv
    destination:
      name: host
      namespace: openshift-mtv
  map:
    network:
      name: vmware-to-ocp
      namespace: openshift-mtv
    storage:
      name: vmware-to-ocp
      namespace: openshift-mtv
  targetNamespace: golden-images
  vms:
    - id: vm-1001
      name: rhel9-golden
    - id: vm-1002
      name: win2022-golden
```

- `targetNamespace` is where the VMs and PVCs are created.
- Each entry under `vms` gives the MoRef ID of a template and its name. Find the IDs in the MTV inventory (console or API), or with `govc` or PowerCLI against the vCenter.

Apply the plan with `oc apply -f`.

## Step 4: Run the migration

A migration object starts the plan.

```yaml
apiVersion: forklift.konveyor.io/v1beta1
kind: Migration
metadata:
  name: import-golden-images-run1
  namespace: openshift-mtv
spec:
  plan:
    name: import-golden-images
    namespace: openshift-mtv
```

You can also select **Start** on the plan under **Virtualization > Migrations** in the OpenShift console. MTV then does four things. It snapshots the template disks in vCenter and leaves the source templates untouched. It streams the disk data through VDDK. It runs `virt-v2v` to convert the guest. It creates a `VirtualMachine` object with attached PVCs in the target namespace.

## Step 5: Watch the migration

List the migrations and plans, and look at the status of each VM.

```bash
oc get migrations -n openshift-mtv
oc get plans -n openshift-mtv -o yaml
oc get vmimports -n golden-images
```

The OpenShift console also shows a step-by-step progress view for each VM under the plan. Check that the target `VirtualMachine` exists in `golden-images` and that its PVCs are bound. A VM phase of `Completed` is not enough on its own, because a VM phase read `Completed` while the conversion pod was in `Error`.

## Step 6: Make the migrated disk a boot source

MTV creates a `VirtualMachine` with attached PVCs. To clone it, give the root PVC a `DataSource`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataSource
metadata:
  name: rhel9-golden
  namespace: golden-images
spec:
  source:
    pvc:
      name: rhel9-golden-root
      namespace: golden-images
```

`spec.source.pvc` names the PVC that MTV created. New VMs can now name this data source in `sourceRef` under `dataVolumeTemplates`, as in [Understand golden images in OpenShift Virtualization](01-golden-images.md).

If the migrated VM booted with leftover VMware identity such as the hostname or SSH keys, seal it first as step 7 describes.

## Step 7: Install the guest agent and seal the image

`virt-v2v` removes VMware Tools. It does not install the QEMU guest agent. Without the agent, graceful shutdown falls back to ACPI power-off, snapshots are crash-consistent only, and `virtctl guestosinfo` returns nothing. Boot the migrated VM, install the agent, check it runs, seal the guest and stop the VM. Every VM cloned from the image then has a working agent.

On RHEL, CentOS or Fedora:

```bash
dnf install -y qemu-guest-agent
systemctl enable --now qemu-guest-agent
```

On Debian or Ubuntu:

```bash
apt-get install -y qemu-guest-agent
systemctl enable --now qemu-guest-agent
```

On Windows, install the [Red Hat VirtIO guest tools MSI](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/). It includes the `QEMU Guest Agent` Windows service with the VirtIO drivers.

Then run your sealing process: `virt-sysprep`, `cloud-init clean` or `sysprep.exe`. For Windows, run sysprep again before you use the image, to clear the SID and activation state carried over from vCenter. Stop the VM, and use its root PVC as the data source from step 6.

To install the agent at first boot instead of in the image, add this to the VM's cloud-init data:

```yaml
cloudInitNoCloud:
  userData: |
    #cloud-config
    packages:
      - qemu-guest-agent
    runcmd:
      - systemctl enable --now qemu-guest-agent
```

## What MTV does to the guest

- `virt-v2v` installs VirtIO drivers and replaces the VMware PVSCSI and VMXNET3 drivers with VirtIO block and network drivers. For Windows, MTV injects the Red Hat VirtIO driver ISO. This covers Windows Server 2016 and later and Windows 10 and later.
- It removes VMware Tools.
- It adjusts the bootloader (GRUB or BCD) so the guest boots from a VirtIO disk.
- It updates references such as `/etc/fstab` and network configuration files to the new device names.

MTV migrates every disk on the template, and each becomes its own PVC. The `VirtualMachine` references all of them.

MTV does not migrate vCenter template metadata (notes, custom attributes, tags) or snapshots. It does not create an OpenShift VM template. Steps 6 and 7 do that wiring.

For many templates in one plan, group them by operating system family for consistent post-migration handling, run plans one after another if storage bandwidth is limited, and use `cutover` scheduling to move large disks off-peak.

## Next steps

- Another way to move a disk into the cluster is `virtctl image-upload`. For example:

  ```bash
  virtctl image-upload dv rhel9-golden-registry \
    --size=30Gi \
    --storage-class=ocs-storagecluster-ceph-rbd \
    --uploadproxy-url=https://cdi-uploadproxy-openshift-cnv.apps.cluster.example.com \
    --image-path=/exported/rhel9-golden.qcow2
  ```

- Delete the `import-golden-images` plan and its migration when the import is finished.
- To create new templates instead of importing them, go to [Choose a template method in OpenShift Virtualization](03-creating-templates.md).

## Where these come from

- [Red Hat VirtIO guest tools download](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/)
