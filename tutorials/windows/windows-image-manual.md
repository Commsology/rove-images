# Create a Windows image by hand on OpenShift Virtualization

Install Windows Server 2022 in a VM on a ROKS cluster, seal it with Sysprep and publish it to the catalog as a golden image that any team member can clone.

Time: 90 minutes, most of it the Windows install. By the end of this tutorial you will have:

- a Windows Server 2022 install ISO and a VirtIO driver ISO uploaded to the cluster as DataVolumes;
- a sealed 60 GB Windows root disk;
- the DataVolume `win2k22` in the `openshift-virtualization-os-images` namespace, with a default instance type and preference;
- a test VM that booted from the image.

This is the manual procedure. [Build a BIOS Windows golden image with Tekton pipelines](windows-image-pipeline.md) automates the same steps.

![In the windows-image-build namespace, the install ISO and the VirtIO ISO are DataVolumes attached to the installer VM, which installs Windows onto the blank 60 GB DataVolume windows-root-disk. After Sysprep, the disk is cloned into the DataVolume win2k22 in openshift-virtualization-os-images, where the catalog finds it.](images/windows-image-manual.drawio.svg)

The diagram shows the result. Callout 1 is the DataVolumes windows-server-2022-iso and virtio-win-iso (steps 2 and 3). Callout 2 is the windows-installer VM and its root disk (steps 4 and 5). Callout 3 is the sealed disk windows-root-disk after Sysprep (step 6). Callout 4 is the golden image DataVolume in the catalog namespace (steps 7 and 8). Callout 5 is the test VM windows-test-vm (step 9). The frames are the OpenShift cluster, the windows-image-build namespace and the openshift-virtualization-os-images namespace. Bold labels are created on this page. [Download the editable diagram](images/windows-image-manual.drawio.svg).

## Before you begin

- You have a ROKS cluster with OpenShift Virtualization enabled, and `oc` signed in to it.
- `virtctl` is installed. Download it from the cluster's console, or see the [OpenShift documentation for installing virtctl](https://docs.openshift.com/container-platform/latest/virt/install/virt-installing-virtctl.html). Find the download with `oc get ConsoleCLIDownload virtctl-clidownloads-kubevirt-hyperconverged -o yaml`.
- You have a [Windows Server 2022 evaluation ISO](https://www.microsoft.com/en-us/evalcenter/evaluate-windows-server-2022) and the [VirtIO drivers ISO](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso).
- A VNC client is available, or you use `virtctl vnc`, which opens one.
- The storage class `ocs-storagecluster-ceph-rbd-virtualization` exists. Run `oc get storageclass` to list yours, and replace the name in the commands if it differs.

Check the tools and the operator:

```bash
oc version
virtctl version
oc whoami
oc get csv -n openshift-cnv | grep kubevirt
```

The last command lists a ClusterServiceVersion with the phase `Succeeded`.

## Terms used in this tutorial

- **Golden image:** a configured disk that new VMs clone.
- **DataVolume:** a CDI resource that imports, uploads or clones a disk into a PVC.
- **VirtIO drivers:** the drivers that Windows needs for KubeVirt's virtual disk and network devices. They come on the `virtio-win` ISO.
- **QEMU guest agent:** the in-guest service that reports to KubeVirt.
- **Sysprep:** the Windows tool that removes machine-specific data such as the host name, the SID and activation, so that the image can be cloned.
- **OOBE:** the Windows out-of-box experience, the first-boot setup that runs on a sysprepped image.
- **Catalog namespace:** `openshift-virtualization-os-images`, where the Virtualization catalog looks for boot sources.
- **SSP operator:** the operator that manages the data sources in the catalog namespace.
- **Instance type and preference:** reusable definitions of compute size (`u1.2xlarge`) and of OS defaults (`windows.2k22`).

## Step 1: Create a working namespace

All build resources live in one namespace, so you can delete them together at the end.

```bash
oc new-project windows-image-build
```

## Step 2: Upload the Windows ISO

Set up TLS trust for the upload before the first upload. `virtctl` checks the certificate of the CDI upload proxy route, which the cluster's ingress certificate authority signs. Find the route host, save the authority's certificate bundle and point `virtctl` at it:

```bash
oc get route cdi-uploadproxy -n openshift-cnv -o jsonpath='{.spec.host}'
oc get configmap default-ingress-cert -n openshift-config-managed \
  -o jsonpath='{.data.ca-bundle\.crt}' > ca-bundle.crt
export SSL_CERT_FILE="$PWD/ca-bundle.crt"
```

Use the host from the first command as `<upload-proxy-host>` in the upload commands that follow. On Linux, `SSL_CERT_FILE` tells `virtctl` which authority to trust. On macOS, Go ignores that variable, so add `ca-bundle.crt` to the system keychain as a trusted certificate instead. If your route uses another certificate, save the authority that signed it as `ca-bundle.crt`.

Upload the install ISO as a DataVolume. The VM sees it as a virtual CD-ROM.

```bash
virtctl image-upload dv windows-server-2022-iso \
  --size=7Gi \
  --image-path=./windows-server-2022.iso \
  --namespace=windows-image-build \
  --storage-class=ocs-storagecluster-ceph-rbd-virtualization \
  --access-mode=ReadWriteMany \
  --uploadproxy-url=https://<upload-proxy-host>
```

`--size` is the PVC size, `--access-mode=ReadWriteMany` lets more than one node use the PVC, and `--uploadproxy-url` is the upload proxy route. `virtctl` verifies the route's certificate. Watch the upload:

```bash
oc get dv windows-server-2022-iso -n windows-image-build -w
```

The status reaches `Succeeded`.

## Step 3: Upload the VirtIO drivers ISO

Windows has no drivers for KubeVirt's virtual hardware, so the installer VM needs the VirtIO ISO attached.

```bash
virtctl image-upload dv virtio-win-iso \
  --size=2Gi \
  --image-path=./virtio-win.iso \
  --namespace=windows-image-build \
  --storage-class=ocs-storagecluster-ceph-rbd-virtualization \
  --access-mode=ReadWriteMany \
  --uploadproxy-url=https://<upload-proxy-host>
oc get dv virtio-win-iso -n windows-image-build
```

The second command shows the DataVolume as `Succeeded` when the upload is done.

## Step 4: Create the installer VM

Apply [windows-installer-vm.yaml](#f-manifests-windows-manual-windows-installer-vm-yaml). These fields matter:

- `cpu.cores: 4` and `resources.requests.memory: 8Gi` size the VM.
- `clock` and `features.hyperv` (spinlocks `8191`, `vapic`, `relaxed`) are the Hyper-V enlightenments that make Windows run well on KVM.
- The disks are the VirtIO `rootdisk`, the Windows ISO as a SATA CD-ROM with `bootOrder: 1`, and the VirtIO drivers as a second SATA CD-ROM. The root disk has `bootOrder: 2`, so the VM boots the installer first.
- `dataVolumeTemplates` creates the blank 60 Gi root disk `windows-root-disk`, with `accessModes: ReadWriteMany`.
- `running: true` starts the VM when you apply the file.

```bash
oc apply -f windows-installer-vm.yaml
oc get vm windows-installer -n windows-image-build -w
```

Wait until the `READY` column shows `True`.

## Step 5: Install Windows

Open the VM's graphical console. It shows the Windows installer booting from the ISO.

```bash
virtctl vnc windows-installer -n windows-image-build
```

In the installer:

1. Select your language and keyboard layout, then select **Install now**.
2. Choose **Windows Server 2022 Standard (Desktop Experience)**.
3. Accept the license terms.
4. Choose **Custom: Install Windows only (advanced)**.

No disks are listed at this point, because Windows has no VirtIO storage driver yet. Load it:

1. Select **Load driver**, then **Browse**.
2. Open the second CD-ROM drive, the VirtIO ISO.
3. Go to `viostor\2k22\amd64` (`2k19` for Server 2019).
4. Select the driver and select **Next**.
5. The 60 GB disk now appears. Select it and select **Next**.

The install takes 10 to 20 minutes, and the VM restarts several times. When the desktop appears:

1. Open Device Manager and look for devices with a yellow triangle, which have no driver.
2. Open the VirtIO CD-ROM in File Explorer. Run `virtio-win-gt-x64.msi` to install the guest drivers, then run the `virtio-win-guest-tools` installer to get the QEMU guest agent.
3. Open a browser, or run `ipconfig` in PowerShell, to check network connectivity.
4. Open **Settings > Windows Update**, install all updates and restart as needed.

## Step 6: Prepare the image with Sysprep

Sysprep removes machine-specific data so that clones are safe. Open PowerShell as administrator in the VM and run:

```powershell
Remove-Item -Path "$env:TEMP\*" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "C:\Windows\Temp\*" -Recurse -Force -ErrorAction SilentlyContinue
wevtutil el | ForEach-Object { wevtutil cl $_ }
C:\Windows\System32\Sysprep\sysprep.exe /generalize /oobe /shutdown /mode:vm
```

The first two commands delete temporary files to reduce the image size. The third clears the event logs. The fourth runs Sysprep: `/generalize` removes machine data, `/oobe` makes the next boot run the out-of-box setup, `/shutdown` powers the VM off when Sysprep finishes and `/mode:vm` skips hardware detection for a VM.

Do not boot the VM again after Sysprep. The next boot triggers the out-of-box setup, which uses up the sealed state. Because the installer VM uses `running: true`, KubeVirt restarts a VM that powers itself off. Stop the VM object as soon as Sysprep ends:

```bash
oc get vmi -n windows-image-build
virtctl stop windows-installer -n windows-image-build
```

The first command lists no VirtualMachineInstance, or a stopped one, once the VM is off.

## Step 7: Clone the disk to the catalog namespace

The catalog looks for boot sources in `openshift-virtualization-os-images`. Apply [golden-image-dv.yaml](#f-manifests-windows-manual-golden-image-dv-yaml). It creates the DataVolume `win2k22` by cloning `windows-root-disk` from `windows-image-build` into a 60 Gi PVC on `ocs-storagecluster-ceph-rbd-virtualization`. It has two labels:

| Label | What it does |
|---|---|
| `instancetype.kubevirt.io/default-instancetype` | Sets the default VM size (CPU and memory) when a VM is created from this image. The file uses `u1.2xlarge`. |
| `instancetype.kubevirt.io/default-preference` | Tells the catalog which OS settings to apply (clock, drivers, firmware). The file uses `windows.2k22`. |

```bash
oc apply -f golden-image-dv.yaml
oc get dv win2k22 -n openshift-virtualization-os-images -w
```

The clone takes several minutes, depending on the disk size. Wait for `Succeeded`. To list the instance types and preferences that your cluster has:

```bash
oc get virtualmachineclusterinstancetypes
oc get virtualmachineclusterpreferences
```

## Step 8: Check that the image appears in the catalog

Check from the command line, then from the console.

```bash
oc get datavolumes -n openshift-virtualization-os-images | grep windows
```

The list shows `win2k22` with the status `Succeeded`. This page creates only the DataVolume. The pipeline tutorials also create a DataSource of the same name. Check whether your cluster has one:

```bash
oc get datasource win2k22 -n openshift-virtualization-os-images
```

If the command finds no DataSource, the catalog tile cannot clone the image. Create a DataSource named `win2k22` that points at the DataVolume, as the `clone-to-catalog` task in [Build a BIOS Windows golden image with Tekton pipelines](windows-image-pipeline.md) does. In the OpenShift console, open **Virtualization > Catalog**. A **Windows Server 2022** tile appears. Select it to check that the VM creation wizard starts.

## Step 9: Test the image

Create a VM from the catalog image to check it.

```bash
virtctl create vm \
  --name=windows-test-vm \
  --instancetype=u1.2xlarge \
  --preference=windows.2k22 \
  --volume-clone-pvc=src:openshift-virtualization-os-images/win2k22 \
  --namespace=windows-image-build | oc apply -f -
virtctl vnc windows-test-vm -n windows-image-build
```

The first command prints a VM definition and `oc apply` creates it. If the golden image includes cloudbase-init, the VNC window shows the Windows lock screen, because cloudbase-init handles first-boot setup. The pipeline tutorials, such as [Build a BIOS Windows golden image with Tekton pipelines](windows-image-pipeline.md), install cloudbase-init. The steps on this page do not install cloudbase-init, so look at what the console shows. Then delete the test VM:

```bash
oc delete vm windows-test-vm -n windows-image-build
```

## Clean up the build namespace

Delete the build namespace to free its storage.

```bash
oc delete project windows-image-build
```

This removes the installer VM, the uploaded ISOs and the source root disk. The golden image in `openshift-virtualization-os-images` is not affected.

## Next steps

- If a step fails, see [Troubleshoot Windows golden image builds on ROKS](windows-image-troubleshooting.md).
- To automate this build, follow [Build a BIOS Windows golden image with Tekton pipelines](windows-image-pipeline.md), or the UEFI version in [Build a UEFI Windows golden image with Tekton pipelines](windows-image-pipeline-uefi.md).

## Quick reference

| What | Command |
|---|---|
| List storage classes | `oc get storageclass` |
| List instance types | `oc get virtualmachineclusterinstancetypes` |
| List OS preferences | `oc get virtualmachineclusterpreferences` |
| List catalog images | `oc get dv -n openshift-virtualization-os-images` |
| Connect to a VM console | `virtctl vnc <vm-name> -n <namespace>` |
| Start or stop a VM | `virtctl start <vm-name> -n <namespace>` or `virtctl stop <vm-name> -n <namespace>` |
| Check a DataVolume | `oc get dv <name> -n <namespace> -w` |

## Where these come from

- [Windows Server 2022 evaluation](https://www.microsoft.com/en-us/evalcenter/evaluate-windows-server-2022)
- [VirtIO drivers ISO](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso)
- [OpenShift documentation: installing virtctl](https://docs.openshift.com/container-platform/latest/virt/install/virt-installing-virtctl.html)

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-manifests-windows-manual-windows-installer-vm-yaml"></a>
### `manual/windows-installer-vm.yaml`

Save as `manual/windows-installer-vm.yaml`. In the repository it is `manifests/windows/manual/windows-installer-vm.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: windows-installer
  namespace: windows-image-build
spec:
  running: true
  template:
    metadata:
      labels:
        kubevirt.io/vm: windows-installer
    spec:
      domain:
        cpu:
          cores: 4
        resources:
          requests:
            memory: 8Gi
        clock:
          utc: {}
          timer:
            hpet:
              present: false
            hyperv: {}
            pit:
              tickPolicy: delay
            rtc:
              tickPolicy: catchup
        features:
          acpi: {}
          apic: {}
          hyperv:
            spinlocks:
              spinlocks: 8191
            vapic: {}
            relaxed: {}
        devices:
          disks:
            - name: rootdisk
              disk:
                bus: virtio
              bootOrder: 2
            - name: windows-iso
              cdrom:
                bus: sata
              bootOrder: 1
            - name: virtio-drivers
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
            name: windows-root-disk
        - name: windows-iso
          dataVolume:
            name: windows-server-2022-iso
        - name: virtio-drivers
          dataVolume:
            name: virtio-win-iso
  dataVolumeTemplates:
    - metadata:
        name: windows-root-disk
      spec:
        storage:
          storageClassName: ocs-storagecluster-ceph-rbd-virtualization
          accessModes:
            - ReadWriteMany
          resources:
            requests:
              storage: 60Gi
        source:
          blank: {}
```

<a id="f-manifests-windows-manual-golden-image-dv-yaml"></a>
### `manual/golden-image-dv.yaml`

Save as `manual/golden-image-dv.yaml`. In the repository it is `manifests/windows/manual/golden-image-dv.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: win2k22
  namespace: openshift-virtualization-os-images
  labels:
    instancetype.kubevirt.io/default-instancetype: u1.2xlarge
    instancetype.kubevirt.io/default-preference: windows.2k22
spec:
  source:
    pvc:
      name: windows-root-disk
      namespace: windows-image-build
  storage:
    storageClassName: ocs-storagecluster-ceph-rbd-virtualization
    accessModes:
      - ReadWriteMany
    resources:
      requests:
        storage: 60Gi
```
