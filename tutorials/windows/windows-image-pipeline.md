# Build a BIOS Windows golden image with Tekton pipelines

Run a Tekton pipeline on ROKS that installs Windows Server 2022, seals it with Sysprep and clones the disk to the catalog as a BIOS golden image.

Time: the pipeline runs for 45 to 90 minutes in unattended mode. By the end of this tutorial you will have:

- the namespace `windows-image-build`, with a service account and a cluster role for the pipeline;
- an answer file in a Secret that installs Windows with no one at the console;
- the pipeline `windows-image-builder` and one run of it;
- a golden image DataVolume `win2k22` in `openshift-virtualization-os-images`, with a DataSource of the same name.

This version produces a BIOS/MBR image. If you need an image that matches the default `preferredUseEfi: true` preference, build the UEFI image in [Build a UEFI Windows golden image with Tekton pipelines](windows-image-pipeline-uefi.md). The pipeline uploads the ISOs, creates the VM, clones the disk and cleans up, all with inline task definitions. For the manual procedure, see [Create a Windows image by hand on OpenShift Virtualization](windows-image-manual.md). The pipeline automates the same steps.

![In windows-image-build, three tasks create the Windows ISO DataVolume, the VirtIO ISO DataVolume and a blank root disk. The installer VM windows-installer installs Windows with the answer file from the autounattend Secret and shuts down after Sysprep. A clone task copies the root disk to win2k22 in openshift-virtualization-os-images and creates a DataSource, and a cleanup task deletes the build resources.](images/windows-image-pipeline.drawio.svg)

The diagram shows the pipeline. Callout 1 is the namespace, service account and cluster role (step 1). Callout 2 is the answer file Secret (step 2). Callout 3 is the three upload and create tasks that run in parallel (step 3). Their results are the two ISO DataVolumes and the blank root disk. Callout 4 is the windows-installer VM (step 3). Callout 5 is the wait for the VM to shut down (steps 4 to 6). Callout 6 is the golden image win2k22, cloned to the catalog namespace with its DataSource (steps 3 and 7). Bold labels are created on this page. The frames are the OpenShift cluster, the windows-image-build namespace and the openshift-virtualization-os-images namespace. Download the editable diagram from [images/windows-image-pipeline.drawio.svg](images/windows-image-pipeline.drawio.svg).

## Before you begin

Everything in [Create a Windows image by hand on OpenShift Virtualization](windows-image-manual.md) applies: a ROKS cluster with OpenShift Virtualization, `oc` and `virtctl`, and a VNC client. You also need:

- the OpenShift Pipelines operator installed on the cluster;
- the `tkn` CLI, which is optional and helps with monitoring;
- the Windows Server 2022 ISO and the VirtIO ISO at HTTP URLs that the cluster can reach, for example in an IBM Cloud Object Storage bucket.

Check the operators:

```bash
oc get csv -n openshift-operators | grep pipelines
oc get hyperconverged -n openshift-cnv
```

The first command lists a ClusterServiceVersion with the phase `Succeeded`. The second lists the `kubevirt-hyperconverged` resource.

Earlier OpenShift Virtualization versions shipped KubeVirt Tekton `ClusterTasks` such as `modify-data-object` and `create-vm-from-manifest`. These were removed in Tekton v1.14 and later, and the `deployTektonTaskResources` feature gate on the HyperConverged resource is deprecated and ignored. This pipeline uses inline `taskSpec` definitions that run the `oc` CLI, so it has no external task dependencies.

## Terms used in this tutorial

- **Tekton pipeline:** a set of tasks that OpenShift Pipelines runs in a defined order.
- **PipelineRun:** one execution of a pipeline. `generateName` gives each run a unique name.
- **Inline taskSpec:** a task defined inside the pipeline file, not as a separate resource.
- **Autounattend.xml:** the answer file that Windows Setup reads from attached media to install without prompts.
- **sysprep volume:** the KubeVirt volume type that presents a Secret to the VM as a virtual CD-ROM. Windows reads the answer file from it.
- **VirtIO drivers:** the drivers Windows needs for KubeVirt's virtual disk and network devices.
- **Sysprep:** the Windows tool that removes machine-specific data so that the image can be cloned.
- **cloudbase-init:** the Windows counterpart of cloud-init. It lets cloned VMs skip the out-of-box setup and boot to the logon screen.
- **runStrategy:** the VM field that says when KubeVirt starts it. `RerunOnFailure` restarts a VM that crashes, not one that shuts down cleanly.
- **SSP operator:** the operator that manages the data sources in `openshift-virtualization-os-images`.
- **Semi-automated mode:** the pipeline waits while you install Windows through VNC.
- **Fully unattended mode:** the answer file installs Windows with no VNC session.

## How the pipeline works

The pipeline has two modes. In semi-automated mode, the pipeline pauses after it creates the installer VM so that you can connect through VNC, install Windows and run Sysprep. When the VM shuts down, the pipeline resumes. In fully unattended mode, the `Autounattend.xml` answer file handles the whole install, the driver loading and Sysprep, with no VNC session.

| Task | What it does |
|---|---|
| `upload-windows-iso`, `upload-virtio-iso`, `create-root-disk` | Run in parallel. Create the DataVolumes for the two ISOs and for a blank root disk. The ISO tasks skip the download when the DataVolume already exists and is `Ready`, so the ISOs are cached between runs |
| `create-installer-vm` | Creates the VM `windows-installer`. It boots the Windows ISO first, with the VirtIO ISO, the root disk and the answer file as further devices | |
| `wait-for-vm-shutdown` | Polls until the VM has shut down after the install and Sysprep. Its timeout is 4 hours |
| `clone-to-catalog` | Clones the root disk to the catalog namespace and creates or updates a DataSource |
| `cleanup` | Deletes the installer VM and the root disk. The ISO DataVolumes stay for future runs |

## Step 1: Create the namespace, service account and role

The pipeline creates VMs and DataVolumes and clones disks across namespaces, so its service account needs permissions. Apply [windows-image-build.yaml](#f-manifests-pipelines-build-namespaces-windows-image-build-yaml). It creates:

- the namespace `windows-image-build`, labelled `purpose: image-build` and `image-class: windows`;
- the service account `windows-image-pipeline`;
- a cluster role of the same name, with rights on VMs and VMIs, DataVolumes and DataSources, `datavolumes/source` (which allows cloning), PVCs, pods, `pods/exec` and ConfigMaps;
- a cluster role binding that gives the service account that role.

```bash
oc apply -f manifests/pipelines/build-namespaces/windows-image-build.yaml
```

## Step 2: Create the answer file Secret (fully unattended mode only)

KubeVirt's `sysprep` volume type mounts a Secret as a virtual CD-ROM that Windows Setup detects and reads, so you do not place the file by hand. The answer file is [Autounattend.xml](#f-manifests-windows-pipeline-bios-autounattend-xml). The key must be `Autounattend.xml` with a capital A. Both KubeVirt's `sysprep` volume type and Windows Setup need that exact casing, and a lowercase name is silently ignored: the VM boots to the manual installer with no error.

```bash
oc create secret generic autounattend \
  --from-file=Autounattend.xml=manifests/windows/pipeline-bios/Autounattend.xml \
  --namespace=windows-image-build
```

For semi-automated mode, skip this step. The pipeline pauses for VNC instead.

The fields that matter in the answer file:

- `windowsPE`, `PnpCustomizationsWinPE`, `DriverPaths`: the paths to the `viostor` (storage), `NetKVM` (network) and `Balloon` (memory) drivers in the `2k22` folder on drives D:, E: and F:.
- `windowsPE`, `Microsoft-Windows-Setup`, `DiskConfiguration`: wipes disk 0 and creates two NTFS primary partitions, a 100 MB active `System` partition and a `Windows` partition on C: that fills the rest. This is the BIOS/MBR layout.
- `ImageInstall`: installs image index `2` to partition 2.
- `specialize`: sets the computer name `WinTemplate`.
- `oobeSystem`: hides the EULA, local account, online account and wireless pages, sets the administrator password and logs on once (`LogonCount` is `1`).
- `FirstLogonCommands`: install the VirtIO guest tools and the QEMU guest agent from D: or E:, download and install cloudbase-init, configure it to read ConfigDrive metadata, and run Sysprep with `/generalize /oobe /shutdown /mode:vm`.

```xml
<DiskConfiguration>
  <Disk wcm:action="add">
    <DiskID>0</DiskID>
    <WillWipeDisk>true</WillWipeDisk>
    <CreatePartitions>
      <CreatePartition wcm:action="add">
        <Order>1</Order><Size>100</Size><Type>Primary</Type>
      </CreatePartition>
      <CreatePartition wcm:action="add">
        <Order>2</Order><Extend>true</Extend><Type>Primary</Type>
      </CreatePartition>
    </CreatePartitions>
    ...
  </Disk>
</DiskConfiguration>
```

The answer file sets a build-time administrator password in clear text in `UserAccounts` and `AutoLogon`. **Before you create the Secret, replace `REPLACE-WITH-A-STRONG-PASSWORD` in both `<Value>` elements with a strong password of your own.** The pipeline and sysprep do not change or remove the Administrator account's password, so the finished image keeps the password you set here. The answer file is stored in a Secret, not a ConfigMap, so that the password is not in a ConfigMap and you can restrict who may read Secrets. Kubernetes stores a Secret base64-encoded, and anyone who can read Secrets in the namespace can still read the password.

## Step 3: Create the pipeline

The pipeline uses inline `taskSpec` definitions. Each task runs the `oc` CLI from the cluster's built-in image to apply resources and wait on them. Apply [pipeline.yaml](#f-manifests-windows-pipeline-bios-pipeline-yaml).

```bash
oc apply -f manifests/windows/pipeline-bios/pipeline.yaml
```

The pipeline `windows-image-builder` has five parameters:

| Parameter | Default | Meaning |
|---|---|---|
| `windowsIsoUrl` | none | URL of the Windows Server ISO |
| `virtioIsoUrl` | none | URL of the VirtIO drivers ISO |
| `storageClass` | `ocs-storagecluster-ceph-rbd-virtualization` | Storage class for all PVCs |
| `goldenImageName` | `win2k22` | Name of the golden image DataVolume in the catalog namespace |
| `rootDiskSize` | `60Gi` | Size of the root disk |

The `create-installer-vm` task creates a VM with 4 cores and 8 Gi of memory and Hyper-V enlightenments. Its `runStrategy` is `RerunOnFailure`. The `windows-iso` CD-ROM has `bootOrder: 1` and the root disk has `bootOrder: 2`. The `sysprep` volume mounts the Secret `autounattend`.

## Step 4: Run the pipeline

[pipelinerun.yaml](#f-manifests-windows-pipeline-bios-pipelinerun-yaml) starts a run with a 5 hour pipeline timeout and a 4 hour 30 minute task timeout. It passes the Microsoft evaluation ISO URL, the VirtIO ISO URL, the storage class, `goldenImageName` `win2k22` and a 60 Gi root disk. The run uses the service account `windows-image-pipeline`.

```bash
oc create -f manifests/windows/pipeline-bios/pipelinerun.yaml
```

Use `oc create`, not `oc apply`, because `generateName` creates a new name for each run. For semi-automated mode, remove the `sysprep` disk and volume from the `create-installer-vm` task in the pipeline before you apply it.

## Step 5: Watch the pipeline

Watch the run from the command line or the console.

```bash
oc get pipelinerun -n windows-image-build -w
tkn pipelinerun logs -f -n windows-image-build
```

The second command needs the `tkn` CLI. In the OpenShift console, open **Pipelines > Pipelines**, select the `windows-image-build` namespace, select `windows-image-builder` for the run history, and select a run for its task graph and logs.

## Step 6: Finish the install through VNC (semi-automated mode only)

In semi-automated mode the pipeline pauses at `wait-for-vm-shutdown`. Connect to the VM, install Windows and run Sysprep.

```bash
virtctl vnc windows-installer -n windows-image-build
```

Follow [step 5 of the manual tutorial](windows-image-manual.md#step-5-install-windows): install Windows from the ISO, load the VirtIO drivers when asked, install the VirtIO guest tools after the first boot, install Windows updates, and run Sysprep with `/generalize /oobe /shutdown /mode:vm`. When Sysprep shuts the VM down, the pipeline resumes and does the clone and the clean-up. In fully unattended mode, skip this step.

## Step 7: Check the result

Check that the golden image exists in the catalog namespace.

```bash
oc get dv -n openshift-virtualization-os-images | grep windows
```

The list shows `win2k22`. The name `win2k22` matches the DataSource that the SSP operator manages in `openshift-virtualization-os-images`, so the image appears in **Virtualization > Catalog** in the console. A custom name appears in the catalog only with a DataSource of the same name. The `clone-to-catalog` task creates one, and the SSP operator does not manage a custom name.

## What to know about the answer file and the VM

- **Component attributes.** Every `<component>` element in the answer file needs `publicKeyToken="31bf3856ad364e35"` and `versionScope="nonSxS"`. Without them Windows Setup rejects the file as invalid.
- **Driver component.** The VirtIO driver paths must be under `Microsoft-Windows-PnpCustomizationsWinPE`, not `Microsoft-Windows-Setup`. In the wrong component Setup fails with "component or setting does not exist".
- **Drive letters.** The answer file scans D: through F: for the VirtIO drivers and guest tools.  If your disk layout differs a lot, connect through VNC to read the real drive letters and update the XML.
- **Image index.** The answer file uses `/IMAGE/INDEX` with the value `2`, which selects Standard with Desktop Experience. It works for retail and evaluation ISOs. The usual indexes are 1 Standard Core, 2 Standard Desktop, 3 Datacenter Core and 4 Datacenter Desktop. Check an ISO with `dism /Get-ImageInfo /ImageFile:D:\sources\install.wim` from a WinPE shell.
- **Run strategy.** The VM uses `runStrategy: RerunOnFailure`. With `running: true`, KubeVirt restarts the VM after Sysprep shuts it down, and the pipeline never sees the shutdown. With `RerunOnFailure` a clean shutdown ends the VMI at `Succeeded`, KubeVirt then deletes the VMI, and the VM status is `Stopped`. The `wait-for-vm-shutdown` task accepts both `Succeeded` and a missing VMI with a `Stopped` VM.
- **Timeout.** The 4 hour timeout on `wait-for-vm-shutdown` covers an unattended install. Windows updates take an unpredictable time, so raise the timeout if the answer file includes an update step.
- **cloudbase-init.** The first-logon commands download and install cloudbase-init, then run Sysprep with cloudbase-init's own unattend file. Cloned VMs then skip the out-of-box setup and boot to the logon screen, as RHEL cloud images do. The first-logon commands wrap each VirtIO command in `cmd /c if exist`, so a command for the wrong drive letter is skipped instead of failing and blocking the rest.


## Choose the storage class

The pipeline defaults to `ocs-storagecluster-ceph-rbd-virtualization`, the Ceph RBD storage class tuned for OpenShift Virtualization. If your cluster lacks it, list what is available:

```bash
oc get sc | grep -E "rbd|virtualization"
```

`ocs-storagecluster-ceph-rbd-virtualization` is the tuned class. `ocs-storagecluster-ceph-rbd` is standard Ceph RBD, which works without the tuning.

## Rebuild on a schedule

To pick up Windows updates, a CronJob can start the pipeline regularly. [cronjob-monthly.yaml](#f-manifests-windows-pipeline-bios-cronjob-monthly-yaml) runs at 02:00 on the first day of each month (`0 2 1 * *`). It runs `tkn pipeline start windows-image-builder` with the two ISO URLs, under the service account `windows-image-pipeline`. A scheduled build needs the fully unattended mode, because a CronJob cannot wait for someone to connect through VNC.

## Next steps

- If a task fails, see [Troubleshoot Windows golden image builds on ROKS](windows-image-troubleshooting.md).
- To remove the build, delete the namespace with `oc delete project windows-image-build`. The golden image in `openshift-virtualization-os-images` is not affected.
- For a UEFI image, build with [Build a UEFI Windows golden image with Tekton pipelines](windows-image-pipeline-uefi.md).
- To start VMs from the image, see [Create a Windows image by hand on OpenShift Virtualization](windows-image-manual.md#step-9-test-the-image).

## Quick reference

| What | Command |
|---|---|
| Apply the pipeline | `oc apply -f manifests/windows/pipeline-bios/pipeline.yaml` |
| Start a run | `oc create -f manifests/windows/pipeline-bios/pipelinerun.yaml` |
| Watch progress | `oc get pipelinerun -n windows-image-build -w` |
| Stream logs | `tkn pipelinerun logs -f -n windows-image-build` |
| Connect to the installer VM | `virtctl vnc windows-installer -n windows-image-build` |
| Check the golden image | `oc get dv -n openshift-virtualization-os-images` |
| Cancel a run | `tkn pipelinerun cancel <run-name> -n windows-image-build` |

## Where these come from

- [Windows Server 2022 evaluation ISO](https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US)
- [VirtIO drivers ISO](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso)

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-manifests-pipelines-build-namespaces-windows-image-build-yaml"></a>
### `build-namespaces/windows-image-build.yaml`

Save as `manifests/pipelines/build-namespaces/windows-image-build.yaml`.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: windows-image-build
  labels:
    purpose: image-build
    image-class: windows
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: windows-image-pipeline
  namespace: windows-image-build
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: windows-image-pipeline
rules:
  - apiGroups: ["kubevirt.io"]
    resources: ["virtualmachines", "virtualmachineinstances"]
    verbs: ["get", "list", "watch", "create", "delete", "update", "patch"]
  - apiGroups: ["cdi.kubevirt.io"]
    resources: ["datavolumes", "datasources"]
    verbs: ["get", "list", "watch", "create", "delete", "update", "patch"]
  - apiGroups: ["cdi.kubevirt.io"]
    resources: ["datavolumes/source"]
    verbs: ["create"]
  - apiGroups: [""]
    resources: ["persistentvolumeclaims"]
    verbs: ["get", "list", "watch", "create", "delete"]
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods/exec"]
    verbs: ["create"]
  # configmaps full CRUD reserved for audit-ConfigMap retention introduced in
  # later phases (per design spec §6.3 decision D2). Pipeline tasks themselves
  # only read ConfigMaps via VM volume mounts, not via the SA.
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: windows-image-pipeline
subjects:
  - kind: ServiceAccount
    name: windows-image-pipeline
    namespace: windows-image-build
roleRef:
  kind: ClusterRole
  name: windows-image-pipeline
  apiGroup: rbac.authorization.k8s.io
```

<a id="f-manifests-windows-pipeline-bios-autounattend-xml"></a>
### `pipeline-bios/Autounattend.xml`

Save as `manifests/windows/pipeline-bios/Autounattend.xml`.

```xml
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64"
               publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"
               xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State"
               xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <SetupUILanguage>
        <UILanguage>en-US</UILanguage>
      </SetupUILanguage>
      <InputLocale>en-US</InputLocale>
      <SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage>
      <UserLocale>en-US</UserLocale>
    </component>

    <!-- VirtIO drivers must be under PnpCustomizationsWinPE, not Microsoft-Windows-Setup.
         Scan D: through F: because the drive letter varies with the number of CDROMs attached. -->
    <component name="Microsoft-Windows-PnpCustomizationsWinPE" processorArchitecture="amd64"
               publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"
               xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State"
               xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <DriverPaths>
        <PathAndCredentials wcm:action="add" wcm:keyValue="1">
          <Path>D:\viostor\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="2">
          <Path>D:\NetKVM\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="3">
          <Path>D:\Balloon\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="4">
          <Path>E:\viostor\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="5">
          <Path>E:\NetKVM\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="6">
          <Path>E:\Balloon\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="7">
          <Path>F:\viostor\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="8">
          <Path>F:\NetKVM\2k22\amd64</Path>
        </PathAndCredentials>
        <PathAndCredentials wcm:action="add" wcm:keyValue="9">
          <Path>F:\Balloon\2k22\amd64</Path>
        </PathAndCredentials>
      </DriverPaths>
    </component>

    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64"
               publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"
               xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State"
               xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <DiskConfiguration>
        <Disk wcm:action="add">
          <DiskID>0</DiskID>
          <WillWipeDisk>true</WillWipeDisk>
          <CreatePartitions>
            <CreatePartition wcm:action="add">
              <Order>1</Order>
              <Size>100</Size>
              <Type>Primary</Type>
            </CreatePartition>
            <CreatePartition wcm:action="add">
              <Order>2</Order>
              <Extend>true</Extend>
              <Type>Primary</Type>
            </CreatePartition>
          </CreatePartitions>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add">
              <Order>1</Order>
              <PartitionID>1</PartitionID>
              <Active>true</Active>
              <Format>NTFS</Format>
              <Label>System</Label>
            </ModifyPartition>
            <ModifyPartition wcm:action="add">
              <Order>2</Order>
              <PartitionID>2</PartitionID>
              <Format>NTFS</Format>
              <Label>Windows</Label>
              <Letter>C</Letter>
            </ModifyPartition>
          </ModifyPartitions>
        </Disk>
      </DiskConfiguration>

      <ImageInstall>
        <OSImage>
          <InstallFrom>
            <MetaData wcm:action="add">
              <Key>/IMAGE/INDEX</Key>
              <Value>2</Value>
            </MetaData>
          </InstallFrom>
          <InstallTo>
            <DiskID>0</DiskID>
            <PartitionID>2</PartitionID>
          </InstallTo>
        </OSImage>
      </ImageInstall>

      <UserData>
        <AcceptEula>true</AcceptEula>
      </UserData>
    </component>
  </settings>

  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64"
               publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"
               xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State"
               xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <ComputerName>WinTemplate</ComputerName>
    </component>
  </settings>

  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64"
               publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS"
               xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State"
               xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideLocalAccountScreen>true</HideLocalAccountScreen>
        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <ProtectYourPC>3</ProtectYourPC>
      </OOBE>
      <UserAccounts>
        <AdministratorPassword>
          <Value>REPLACE-WITH-A-STRONG-PASSWORD</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
      <AutoLogon>
        <Enabled>true</Enabled>
        <Username>Administrator</Username>
        <Password>
          <Value>REPLACE-WITH-A-STRONG-PASSWORD</Value>
          <PlainText>true</PlainText>
        </Password>
        <LogonCount>1</LogonCount>
      </AutoLogon>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add">
          <Order>1</Order>
          <CommandLine>cmd /c if exist D:\virtio-win-gt-x64.msi msiexec /i D:\virtio-win-gt-x64.msi /quiet /norestart</CommandLine>
          <Description>Install VirtIO guest tools from D</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>2</Order>
          <CommandLine>cmd /c if exist E:\virtio-win-gt-x64.msi msiexec /i E:\virtio-win-gt-x64.msi /quiet /norestart</CommandLine>
          <Description>Install VirtIO guest tools from E</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>3</Order>
          <CommandLine>cmd /c if exist D:\virtio-win-guest-tools.exe D:\virtio-win-guest-tools.exe /install /quiet /norestart</CommandLine>
          <Description>Install QEMU guest agent from D</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>4</Order>
          <CommandLine>cmd /c if exist E:\virtio-win-guest-tools.exe E:\virtio-win-guest-tools.exe /install /quiet /norestart</CommandLine>
          <Description>Install QEMU guest agent from E</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>5</Order>
          <CommandLine>powershell -Command "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12; Invoke-WebRequest -Uri 'https://cloudbase.it/downloads/CloudbaseInitSetup_Stable_x64.msi' -OutFile 'C:\CloudbaseInitSetup.msi'"</CommandLine>
          <Description>Download cloudbase-init</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>6</Order>
          <CommandLine>cmd /c msiexec /i C:\CloudbaseInitSetup.msi /quiet /norestart RUN_SERVICE_AS_LOCAL_SYSTEM=1 LOGGINGSERIALPORTNAME=COM1</CommandLine>
          <Description>Install cloudbase-init</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>7</Order>
          <CommandLine>powershell -Command "Add-Content 'C:\Program Files\Cloudbase Solutions\Cloudbase-Init\conf\cloudbase-init.conf' \"`nmetadata_services=cloudbaseinit.metadata.services.configdrive.ConfigDriveService`nplugins=cloudbaseinit.plugins.common.sethostname.SetHostNamePlugin,cloudbaseinit.plugins.windows.createuser.CreateUserPlugin,cloudbaseinit.plugins.common.setuserpassword.SetUserPasswordPlugin,cloudbaseinit.plugins.common.localscripts.LocalScriptsPlugin,cloudbaseinit.plugins.windows.extendvolumes.ExtendVolumesPlugin,cloudbaseinit.plugins.common.userdata.UserDataPlugin\""</CommandLine>
          <Description>Configure cloudbase-init for ConfigDrive metadata</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>8</Order>
          <CommandLine>cmd /c del C:\CloudbaseInitSetup.msi</CommandLine>
          <Description>Clean up installer</Description>
        </SynchronousCommand>
        <SynchronousCommand wcm:action="add">
          <Order>9</Order>
          <CommandLine>cmd /c C:\Windows\System32\Sysprep\sysprep.exe /generalize /oobe /shutdown /mode:vm "/unattend:C:\Program Files\Cloudbase Solutions\Cloudbase-Init\conf\Unattend.xml"</CommandLine>
          <Description>Sysprep with cloudbase-init unattend for next boot</Description>
        </SynchronousCommand>
      </FirstLogonCommands>
    </component>
  </settings>
</unattend>
```

<a id="f-manifests-windows-pipeline-bios-pipeline-yaml"></a>
### `pipeline-bios/pipeline.yaml`

Save as `manifests/windows/pipeline-bios/pipeline.yaml`.

```yaml
apiVersion: tekton.dev/v1
kind: Pipeline
metadata:
  name: windows-image-builder
  namespace: windows-image-build
spec:
  params:
    - name: windowsIsoUrl
      description: URL to the Windows Server ISO (e.g. from COS bucket)
      type: string
    - name: virtioIsoUrl
      description: URL to the VirtIO drivers ISO
      type: string
    - name: storageClass
      description: Storage class for all PVCs
      type: string
      default: ocs-storagecluster-ceph-rbd-virtualization
    - name: goldenImageName
      description: Name for the golden image DataVolume in the catalog
      type: string
      default: win2k22
    - name: rootDiskSize
      description: Size of the root disk
      type: string
      default: "60Gi"

  tasks:
    # ── Upload the Windows ISO ──────────────────────────────────────
    - name: upload-windows-iso
      taskSpec:
        params:
          - name: url
            type: string
          - name: storageClass
            type: string
        steps:
          - name: create-dv
            image: image-registry.openshift-image-registry.svc:5000/openshift/cli:latest
            script: |
              #!/bin/bash
              set -euo pipefail
              if oc wait datavolume/windows-server-2022-iso \
                -n windows-image-build \
                --for=condition=Ready \
                --timeout=5s 2>/dev/null; then
                echo "Windows ISO DataVolume already exists and is Ready -- skipping download"
                exit 0
              fi
              echo "Creating Windows ISO DataVolume..."
              cat <<DVEOF | oc apply -f -
              apiVersion: cdi.kubevirt.io/v1beta1
              kind: DataVolume
              metadata:
                name: windows-server-2022-iso
                namespace: windows-image-build
              spec:
                source:
                  http:
                    url: "$(params.url)"
                storage:
                  storageClassName: $(params.storageClass)
                  accessModes:
                    - ReadWriteMany
                  resources:
                    requests:
                      storage: 7Gi
              DVEOF
              echo "Waiting for DataVolume to complete..."
              oc wait datavolume/windows-server-2022-iso \
                -n windows-image-build \
                --for=condition=Ready \
                --timeout=60m
              echo "Windows ISO DataVolume ready"
      params:
        - name: url
          value: $(params.windowsIsoUrl)
        - name: storageClass
          value: $(params.storageClass)

    # ── Upload the VirtIO drivers ISO ───────────────────────────────
    - name: upload-virtio-iso
      taskSpec:
        params:
          - name: url
            type: string
          - name: storageClass
            type: string
        steps:
          - name: create-dv
            image: image-registry.openshift-image-registry.svc:5000/openshift/cli:latest
            script: |
              #!/bin/bash
              set -euo pipefail
              if oc wait datavolume/virtio-win-iso \
                -n windows-image-build \
                --for=condition=Ready \
                --timeout=5s 2>/dev/null; then
                echo "VirtIO ISO DataVolume already exists and is Ready -- skipping download"
                exit 0
              fi
              echo "Creating VirtIO ISO DataVolume..."
              cat <<DVEOF | oc apply -f -
              apiVersion: cdi.kubevirt.io/v1beta1
              kind: DataVolume
              metadata:
                name: virtio-win-iso
                namespace: windows-image-build
              spec:
                source:
                  http:
                    url: "$(params.url)"
                storage:
                  storageClassName: $(params.storageClass)
                  accessModes:
                    - ReadWriteMany
                  resources:
                    requests:
                      storage: 2Gi
              DVEOF
              echo "Waiting for DataVolume to complete..."
              oc wait datavolume/virtio-win-iso \
                -n windows-image-build \
                --for=condition=Ready \
                --timeout=60m
              echo "VirtIO ISO DataVolume ready"
      params:
        - name: url
          value: $(params.virtioIsoUrl)
        - name: storageClass
          value: $(params.storageClass)

    # ── Create blank root disk ──────────────────────────────────────
    - name: create-root-disk
      taskSpec:
        params:
          - name: storageClass
            type: string
          - name: rootDiskSize
            type: string
        steps:
          - name: create-dv
            image: image-registry.openshift-image-registry.svc:5000/openshift/cli:latest
            script: |
              #!/bin/bash
              set -euo pipefail
              cat <<DVEOF | oc apply -f -
              apiVersion: cdi.kubevirt.io/v1beta1
              kind: DataVolume
              metadata:
                name: windows-root-disk
                namespace: windows-image-build
              spec:
                source:
                  blank: {}
                storage:
                  storageClassName: $(params.storageClass)
                  accessModes:
                    - ReadWriteMany
                  resources:
                    requests:
                      storage: $(params.rootDiskSize)
              DVEOF
              echo "Waiting for DataVolume to complete..."
              oc wait datavolume/windows-root-disk \
                -n windows-image-build \
                --for=condition=Ready \
                --timeout=30m
              echo "Root disk DataVolume ready"
      params:
        - name: storageClass
          value: $(params.storageClass)
        - name: rootDiskSize
          value: $(params.rootDiskSize)

    # ── Create the installer VM ─────────────────────────────────────
    - name: create-installer-vm
      runAfter:
        - upload-windows-iso
        - upload-virtio-iso
        - create-root-disk
      taskSpec:
        steps:
          - name: create-vm
            image: image-registry.openshift-image-registry.svc:5000/openshift/cli:latest
            script: |
              #!/bin/bash
              set -euo pipefail
              cat <<'VMEOF' | oc apply -f -
              apiVersion: kubevirt.io/v1
              kind: VirtualMachine
              metadata:
                name: windows-installer
                namespace: windows-image-build
              spec:
                runStrategy: RerunOnFailure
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
                          - name: sysprep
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
                        persistentVolumeClaim:
                          claimName: windows-root-disk
                      - name: windows-iso
                        persistentVolumeClaim:
                          claimName: windows-server-2022-iso
                      - name: virtio-drivers
                        persistentVolumeClaim:
                          claimName: virtio-win-iso
                      - name: sysprep
                        sysprep:
                          secret:
                            name: autounattend
              VMEOF
              echo "Installer VM created and starting"

    # ── Wait for VM shutdown (after install + sysprep) ──────────────
    - name: wait-for-vm-shutdown
      runAfter:
        - create-installer-vm
      timeout: "4h"
      taskSpec:
        steps:
          - name: wait
            image: image-registry.openshift-image-registry.svc:5000/openshift/cli:latest
            timeout: "4h"
            script: |
              #!/bin/bash
              set -euo pipefail
              echo "Waiting for VMI windows-installer to shut down..."
              echo "This will take 45-90 minutes for unattended Windows install + Sysprep."
              while true; do
                PHASE=$(oc get vmi windows-installer -n windows-image-build \
                  -o jsonpath='{.status.phase}' 2>/dev/null || echo "NotFound")
                echo "$(date): VMI phase = $PHASE"
                if [ "$PHASE" = "Succeeded" ]; then
                  echo "VM has shut down successfully (Sysprep complete)"
                  exit 0
                fi
                if [ "$PHASE" = "Failed" ]; then
                  echo "ERROR: VMI failed"
                  exit 1
                fi
                if [ "$PHASE" = "NotFound" ]; then
                  VM_STATUS=$(oc get vm windows-installer -n windows-image-build \
                    -o jsonpath='{.status.printableStatus}' 2>/dev/null || echo "Unknown")
                  if [ "$VM_STATUS" = "Stopped" ]; then
                    echo "VMI gone and VM is Stopped -- Sysprep shutdown complete"
                    exit 0
                  fi
                  echo "VMI not found, VM status = $VM_STATUS (may be starting up)"
                fi
                sleep 15
              done

    # ── Clone root disk to catalog namespace ────────────────────────
    - name: clone-to-catalog
      runAfter:
        - wait-for-vm-shutdown
      taskSpec:
        params:
          - name: goldenImageName
            type: string
          - name: storageClass
            type: string
          - name: rootDiskSize
            type: string
        steps:
          - name: clone
            image: image-registry.openshift-image-registry.svc:5000/openshift/cli:latest
            script: |
              #!/bin/bash
              set -euo pipefail
              cat <<DVEOF | oc apply -f -
              apiVersion: cdi.kubevirt.io/v1beta1
              kind: DataVolume
              metadata:
                name: $(params.goldenImageName)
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
                  storageClassName: $(params.storageClass)
                  accessModes:
                    - ReadWriteMany
                  resources:
                    requests:
                      storage: $(params.rootDiskSize)
              DVEOF
              echo "Waiting for clone to complete..."
              oc wait datavolume/$(params.goldenImageName) \
                -n openshift-virtualization-os-images \
                --for=condition=Ready \
                --timeout=60m
              echo "Golden image cloned successfully"

              # Create or update the DataSource so the image appears in the catalog
              cat <<DSEOF | oc apply -f -
              apiVersion: cdi.kubevirt.io/v1beta1
              kind: DataSource
              metadata:
                name: $(params.goldenImageName)
                namespace: openshift-virtualization-os-images
                labels:
                  instancetype.kubevirt.io/default-instancetype: u1.2xlarge
                  instancetype.kubevirt.io/default-preference: windows.2k22
              spec:
                source:
                  pvc:
                    name: $(params.goldenImageName)
                    namespace: openshift-virtualization-os-images
              DSEOF
              echo "DataSource created/updated"
      params:
        - name: goldenImageName
          value: $(params.goldenImageName)
        - name: storageClass
          value: $(params.storageClass)
        - name: rootDiskSize
          value: $(params.rootDiskSize)

    # ── Cleanup build resources ─────────────────────────────────────
    - name: cleanup
      runAfter:
        - clone-to-catalog
      taskSpec:
        steps:
          - name: cleanup
            image: image-registry.openshift-image-registry.svc:5000/openshift/cli:latest
            script: |
              #!/bin/bash
              set -euo pipefail
              echo "Cleaning up build resources..."
              oc delete vm windows-installer -n windows-image-build --ignore-not-found
              oc delete dv windows-root-disk -n windows-image-build --ignore-not-found
              echo "Cleanup complete (ISO DataVolumes retained for future runs)"
```

<a id="f-manifests-windows-pipeline-bios-pipelinerun-yaml"></a>
### `pipeline-bios/pipelinerun.yaml`

Save as `manifests/windows/pipeline-bios/pipelinerun.yaml`.

```yaml
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: windows-image-build-
  namespace: windows-image-build
spec:
  pipelineRef:
    name: windows-image-builder
  taskRunTemplate:
    serviceAccountName: windows-image-pipeline
  timeouts:
    pipeline: "5h"
    tasks: "4h30m"
  params:
    - name: windowsIsoUrl
      value: "https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US"
    - name: virtioIsoUrl
      value: "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
    - name: storageClass
      value: "ocs-storagecluster-ceph-rbd-virtualization"
    - name: goldenImageName
      value: "win2k22"
    - name: rootDiskSize
      value: "60Gi"
```

<a id="f-manifests-windows-pipeline-bios-cronjob-monthly-yaml"></a>
### `pipeline-bios/cronjob-monthly.yaml`

Save as `pipeline-bios/cronjob-monthly.yaml`. In the repository it is `manifests/windows/pipeline-bios/cronjob-monthly.yaml`.

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: monthly-windows-image-build
  namespace: windows-image-build
spec:
  schedule: "0 2 1 * *"  # 2 AM on the 1st of each month
  jobTemplate:
    spec:
      template:
        spec:
          serviceAccountName: windows-image-pipeline
          containers:
            - name: trigger
              image: registry.redhat.io/openshift-pipelines/pipelines-cli-tkn-rhel8:latest
              command:
                - tkn
              args:
                - pipeline
                - start
                - windows-image-builder
                - --param=windowsIsoUrl=https://go.microsoft.com/fwlink/p/?LinkID=2195280&clcid=0x409&culture=en-us&country=US
                - --param=virtioIsoUrl=https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso
                - --namespace=windows-image-build
                - --serviceaccount=windows-image-pipeline
          restartPolicy: Never
```
