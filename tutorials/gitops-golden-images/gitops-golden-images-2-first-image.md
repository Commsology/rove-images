# Import a Fedora golden image with ArgoCD on ROKS

Add a Fedora 41 cloud image to the Git repository. ArgoCD syncs it, and CDI imports the disk into a PVC in the `vm-golden-images` namespace.

This is part 2 of 4 in the series "Manage golden images with GitOps". Time: 20 minutes. By the end of this tutorial you will have:

- a DataVolume `fedora41-base-v1` that imports the Fedora 41 cloud image, with the label `image-status: current`;
- an instance type `fedora-small` and a preference `fedora41-golden`;
- a bound 10 Gi PVC named `fedora41-base-v1` in `vm-golden-images`, all synced by ArgoCD from Git.

CDI downloads the qcow2 directly from the Fedora project servers, converts it to raw format and writes it to the PVC. ArgoCD manages the DataVolume, instance type and preference as one Kustomize component.

![A commit adds the fedora41 folder to the Git repository. ArgoCD syncs it, and in vm-golden-images creates the DataVolume fedora41-base-v1, which imports the Fedora qcow2 into a PVC, plus the instance type fedora-small and the preference fedora41-golden.](images/gitops-2-first-image.drawio.svg)

The diagram shows what this part adds. Callout 1 is the `images/fedora41` folder in Git (steps 1 to 5). Callout 2 is the DataVolume (step 2). Callout 3 is the instance type and the preference (steps 3 and 4). Callout 4 is the PVC that the import creates (step 6). The grey items are from part 1. The frames are the Git repository, the ROKS cluster, the openshift-gitops namespace and the vm-golden-images namespace. [Download the editable diagram](images/gitops-2-first-image.drawio.svg).

## Before you begin

- Part 1 is done: [Set up OpenShift GitOps for golden images on ROKS](gitops-golden-images.md). The ArgoCD application `golden-images` is `Synced` and `Healthy`.
- You can push to the Git repository from part 1.
- The nodes reach `download.fedoraproject.org`. The download is about 500 MB.

## Terms used in this tutorial

- **DataVolume:** a CDI resource that imports or clones a disk into a PVC.
- **CDI HTTP source:** a DataVolume source that makes the cluster download an image from a URL.
- **qcow2 and raw:** disk image formats. CDI converts qcow2 to raw on import.
- **VirtualMachineInstancetype:** a reusable definition of compute: CPU and memory.
- **VirtualMachinePreference:** a reusable definition of guest defaults: bus types, firmware and machine type.
- **Q35:** a QEMU machine type for modern virtual hardware.
- **EFI and Secure Boot:** firmware modes. Secure Boot starts only signed boot loaders.
- **Label and annotation:** key-value metadata on a Kubernetes object. Labels are used for selection.

## Step 1: Create the image directory

Add a folder `images/fedora41/` with four files. The layout after this step is:

```text
golden-images/
  base/ ...
  images/
    fedora41/
      datavolume.yaml
      instancetype.yaml
      preference.yaml
      kustomization.yaml
    kustomization.yaml
  kustomization.yaml
```

## Step 2: Add the DataVolume

The DataVolume tells CDI where to get the disk and where to put it. Create `golden-images/images/fedora41/datavolume.yaml`:

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: fedora41-base-v1
  namespace: vm-golden-images
  labels:
    os-family: linux
    image-status: current
  annotations:
    golden-image/os-version: "Fedora 41"
    golden-image/source: "CDI HTTP import"
    golden-image/sealed-by: "cloud-init"
spec:
  source:
    http:
      url: "https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-41-1.4.x86_64.qcow2"
  storage:
    storageClassName: ocs-storagecluster-ceph-rbd-virtualization
    resources:
      requests:
        storage: 10Gi
```

- `spec.source.http.url` is the Fedora cloud image.
- `spec.storage` asks for a 10 Gi PVC on the `ocs-storagecluster-ceph-rbd-virtualization` storage class.
- The label `image-status: current` marks the active version. Consumer workloads, and the version rotation in part 4, use it to find the active image.
- The three annotations record the OS version, the source and how the image is sealed. They are for people, not for selection.

When ArgoCD syncs the file, CDI schedules an import pod. The pod downloads the qcow2 from the Fedora CDN, converts it to raw block format and writes it to the PVC. The DataVolume moves through the phases `ImportScheduled`, `ImportInProgress` and `Succeeded`. The PVC is not usable until the phase is `Succeeded`.

## Step 3: Add the instance type

The instance type is a named compute profile that VMs refer to. Create `golden-images/images/fedora41/instancetype.yaml` as in [instancetype.yaml](#f-tutorials-gitops-golden-images-golden-images-images-fedora41-instancetype-yaml). It defines a `VirtualMachineInstancetype` named `fedora-small` with 2 virtual CPUs and 4 Gi of memory. Keeping it in `vm-golden-images` next to the image means Git versions the profile and the image together.

## Step 4: Add the preference

The preference holds the guest defaults for Fedora. Create `golden-images/images/fedora41/preference.yaml` as in [preference.yaml](#f-tutorials-gitops-golden-images-golden-images-images-fedora41-preference-yaml). It defines a `VirtualMachinePreference` named `fedora41-golden` with:

- `preferredDiskBus: virtio` and `preferredInterfaceModel: virtio`, so the disk and network card use VirtIO;
- `preferredNetworkInterfaceMultiQueue: true`, which turns on multi-queue networking;
- `preferredUseEfi: true`, which selects EFI firmware, and `preferredUseSecureBoot: false`, because the Fedora cloud image does not ship a signed shim by default;
- `preferredMachineType: q35` and `preferredCPUTopology: preferSockets`.

A VM that names `fedora41-golden` inherits these settings without listing them one by one.

## Step 5: Add the Kustomize files

Kustomize needs a file in each folder that lists what to build. Create `golden-images/images/fedora41/kustomization.yaml` as in [kustomization.yaml](#f-tutorials-gitops-golden-images-golden-images-images-fedora41-kustomization-yaml). It lists `datavolume.yaml`, `instancetype.yaml` and `preference.yaml`.

Then replace `golden-images/images/kustomization.yaml` so that it lists the new folder:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - fedora41
```

## Step 6: Commit, push and check the import

Stage and push the new files.

```bash
git add golden-images/images/
git commit -m "feat: add Fedora 41 golden image - v1 via CDI HTTP import"
git push origin main
```

ArgoCD polls Git every 3 minutes by default. Use a webhook for immediate detection. Watch the sync, the import and the PVC.

```bash
oc get application golden-images -n openshift-gitops
oc get dv -n vm-golden-images -w
oc get pvc -n vm-golden-images
```

The application shows `Synced` and `Healthy` after ArgoCD picks up the commit. The import takes 1 to 3 minutes, depending on network throughput to the Fedora CDN. The PVC list shows `fedora41-base-v1` with the status `Bound` and the capacity `10Gi`.

Confirm the phase:

```bash
oc get dv fedora41-base-v1 -n vm-golden-images -o jsonpath='{.status.phase}'
```

The output is `Succeeded`. The PVC `fedora41-base-v1` now holds a raw Fedora 41 cloud disk, and the label `image-status: current` marks it as the active version.

## Next steps

- Continue with [Clone a golden image into a consumer VM with ArgoCD](gitops-golden-images-3-consumer-vm.md).
- To remove the image, delete the `fedora41` folder from Git and push. ArgoCD prunes the resources. The clean-up in [Rotate golden image versions through Git with ArgoCD](gitops-golden-images-4-version-rotation.md) removes the whole series.

## Where these come from

- [Fedora Cloud Base image, release 41](https://download.fedoraproject.org/pub/fedora/linux/releases/41/Cloud/x86_64/images/)

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-tutorials-gitops-golden-images-golden-images-images-fedora41-instancetype-yaml"></a>
### `golden-images/images/fedora41/instancetype.yaml`

Save as `golden-images/images/fedora41/instancetype.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/images/fedora41/instancetype.yaml`.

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

<a id="f-tutorials-gitops-golden-images-golden-images-images-fedora41-preference-yaml"></a>
### `golden-images/images/fedora41/preference.yaml`

Save as `golden-images/images/fedora41/preference.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/images/fedora41/preference.yaml`.

```yaml
apiVersion: instancetype.kubevirt.io/v1beta1
kind: VirtualMachinePreference
metadata:
  name: fedora41-golden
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

<a id="f-tutorials-gitops-golden-images-golden-images-images-fedora41-kustomization-yaml"></a>
### `golden-images/images/fedora41/kustomization.yaml`

Save as `golden-images/images/fedora41/kustomization.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/images/fedora41/kustomization.yaml`.

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - datavolume.yaml
  - instancetype.yaml
  - preference.yaml
```
