# Rotate golden image versions through Git with ArgoCD

Publish a version 2 golden image, move the consumer VM to it and retire version 1, all through Git commits that ArgoCD syncs.

This is part 4 of 4 in the series "Manage golden images with GitOps". Time: 40 minutes. By the end of this tutorial you will have:

- a v2 image `fedora41-base-v2` with `image-status: current`, boot-tested;
- the consumer VM `tutorial-vm` re-cloned from v2, with a new machine-id;
- v1 retired through a label change, a check for consumers and a removal from Git;
- every series resource removed, if you run the clean-up.

You do not edit the DataVolumes with `oc`. ArgoCD is the change agent for the images throughout. The consumer VM is the exception, because it is a workload resource.

![Two Git commits change the images folder. ArgoCD creates the DataVolume fedora41-base-v2 next to v1, relabels v1 as previous, and later prunes v1. The consumer VM tutorial-vm in tutorial-consumer is stopped, loses its root disk, and clones v2 on its next start.](images/gitops-4-version-rotation.drawio.svg)

The diagram shows the result. Callout 1 is the two commits to images/fedora41 that publish v2 and relabel v1 (steps 1 to 5). Callout 2 is the validation VM, the boot test of v2 (step 6). Callout 3 is the consumer VM re-cloned from v2 (step 7). Callout 4 is the removal of v1 from Git and from the cluster (step 8). Grey items are from parts 1 to 3. The frames are the Git repository, the ROKS cluster, the vm-golden-images namespace and the tutorial-consumer namespace. [Download the editable diagram](images/gitops-4-version-rotation.drawio.svg).

## Before you begin

- Part 3 is done: [Clone a golden image into a consumer VM with ArgoCD](gitops-golden-images-3-consumer-vm.md). The VM `tutorial-vm` runs from a clone of `fedora41-base-v1`, and you noted its machine-id.
- You can push to the Git repository from part 1.

## Terms used in this tutorial

- **Version rotation:** publishing a new image version, moving consumers to it and retiring the old one.
- **image-status label:** the label on each DataVolume. Its values in this tutorial are `current`, `previous` and `deprecated`.
- **Prune:** the ArgoCD setting that deletes cluster resources that are no longer in Git. The application from part 1 has it on.
- **Garbage collection:** Kubernetes deletes a PVC after the DataVolume that owns it is deleted.
- **dataVolumeTemplates:** the part of a VM definition that creates the VM's disk, here by cloning a PVC.
- **Merge patch:** an `oc patch` type that changes only the fields you give.

## Step 1: Keep v1 under a new file name

Git needs both versions at once, so keep v1 in its own file. Copy `golden-images/images/fedora41/datavolume.yaml` to `golden-images/images/fedora41/datavolume-v1.yaml`. In the copy, change the `image-status` label from `current` to `previous`. Leave the name `fedora41-base-v1` and everything else unchanged.

```yaml
metadata:
  name: fedora41-base-v1
  labels:
    os-family: linux
    image-status: previous
```

## Step 2: Describe v2

In `golden-images/images/fedora41/datavolume.yaml`, change `metadata.name` from `fedora41-base-v1` to `fedora41-base-v2` and keep `image-status: current`. The source URL, the storage class and the 10 Gi request stay the same. The result matches [datavolume.yaml](#f-tutorials-gitops-golden-images-golden-images-images-fedora41-datavolume-yaml) in this folder.

## Step 3: Register both files in Kustomize

Replace `golden-images/images/fedora41/kustomization.yaml` so that it lists both DataVolume files, as in [kustomization-with-v1.yaml](#f-tutorials-gitops-golden-images-golden-images-images-fedora41-kustomization-with-v1-yaml). The `resources` list is `datavolume.yaml`, `datavolume-v1.yaml`, `instancetype.yaml` and `preference.yaml`.

## Step 4: Commit and push

```bash
git add golden-images/images/fedora41/
git commit -m "feat: publish Fedora 41 golden image v2 - retain v1 as previous"
git push origin main
```

## Step 5: Check that ArgoCD synced v2

ArgoCD syncs the new Kustomize output. CDI imports v2 while v1 stays on the cluster.

```bash
oc get dv -n vm-golden-images
```

The list shows two DataVolumes. `fedora41-base-v1` is `Succeeded`. `fedora41-base-v2` goes from `ImportInProgress` to `Succeeded` in 1 to 3 minutes. Check the labels:

```bash
oc get pvc -n vm-golden-images -l image-status=current
oc get pvc -n vm-golden-images -l image-status=previous
oc get dv fedora41-base-v2 -n vm-golden-images -o jsonpath='{.status.phase}'
```

The first command lists the v2 PVC. The second lists the v1 PVC. The third prints `Succeeded`. Wait for it before step 6.

## Step 6: Boot-test v2

Test v2 the way you tested v1, before you move any consumer. Copy [consumer/validation-vm.yaml](#f-tutorials-gitops-golden-images-consumer-validation-vm-yaml) to `validation-vm-v2.yaml`. In the copy, change `metadata.name` to `fedora41-v2-validation` and `claimName` to `fedora41-base-v2`. Apply it, wait for the VMI and open the console.

```bash
oc apply -f validation-vm-v2.yaml
oc get vmi -n vm-golden-images -w
virtctl console fedora41-v2-validation -n vm-golden-images
```

Inside the VM run `lspci | grep -i virtio`, `cloud-init status` and `cat /etc/machine-id`. They give the same kinds of result as in part 3. Leave with `Ctrl+]`, then delete the VM:

```bash
virtctl stop fedora41-v2-validation -n vm-golden-images
oc delete vm fedora41-v2-validation -n vm-golden-images
```

## Step 7: Move the consumer VM to v2

Moving needs three changes: stop the VM, delete its root disk (the v1 clone) and point its definition at v2. The VM then clones v2 when it starts.

```bash
virtctl stop tutorial-vm -n tutorial-consumer
oc delete pvc tutorial-vm-rootdisk -n tutorial-consumer
```

Deleting the PVC forces a fresh clone from the new source. Then patch `dataVolumeTemplates` to clone `fedora41-base-v2`:

```bash
oc patch vm tutorial-vm -n tutorial-consumer --type merge --patch '
spec:
  dataVolumeTemplates:
    - metadata:
        name: tutorial-vm-rootdisk
      spec:
        source:
          pvc:
            namespace: vm-golden-images
            name: fedora41-base-v2
        storage:
          storageClassName: ocs-storagecluster-ceph-rbd-virtualization
          resources:
            requests:
              storage: 10Gi
'
virtctl start tutorial-vm -n tutorial-consumer
```

CDI clones `fedora41-base-v2` into a new `tutorial-vm-rootdisk` in `tutorial-consumer`. Wait for the VM to be `Running`, then sign in and check its identity.

```bash
virtctl ssh fedora@tutorial-vm -n tutorial-consumer
```

Inside the VM run `hostname`, `cat /etc/machine-id` and `cat /var/log/clone-status.txt`. The hostname is `tutorial-vm`. The machine-id differs from the one you noted in part 3. The file contains `Golden image clone successful`.

## Step 8: Retire v1

Retirement takes two commits with a check between them. First, mark v1 as deprecated. In `golden-images/images/fedora41/datavolume-v1.yaml` change `image-status: previous` to `image-status: deprecated`.

```bash
git add golden-images/images/fedora41/datavolume-v1.yaml
git commit -m "chore: mark fedora41-base-v1 as deprecated"
git push origin main
```

Then check that no VM still uses v1:

```bash
oc get vm -A -o yaml | grep fedora41-base-v1
```

The command prints nothing when no VM references v1. If it prints anything, do not go on. Find the VM and move it to v2 first.

For the second commit, delete `datavolume-v1.yaml` and restore `golden-images/images/fedora41/kustomization.yaml` to the v2-only list of `datavolume.yaml`, `instancetype.yaml` and `preference.yaml`, as in [kustomization.yaml](#f-tutorials-gitops-golden-images-golden-images-images-fedora41-kustomization-yaml).

```bash
git rm golden-images/images/fedora41/datavolume-v1.yaml
git add golden-images/images/fedora41/kustomization.yaml
git commit -m "chore: retire fedora41-base-v1 - remove from GitOps management"
git push origin main
```

The application has `prune: true`, so ArgoCD deletes the `fedora41-base-v1` DataVolume from the cluster. CDI removes the DataVolume, and the PVC behind it is garbage-collected shortly after. Confirm that only v2 remains:

```bash
oc get pvc -n vm-golden-images
```

The list shows only `fedora41-base-v2`. v2 is now the only golden image in `vm-golden-images`.

## Clean up

Delete the series resources in this order.

```bash
oc delete vm tutorial-vm -n tutorial-consumer
oc delete ns tutorial-consumer
oc delete application golden-images -n openshift-gitops
oc get ns vm-golden-images
```

Deleting the application removes everything it synced, because prune is on: the namespace, the PVCs, the role binding and the quota. The last command returns `NotFound` once the namespace is gone. On one ROVS cluster, deleting an ArgoCD application also deleted the namespaces and VMs it had created, even a VM marked `Prune=false`, so check the application's target namespaces before you delete it.

To remove the operator as well:

```bash
oc delete subscription openshift-gitops-operator -n openshift-operators
oc delete csv -n openshift-operators -l operators.coreos.com/openshift-gitops-operator.openshift-operators=
```

The Git repository stays. You can keep it as a starting point.

## Next steps

- Add Windows golden images with the sysprep ConfigMap pattern. See [Build a UEFI Windows golden image with Tekton pipelines](../windows/windows-image-pipeline-uefi.md).
- Add images that MTV migrated. Replace `source: http` with `source: pvc` after an MTV cold migration lands a PVC. See [Import VMware templates with MTV in OpenShift Virtualization](../../guides/02-mtv-template-migration.md).
- Add an alert for DataVolumes that stay in `ImportInProgress`. A `PrometheusRule` that watches for them is the simplest way.

## Where these come from

This page draws on the files in this folder. The source page cites no vendor URL.

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-tutorials-gitops-golden-images-golden-images-images-fedora41-datavolume-yaml"></a>
### `golden-images/images/fedora41/datavolume.yaml`

Save as `golden-images/images/fedora41/datavolume.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/images/fedora41/datavolume.yaml`.

```yaml
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: fedora41-base-v2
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

<a id="f-tutorials-gitops-golden-images-golden-images-images-fedora41-kustomization-with-v1-yaml"></a>
### `golden-images/images/fedora41/kustomization-with-v1.yaml`

Save as `golden-images/images/fedora41/kustomization-with-v1.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/images/fedora41/kustomization-with-v1.yaml`.

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - datavolume.yaml
  - datavolume-v1.yaml
  - instancetype.yaml
  - preference.yaml
```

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
