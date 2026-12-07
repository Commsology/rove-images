# Troubleshoot Windows golden image builds on ROKS

Find the cause of a failed Windows golden image build on a ROKS cluster, whether you built by hand or with a Tekton pipeline, and the command that fixes it.

This page covers the builds in [Create a Windows image by hand on OpenShift Virtualization](windows-image-manual.md), [Build a BIOS Windows golden image with Tekton pipelines](windows-image-pipeline.md) and [Build a UEFI Windows golden image with Tekton pipelines](windows-image-pipeline-uefi.md). Each entry has three parts: what is happening, why it is happening and how to fix it. All commands use the namespace `windows-image-build`.

![The namespace windows-image-build holds the Windows ISO DataVolume, the Secret with the answer file, the installer VM, the Tekton PipelineRun and the root disk PVC. The root disk is cloned to a DataVolume in the namespace openshift-virtualization-os-images.](images/windows-image-troubleshooting.drawio.svg)

The diagram shows where a Windows build can fail. Callout 1 is the ISO download and upload. Callout 2 is the answer file Secret. Callout 3 is the installer VM. Callout 4 is the pipeline tasks. Callout 5 is the root disk PVC. Callout 6 is the clone into the catalog namespace. [Download the editable diagram](images/windows-image-troubleshooting.drawio.svg).

## Terms used in this page

- **DataVolume:** a CDI resource that imports or clones a disk into a persistent volume claim.
- **PipelineRun:** one execution of a Tekton pipeline. Each step is a task.
- **Autounattend.xml:** the Windows answer file that lets Setup run without someone at the console.
- **VirtIO:** the paravirtualised disk and network drivers that Windows needs inside a KubeVirt VM.
- **Sysprep:** the Windows tool that removes machine-specific data so that an image can be cloned.

## Why does a pipeline task fail?

### What's happening

A task in the PipelineRun shows `Failed`.

### Why it's happening

Three causes are known. The service account may lack permissions, because the cluster role binding is missing. The three parallel upload tasks may hit the internal registry's pull rate limit, and the task shows `TaskRunImagePullFailed`. The `wait-for-vm-shutdown` task may have run past its 4 hour timeout.

### How to fix it

Find the run and the failed task:

```bash
oc get pipelinerun -n windows-image-build
tkn pipelinerun describe <run-name> -n windows-image-build
tkn taskrun logs <taskrun-name> -n windows-image-build
```

For a missing permission, check that the cluster role binding `windows-image-pipeline` exists. For `TaskRunImagePullFailed`, delete the PipelineRun and start it again after 30 seconds. For a timeout, raise the `timeout` on `wait-for-vm-shutdown` and run the pipeline again.

## Why does the ISO download fail?

### What's happening

The DataVolume for the Windows ISO does not reach `Succeeded`.

### Why it's happening

The URL may not be public or may need authentication. For a private Object Storage bucket, the DataVolume needs a pre-signed URL or credentials. A private registry or server with a self-signed certificate also fails the TLS check.

### How to fix it

Read the DataVolume events:

```bash
oc describe dv windows-server-2022-iso -n windows-image-build
```

Use a pre-signed URL or configure CDI with credentials. For a self-signed certificate, add `certConfigMap` to the DataVolume's HTTP source.

## Why does the unattended install not start?

### What's happening

The VM shows the manual Windows installer, or Setup stops on an error.

### Why it's happening

The answer file is not being read or not being accepted. These messages and symptoms each have one cause:

| Symptom | Cause |
|---|---|
| The VM boots to the manual installer with no error | The Secret key is lowercase. It must be `Autounattend.xml` with a capital A |
| "The answer file is invalid" | A `<component>` element lacks the `publicKeyToken` or `versionScope` attribute |
| "A component or setting does not exist" | `DriverPaths` is under `Microsoft-Windows-Setup` instead of `Microsoft-Windows-PnpCustomizationsWinPE` |
| "Could not apply DiskConfiguration" | The VirtIO storage driver did not load. The driver paths are in the wrong component, or the drive letters are wrong |

### How to fix it

Take a screenshot of the console to see where Setup stopped. If `virtctl vnc` finds no VNC viewer, proxy the port and capture the screen:

```bash
virtctl vnc windows-installer -n windows-image-build --proxy-only --port=5902 &
gvnccapture 127.0.0.1:2 screenshot.png
```

Correct the answer file for the cause in the table, re-create the Secret and run the pipeline again.

## Why does the pipeline hang at wait-for-vm-shutdown?

### What's happening

The `wait-for-vm-shutdown` task keeps polling and never finishes.

### Why it's happening

The VM is still running. It may be installing updates, waiting at a prompt, or Sysprep may have failed.

### How to fix it

Check the VMI, and whether the guest agent reports. A report means Windows has booted.

```bash
oc get vmi windows-installer -n windows-image-build
oc get vmi windows-installer -n windows-image-build -o jsonpath='{.status.guestOSInfo}'
```

Take a screenshot as in the previous entry. If the guest agent is active and the VM does not shut down, Sysprep may have failed. Start it through the QEMU guest agent:

```bash
POD=$(oc get pods -n windows-image-build -l kubevirt.io/vm=windows-installer -o name)
oc exec -n windows-image-build $POD -- virsh -c qemu:///session qemu-agent-command 1 \
  '{"execute":"guest-exec","arguments":{"path":"C:\\Windows\\System32\\Sysprep\\sysprep.exe","arg":["/generalize","/oobe","/shutdown","/mode:vm"],"capture-output":true}}'
```

## Why does the clone to the catalog namespace fail?

### What's happening

The DataVolume `win2k22` (or `win2k22-uefi`) in `openshift-virtualization-os-images` does not reach `Succeeded`.

### Why it's happening

The source PVC `windows-root-disk` may not exist, or its namespace or name may not match. Cross-namespace cloning may not be enabled in CDI. The target namespace may have too little storage quota. For a build by hand, the CDI `HonorWaitForFirstConsumer` feature gate may be off.

### How to fix it

Read the events, and check the source PVC:

```bash
oc describe dv win2k22 -n openshift-virtualization-os-images
oc get pvc windows-root-disk -n windows-image-build
```

## Why does the upload of an ISO hang or fail?

### What's happening

`virtctl image-upload` hangs, or the DataVolume stays in an upload phase.

### Why it's happening

The storage class may not support the requested access mode. The namespace may have too little storage quota. The CDI upload proxy may not be exposed, or may have TLS problems.

### How to fix it

Check that the upload proxy runs, and read the DataVolume events:

```bash
oc get pods -n openshift-cnv | grep cdi-uploadproxy
oc describe dv <name> -n windows-image-build
```

Try `ReadWriteOnce` in place of `ReadWriteMany`, check the quota, and check that `SSL_CERT_FILE` points at the ingress certificate authority bundle and that `--uploadproxy-url` names the upload proxy route. A certificate error means `virtctl` does not trust the route's certificate.

## Why does the installer VM not boot?

### What's happening

The VMI does not start, or the VM does not reach `Running`.

### Why it's happening

The worker nodes may lack the memory or CPU that the VM asks for, or the storage class may not support block volumes.

### How to fix it

Read the VMI events and the virt-launcher pod log:

```bash
oc describe vmi windows-installer -n windows-image-build
oc logs -n windows-image-build $(oc get pods -n windows-image-build -l kubevirt.io/vm=windows-installer -o name)
```

## Why does Windows Setup show no disks?

### What's happening

The disk list in Windows Setup is empty.

### Why it's happening

Windows has no VirtIO storage driver yet. In a manual install the driver was not loaded. In a pipeline build the answer file's driver paths did not apply.

### How to fix it

In a manual install, select **Load driver**, browse the VirtIO CD-ROM to `viostor\2k22\amd64` and select the driver. In a pipeline build, check the `DriverPaths` entries as in the entry on the unattended install.

## Why does the image not appear in the catalog?

### What's happening

**Virtualization > Catalog** shows no Windows Server 2022 tile.

### Why it's happening

The DataVolume may be in the build namespace instead of `openshift-virtualization-os-images`. Its preference label may not match an existing `VirtualMachineClusterPreference`.

### How to fix it

Check where the DataVolume is, and which preferences exist:

```bash
oc get dv -n openshift-virtualization-os-images
oc get virtualmachineclusterpreferences | grep windows
```

## Why does the UEFI VM stop at "No bootable option or device was found"?

### What's happening

The console of the UEFI installer VM shows `BdsDxe: No bootable option or device was found`.

### Why it's happening

The `trigger-cd-boot` task did not send the key press in time, or it did not find the virt-launcher pod. In UEFI mode the Windows ISO asks "Press any key to boot from CD or DVD" and gives up after about 5 seconds.

### How to fix it

Read the task logs. To recover by hand, open the UEFI Boot Manager through VNC, select the CD-ROM device and press a key at the "Press any key" prompt.

## Why does Windows Setup say the disk is of the GPT partition style?

### What's happening

Windows Setup reports "Windows cannot be installed to this disk. The selected disk is of the GPT partition style."

### Why it's happening

The VM booted in BIOS mode, not UEFI. The VM definition is missing the `firmware.bootloader.efi` block.

### How to fix it

Check that the `firmware.bootloader.efi` block is in the installer VM definition in `pipeline.yaml`, which [Build a UEFI Windows golden image with Tekton pipelines](windows-image-pipeline-uefi.md#files-used-in-this-page) prints in full.

## Next steps

- To rebuild after a fix, return to [Build a BIOS Windows golden image with Tekton pipelines](windows-image-pipeline.md) or [Build a UEFI Windows golden image with Tekton pipelines](windows-image-pipeline-uefi.md) and start a new run.
- To remove a failed build, delete its namespace with `oc delete project windows-image-build`.

## Where these come from

This page draws on the two Windows pipeline tutorials. It cites no vendor URL.
