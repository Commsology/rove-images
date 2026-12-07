# Clone a golden image into a consumer VM with ArgoCD

Boot-test the golden image on KVM, then start a VM in a consumer namespace that clones the image across namespaces. Check that the clone has its own identity.

This is part 3 of 4 in the series "Manage golden images with GitOps". Time: 25 minutes. By the end of this tutorial you will have:

- a boot test of the golden image with a temporary VM, deleted afterwards;
- the namespace `tutorial-consumer`;
- a VM `tutorial-vm` whose disk is a clone of `fedora41-base-v1`;
- proof that the clone has its own hostname and machine-id.

Before a workload clones the image, the boot test shows that the image boots. The consumer VM is a workload resource, so you apply it directly. ArgoCD does not manage it.

![A temporary validation VM in vm-golden-images boots straight from the PVC fedora41-base-v1. The consumer VM tutorial-vm in tutorial-consumer clones that PVC across namespaces into tutorial-vm-rootdisk, permitted by the role binding that ArgoCD synced in part 1, and takes its hostname and SSH key from cloud-init.](images/gitops-3-consumer-vm.drawio.svg)

The diagram shows what this part adds. Callout 1 is the temporary validation VM (steps 1 to 3). Callout 2 is the namespace `tutorial-consumer` (step 4). Callout 3 is the consumer VM and its cloned disk (step 5). Grey items are from parts 1 and 2. The frames are the ROKS cluster, the vm-golden-images namespace and the tutorial-consumer namespace. The grey role binding is allow-clone-from-golden-images. [Download the editable diagram](images/gitops-3-consumer-vm.drawio.svg).

## Before you begin

- Part 2 is done: [Import a Fedora golden image with ArgoCD on ROKS](gitops-golden-images-2-first-image.md). The DataVolume `fedora41-base-v1` is `Succeeded`.
- You have an SSH public key.
- `virtctl` is signed in to the cluster.

## Terms used in this tutorial

- **Validation VM:** a temporary VM that boots straight from the golden PVC, with no clone and no cloud-init.
- **VMI:** a VirtualMachineInstance, the running copy of a VM.
- **Serial console:** a text console to the VM, opened with `virtctl console`. Press `Ctrl+]` to leave it.
- **Machine-id:** the unique identifier in `/etc/machine-id` of a Linux installation.
- **cloud-init NoCloud:** a cloud-init data source that reads first-boot settings from a volume in the VM definition.
- **Cross-namespace clone:** a CDI clone whose source PVC is in another namespace. It needs permission on `datavolumes/source`.
- **Copy-on-write clone:** a clone that shares unchanged blocks with the source and copies only the blocks that change.
- **runStrategy:** the VM setting that says when KubeVirt starts it. `Always` starts it at once.

## Step 1: Create the validation VM

The VM boots straight from the golden PVC. Apply [consumer/validation-vm.yaml](#f-tutorials-gitops-golden-images-consumer-validation-vm-yaml). It creates `fedora41-validation` in `vm-golden-images` with `runStrategy: Always`, the instance type `fedora-small`, the preference `fedora41-golden` and the PVC `fedora41-base-v1` as its root disk. `inferFromVolume: false` makes KubeVirt use the names you give instead of inferring them.

```bash
oc apply -f consumer/validation-vm.yaml
oc get vmi -n vm-golden-images -w
```

Wait until the VMI is `Running`.

## Step 2: Check the image from the console

Open the serial console, then run three checks inside the VM.

```bash
virtctl console fedora41-validation -n vm-golden-images
```

```bash
lspci | grep -i virtio
cloud-init status
cat /etc/machine-id
```

The first command lists the VirtIO devices. The second shows whether cloud-init ran to completion. The third prints the machine-id, which is not empty, because the cloud image ships pre-sealed. Leave the console with `Ctrl+]`.

The image needs no re-seal step. Fedora cloud images are distributed in a pre-sealed state: cloud-init is enabled, SSH keys are generated fresh at each boot and the machine-id is unique per boot cycle. A migrated VMware template is different, because you must seal it before you use it as a template.

## Step 3: Delete the validation VM

The validation VM was only a boot test. Stop and delete it.

```bash
virtctl stop fedora41-validation -n vm-golden-images
oc delete vm fedora41-validation -n vm-golden-images
```

## Step 4: Create the consumer namespace

The role binding that lets `tutorial-consumer` clone from `vm-golden-images` is already in Git. ArgoCD synced it in part 1. Its subject is the `default` service account of `tutorial-consumer`, so creating the namespace is all that is left.

```bash
oc create ns tutorial-consumer
oc get rolebinding allow-clone-from-golden-images -n vm-golden-images -o yaml | grep tutorial-consumer
```

The second command prints a line with `namespace: tutorial-consumer` under `subjects`.

## Step 5: Deploy the consumer VM

Edit [consumer/vm.yaml](#f-tutorials-gitops-golden-images-consumer-vm-yaml) to replace `AAAAB3_REPLACE_WITH_YOUR_KEY` with your SSH public key, then apply it. These fields matter:

- `instancetype` and `preference` name `fedora-small` and `fedora41-golden`. Both live in `vm-golden-images`, and KubeVirt supports cross-namespace references to them.
- `dataVolumeTemplates` tells CDI to clone the PVC `fedora41-base-v1` from `vm-golden-images` into a new PVC `tutorial-vm-rootdisk` in `tutorial-consumer`. The role binding from part 1 permits the clone.
- `cloudInitNoCloud` sets the hostname `tutorial-vm`, injects your SSH key at first boot and writes `Golden image clone successful` to `/var/log/clone-status.txt`. The file is the sentinel that shows the clone and the cloud-init run both worked.

On ODF with the Ceph RBD storage class, the CDI clone is copy-on-write at the Ceph layer. It completes almost at once regardless of image size, and only changed blocks are copied over time.

```bash
oc apply -f consumer/vm.yaml
```

## Step 6: Check the consumer VM

Wait for the VM to reach `Running`, then read its interface and sign in.

```bash
oc get vm tutorial-vm -n tutorial-consumer
oc get vmi tutorial-vm -n tutorial-consumer -o jsonpath='{.status.interfaces}' | jq .
virtctl ssh fedora@tutorial-vm -n tutorial-consumer
```

Inside the VM, run:

```bash
hostname
cat /etc/machine-id
cat /var/log/clone-status.txt
```

`hostname` prints `tutorial-vm`. `cat /etc/machine-id` prints a machine-id that cloud-init generated at first boot. Note it, because part 4 compares against it. The last command prints `Golden image clone successful`. Leave the SSH session.

The consumer VM is independent of the golden image. The PVC `fedora41-base-v1` in `vm-golden-images` is unchanged and available for more clones. The clone permission is managed from Git, and ArgoCD reverts any manual change to the role binding.

## Next steps

- Continue with [Rotate golden image versions through Git with ArgoCD](gitops-golden-images-4-version-rotation.md).
- To remove the consumer VM now, run `oc delete vm tutorial-vm -n tutorial-consumer` and `oc delete ns tutorial-consumer`.

## Where these come from

This page draws on the files in this folder. The source page cites no vendor URL.

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-tutorials-gitops-golden-images-consumer-validation-vm-yaml"></a>
### `consumer/validation-vm.yaml`

Save as `consumer/validation-vm.yaml`. In the repository it is `tutorials/gitops-golden-images/consumer/validation-vm.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: fedora41-validation
  namespace: vm-golden-images
spec:
  runStrategy: Always
  instancetype:
    kind: VirtualMachineInstancetype
    name: fedora-small
    inferFromVolume: false
  preference:
    kind: VirtualMachinePreference
    name: fedora41-golden
    inferFromVolume: false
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
          persistentVolumeClaim:
            claimName: fedora41-base-v1
```

<a id="f-tutorials-gitops-golden-images-consumer-vm-yaml"></a>
### `consumer/vm.yaml`

Save as `consumer/vm.yaml`. In the repository it is `tutorials/gitops-golden-images/consumer/vm.yaml`.

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: tutorial-vm
  namespace: tutorial-consumer
spec:
  instancetype:
    kind: VirtualMachineInstancetype
    name: fedora-small
    inferFromVolume: false
  preference:
    kind: VirtualMachinePreference
    name: fedora41-golden
    inferFromVolume: false
  runStrategy: Always
  dataVolumeTemplates:
    - metadata:
        name: tutorial-vm-rootdisk
      spec:
        source:
          pvc:
            namespace: vm-golden-images
            name: fedora41-base-v1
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
            name: tutorial-vm-rootdisk
        - name: cloudinitdisk
          cloudInitNoCloud:
            userData: |
              #cloud-config
              hostname: tutorial-vm
              ssh_authorized_keys:
                - ssh-rsa AAAAB3_REPLACE_WITH_YOUR_KEY user@workstation
              runcmd:
                - echo "Golden image clone successful" > /var/log/clone-status.txt
```
