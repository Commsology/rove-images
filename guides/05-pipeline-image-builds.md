# Automate golden image builds with OpenShift Pipelines

Create a Tekton pipeline that builds an Ubuntu golden image, tests it in a VM, publishes it to a registry and updates the cluster's boot source on a schedule.

By the end of this tutorial you will have:

- a service account and a role that let the pipeline manage data volumes and test VMs;
- four tasks (build, test, publish, update the data source) and a pipeline that runs them in order;
- a manual run, a weekly scheduled run and a Git-push trigger.

A golden image update in VMware depends on a person who logs in, patches the template VM, re-seals it and converts it back. A pipeline does the same work on a trigger: a schedule, a Git push or a webhook. It builds, tests, publishes and moves the boot source, and it leaves a record of each run.

![A trigger starts a Tekton pipeline in the golden-images namespace. Four tasks run in order: build with virt-customize, test with a temporary VM, publish to a registry with buildah, and update the DataSource. New VMs then clone the latest golden image.](images/05-pipeline-image-builds.drawio.svg)

The diagram shows the pipeline. Callout 1 is the service account and role (step 1). Callout 2 is the four tasks (steps 2 to 5). Callout 3 is the frame Pipeline golden-image-ubuntu (step 6). Callout 4 is the trigger: a manual run, CronJob or Git push (steps 7 to 9). Callout 5 is the registry (internal or external) that receives the image. The outer frame is the OpenShift cluster, with its golden-images namespace. Callout 6 is the DataSource that new VMs clone. Bold labels are created on this page. [Download the editable diagram](images/05-pipeline-image-builds.drawio.svg).

## Before you begin

- Read [Understand golden images in OpenShift Virtualization](01-golden-images.md).
- The OpenShift Pipelines operator, which is based on Tekton, is installed from OperatorHub.
- You have a container registry with push credentials: the internal registry or an external one such as Quay or Harbor.
- The `golden-images` namespace exists, with a PVC named `pipeline-workspace` for data shared between tasks.
- The Tekton CLI `tkn` is optional. It is useful for debugging.
- To use Packer instead of `virt-customize` in the build task, read [Build a Linux image with Packer for OpenShift Virtualization](04-packer-image-builds.md) first. Packer with KVM needs a privileged pod on a node that has `/dev/kvm`, so run it on bare metal workers or on nodes with nested virtualisation.

## Terms used in this tutorial

- **Tekton:** the Kubernetes pipeline engine that OpenShift Pipelines is based on.
- **Task:** a Tekton resource that runs one or more container steps.
- **Pipeline:** a Tekton resource that runs tasks in an order.
- **PipelineRun:** one execution of a pipeline.
- **Workspace:** storage that tasks in a pipeline share.
- **Tekton Triggers:** the components (EventListener, TriggerBinding, TriggerTemplate) that start a pipeline from an event.
- **virt-customize and virt-sparsify:** libguestfs tools that change a disk image offline and shrink it.
- **buildah:** a tool that builds container images without a daemon.
- **containerDisk image:** a container image that holds a qcow2 at `/disk/`.
- **DataSource:** a CDI resource that gives a disk a stable name. New VMs clone from it.

## Step 1: Create the service account, role and registry secret

The pipeline's service account needs permission to create data volumes and test VMs. [rbac.yaml](#f-manifests-guides-pipeline-rbac-yaml) defines a role `golden-image-pipeline` in the `golden-images` namespace and binds it to the service account `pipeline-sa`. The role allows:

- all of `get`, `list`, `create`, `update`, `patch` and `delete` on `datavolumes` and `datasources` in `cdi.kubevirt.io`;
- `get`, `list`, `create`, `update`, `delete` and `watch` on `virtualmachines` and `virtualmachineinstances`;
- `get`, `list`, `create` and `delete` on persistent volume claims.


The registry secret needs no rule, because Kubernetes mounts it into the task pod as a workspace.

The same file creates a separate service account, `golden-image-listener-sa`, for the Tekton Triggers event listener in step 9. The shared `pipeline-sa` holds no Tekton Triggers rights. The listener account has:

- a role `golden-image-listener` that allows `get`, `list` and `watch` on `eventlisteners`, `triggerbindings`, `triggertemplates`, `triggers` and `interceptors` in `triggers.tekton.dev`, and on ConfigMaps, allows `create` on `pipelineruns`, and allows `get` on the one secret `github-webhook-secret`, which the listener reads to check each GitHub delivery;
- a cluster role `golden-image-listener-interceptors` that allows `get`, `list` and `watch` on `clusterinterceptors`. The `github` and `cel` interceptors are cluster-scoped objects, so a namespaced role cannot cover them.

The file does not bind the listener to the roles `tekton-triggers-eventlistener-roles` and `tekton-triggers-eventlistener-clusterroles` that Tekton Triggers installs, because those roles are broader. Tekton's documentation names them but does not list the rules inside them. These rules are the listener's needs as stated by Tekton's documentation, and the listener has not been run on a cluster with this file. If the listener logs a `forbidden` error, add the missing rule to the role or cluster role.

Apply it and create the registry credentials secret:

```bash
oc apply -f rbac.yaml
oc create secret docker-registry registry-push-creds \
  --docker-server=registry.example.com \
  --docker-username=golden-image-pusher \
  --docker-password=<registry-password> \
  -n golden-images
```

Replace `<registry-password>` with the registry password. The publish task pushes the image with the credentials in this secret.

## Step 2: Create the build task

The build task downloads a vendor cloud image and customises it. Apply [task-build-golden-image.yaml](#f-manifests-guides-pipeline-task-build-golden-image-yaml). It has two steps:

- `download-base` runs in a `ubi-minimal` image and downloads the source image to `base.qcow2` in the `output` workspace.
- `customise` runs `virt-customize` in the `guest-tools` image. It installs `qemu-guest-agent`, `openssh-server`, `curl` and `vim`, enables the agent and SSH, sets `PermitRootLogin no`, truncates `/etc/machine-id` and runs `cloud-init clean --logs`. Then `virt-sparsify --in-place` shrinks the image and the file is renamed to `<image-name>.qcow2`.

The `customise` step runs with `privileged: true`, because libguestfs needs it to launch its appliance. In production, use a dedicated service account with a security context constraint that allows this. To build with Packer, replace this task with one that runs `packer build`.

## Step 3: Create the test task

The test task boots a VM from the new image and checks it, the automated version of starting the template VM to see that it works. Apply [task-test-golden-image.yaml](#f-manifests-guides-pipeline-task-test-golden-image-yaml). It has three steps:

- `upload-test-image` uploads the qcow2 as the DataVolume `<image-name>-test` with `virtctl image-upload`. The upload verifies the TLS certificate of the CDI upload proxy. The task takes the route of the proxy in the parameter `uploadproxy-url` (the pipeline default is a placeholder) and trusts the certificate authority in the ConfigMap `golden-image-upload-ca`, key `ca-bundle.crt`, which the task mounts and passes to `virtctl` in `SSL_CERT_FILE`.
- `boot-and-validate` creates a VM, waits for the VMI to be ready (300 seconds), waits up to 30 tries of 10 seconds for the `AgentConnected` condition to be `True`, and prints `status.guestOSInfo.id`. It exits with an error if the agent does not connect. It prints a warning if the guest OS information is empty.
- `cleanup-test` deletes the test VM and the test data volume.

Before the first run, set two values for your cluster. Find the route host with `oc get route cdi-uploadproxy -n openshift-cnv -o jsonpath='{.spec.host}'` and set the default of the pipeline parameter `uploadproxy-url` in `pipeline.yaml` to `https://` followed by that host, so that manual, scheduled and Git-triggered runs all use it. Then create the ConfigMap from the cluster's ingress certificate authority bundle, which signs the route certificate:

```bash
oc get configmap default-ingress-cert -n openshift-config-managed \
  -o jsonpath='{.data.ca-bundle\.crt}' > ca-bundle.crt
oc create configmap golden-image-upload-ca --from-file=ca-bundle.crt -n golden-images
```

If your route uses a different certificate, put the certificate authority that signed it in `ca-bundle.crt` instead. The task never sets `--insecure`, so an untrusted certificate fails the upload.

## Step 4: Create the publish task

The publish task packages the qcow2 as a container image and pushes it to the registry. Apply [task-publish-golden-image.yaml](#f-manifests-guides-pipeline-task-publish-golden-image-yaml). The `build-and-push` step uses `buildah` in a privileged container. It writes a Containerfile (`FROM scratch`, `ADD --chown=107:107 ... /disk/`), builds three tags and pushes them with the `.dockerconfigjson` from the `registry-credentials` workspace. The three tags name one image:

- `<registry>:<YYYY.MM.DD>`, a dated tag;
- `<registry>:latest`;
- `<registry>:<short id>`, a random 8-character identifier. It is not a Git SHA.

The task records the digest of the pushed image and returns it as the task result `image-digest`, in the form `sha256:<hash>`. The pipeline passes this result to the update-datasource task.

## Step 5: Create the update-datasource task

This task points the cluster's boot source at the new image. Apply [task-update-datasource.yaml](#f-manifests-guides-pipeline-task-update-datasource-yaml). The task takes the parameter `image-digest`, which the pipeline fills from the publish task result. The `update` step creates a DataVolume that imports `docker://<registry>@sha256:<hash>`, waits up to 600 seconds for phase `Succeeded`, then creates or updates a DataSource with the same name that points at the PVC. The import uses the digest, not the `:latest` tag, so the data source holds the image that the pipeline tested and published even if another build moves `:latest` in the meantime. New VMs that name that data source clone that image.

## Step 6: Create the pipeline

The pipeline runs the four tasks in order with `runAfter`. Apply [pipeline.yaml](#f-manifests-guides-pipeline-pipeline-yaml).

```bash
oc apply -f pipeline.yaml
```

- The parameters are `image-name` (`ubuntu-2404-golden`), `source-image-url` (the Ubuntu 24.04 cloud image), `registry-url` (`registry.example.com/golden/ubuntu-2404`), `disk-size` (`30Gi`) and `uploadproxy-url` (the upload proxy route from step 3). All have defaults.
- The workspaces are `shared-data` for the disk file and `registry-credentials` for the secret.
- The tasks run in this order: `build-image`, `test-image`, `publish-image`, `update-datasource`.

## Step 7: Run the pipeline by hand

Start a run with `tkn` and pass the parameters and workspaces. The option `-s pipeline-sa` runs it with the service account from step 1.

```bash
tkn pipeline start golden-image-ubuntu \
  -n golden-images \
  -s pipeline-sa \
  -p image-name=ubuntu-2404-golden \
  -p source-image-url="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img" \
  -p registry-url="registry.example.com/golden/ubuntu-2404" \
  -w name=shared-data,claimName=pipeline-workspace \
  -w name=registry-credentials,secret=registry-push-creds
```

Watch the run:

```bash
tkn pipelinerun list -n golden-images
tkn pipelinerun logs <pipelinerun-name> -f -n golden-images
tkn taskrun list -n golden-images
```

Replace `<pipelinerun-name>` with a name from the first command. Check that the DataSource `ubuntu-2404-golden` exists in `golden-images` when the run finishes.

## Step 8: Run the pipeline every week

A CronJob can start the pipeline on a schedule, the equivalent of patching the golden image every Monday. Apply [cronjob-weekly.yaml](#f-manifests-guides-pipeline-cronjob-weekly-yaml). Its cron schedule is `0 4 * * 1`, which is Monday at 04:00 UTC. It runs `tkn pipeline start golden-image-ubuntu` with the same parameters and workspaces. The CronJob pod runs as `pipeline-sa`, and the option `-s pipeline-sa` makes the PipelineRun that it creates run as `pipeline-sa` too. Without that option, the PipelineRun runs as the namespace default service account.

## Step 9: Start the pipeline on a Git push

If your Packer templates or provisioner scripts are in a Git repository, Tekton Triggers can start a build on each push to `main`. Apply [git-trigger.yaml](#f-manifests-guides-pipeline-git-trigger-yaml). It has three objects:

- The `EventListener` `golden-image-listener` receives GitHub `push` events. Its GitHub interceptor reads the secret `github-webhook-secret`, key `token`, and rejects any request whose signature does not match it. A CEL filter, `body.ref == 'refs/heads/main'`, passes only pushes to `main`.
- The `TriggerBinding` `golden-image-binding` reads the pushed commit (`body.after`) into the parameter `git-revision`.
- The `TriggerTemplate` `golden-image-trigger-template` creates a `PipelineRun` of `golden-image-ubuntu` that runs as `pipeline-sa` (`spec.taskRunTemplate.serviceAccountName`), with a 50 GiB `volumeClaimTemplate` for `shared-data` and the registry secret.

Before you apply the file, create the webhook secret with a random token:

```bash
TOKEN=$(openssl rand -hex 20)
oc create secret generic github-webhook-secret \
  --from-literal=token="$TOKEN" -n golden-images
echo "$TOKEN"
```

Expose the event listener's service to GitHub, and add it as a webhook in the repository. In the webhook settings, set **Content type** to `application/json` and set **Secret** to the same token that the command printed. Without the same value on both sides, the interceptor rejects every delivery.

## Monitor runs and send notifications

Add a `finally` task to the pipeline to notify on success or failure. This fragment calls a task named `send-notification` that you supply:

```yaml
finally:
  - name: notify
    taskRef:
      name: send-notification
    params:
      - name: message
        value: "Golden image pipeline $(context.pipelineRun.name): $(tasks.status)"
      - name: channel
        value: "#infra-alerts"
```

## Adapt the pipeline for Windows

The pipeline structure is the same. Only the build and test tasks differ.

- [task-build-golden-image-windows.yaml](#f-manifests-guides-pipeline-task-build-golden-image-windows-yaml) clones a Git repository of Packer templates and runs `packer build` in a privileged container that requests 10 GiB of memory and 4 CPUs. The `packer-dir` parameter defaults to `windows-2022`.
- In the test task, raise the VMI ready timeout to 600 seconds, check for the `QEMU-GA` service through the guest agent instead of SSH, and check that `guestOSInfo` reports `windows`.

## What the pipeline replaces

| Aspect | VMware (manual) | Tekton pipeline |
|---|---|---|
| Build trigger | An admin remembers, or a calendar reminder | Cron schedule, Git push or webhook |
| Build process | Interactive: log in, patch, seal, convert | Automated |
| Testing | Boot it and see if it works | Automated validation with pass or fail |
| Publishing | Convert the VM to a template in vCenter | Push to a registry and update the DataSource |
| Audit trail | vCenter events | PipelineRun logs, Git history and registry tags |
| Rollback | Restore from backup or a previous template | Re-tag a previous registry image |

The pipeline replaces the manual patch-and-seal cycle. It does not replace Packer or `virt-customize`, which are the build tools inside it. It does not replace cloud-init or sysprep, which still apply per-VM settings at deploy time. A `DataImportCron` can work alongside it or instead of the update task. Templates, instancetypes and preferences still define how VMs are made from the image.

## Next steps

- Delete the pipeline, tasks, CronJob and event listener when you no longer need them, and delete the `*-test` data volumes that a failed test run leaves behind.
- To build Windows images inside the cluster without a separate build machine, follow [Build a UEFI Windows golden image with Tekton pipelines](../tutorials/windows/windows-image-pipeline-uefi.md).

## Where these come from

- [Ubuntu 24.04 cloud image](https://cloud-images.ubuntu.com/noble/current/)

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-manifests-guides-pipeline-rbac-yaml"></a>
### `pipeline/rbac.yaml`

Save as `pipeline/rbac.yaml`. In the repository it is `manifests/guides/pipeline/rbac.yaml`.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: golden-image-pipeline
  namespace: golden-images
rules:
  # Create and manage DataVolumes
  - apiGroups: ["cdi.kubevirt.io"]
    resources: ["datavolumes", "datasources"]
    verbs: ["get", "list", "create", "update", "patch", "delete"]
  # Create and manage test VMs
  - apiGroups: ["kubevirt.io"]
    resources: ["virtualmachines", "virtualmachineinstances"]
    verbs: ["get", "list", "create", "update", "delete", "watch"]
  # Manage PVCs for workspace and images
  - apiGroups: [""]
    resources: ["persistentvolumeclaims"]
    verbs: ["get", "list", "create", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: golden-image-pipeline
  namespace: golden-images
subjects:
  - kind: ServiceAccount
    name: pipeline-sa
    namespace: golden-images
roleRef:
  kind: Role
  name: golden-image-pipeline
  apiGroup: rbac.authorization.k8s.io
---
# The event listener in git-trigger.yaml runs as its own service account, so
# that the shared pipeline-sa holds no Tekton Triggers rights.
apiVersion: v1
kind: ServiceAccount
metadata:
  name: golden-image-listener-sa
  namespace: golden-images
---
# Rights the event listener needs: watch its own Tekton Triggers objects,
# create the PipelineRun, and read the one GitHub webhook secret.
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: golden-image-listener
  namespace: golden-images
rules:
  - apiGroups: ["triggers.tekton.dev"]
    resources: ["eventlisteners", "triggerbindings", "triggertemplates", "triggers", "interceptors"]
    verbs: ["get", "list", "watch"]
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["tekton.dev"]
    resources: ["pipelineruns"]
    verbs: ["create"]
  - apiGroups: [""]
    resources: ["secrets"]
    resourceNames: ["github-webhook-secret"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: golden-image-listener
  namespace: golden-images
subjects:
  - kind: ServiceAccount
    name: golden-image-listener-sa
    namespace: golden-images
roleRef:
  kind: Role
  name: golden-image-listener
  apiGroup: rbac.authorization.k8s.io
---
# The github and cel interceptors are cluster interceptors, which are
# cluster-scoped objects, so reading them needs a cluster role. The trigger
# uses no cluster trigger binding.
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: golden-image-listener-interceptors
rules:
  - apiGroups: ["triggers.tekton.dev"]
    resources: ["clusterinterceptors"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: golden-image-listener-interceptors-golden-images
subjects:
  - kind: ServiceAccount
    name: golden-image-listener-sa
    namespace: golden-images
roleRef:
  kind: ClusterRole
  name: golden-image-listener-interceptors
  apiGroup: rbac.authorization.k8s.io
```

<a id="f-manifests-guides-pipeline-task-build-golden-image-yaml"></a>
### `pipeline/task-build-golden-image.yaml`

Save as `pipeline/task-build-golden-image.yaml`. In the repository it is `manifests/guides/pipeline/task-build-golden-image.yaml`.

```yaml
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: build-golden-image
  namespace: golden-images
spec:
  params:
    - name: image-name
    - name: source-image-url
    - name: disk-size
  workspaces:
    - name: output
  steps:
    - name: download-base
      image: registry.redhat.io/ubi9/ubi-minimal:latest
      script: |
        #!/bin/bash
        set -euo pipefail
        curl -L -o $(workspaces.output.path)/base.qcow2 \
          "$(params.source-image-url)"
        echo "Downloaded base image"

    - name: customise
      image: registry.redhat.io/rhel9/guest-tools:latest
      securityContext:
        privileged: true
      script: |
        #!/bin/bash
        set -euo pipefail

        virt-customize -a $(workspaces.output.path)/base.qcow2 \
          --install qemu-guest-agent,openssh-server,curl,vim \
          --run-command 'systemctl enable qemu-guest-agent' \
          --run-command 'systemctl enable ssh' \
          --run-command 'sed -i "s/^#*PermitRootLogin.*/PermitRootLogin no/" /etc/ssh/sshd_config' \
          --truncate /etc/machine-id \
          --run-command 'cloud-init clean --logs'

        # Sparsify to reduce image size
        virt-sparsify --in-place $(workspaces.output.path)/base.qcow2

        mv $(workspaces.output.path)/base.qcow2 \
           $(workspaces.output.path)/$(params.image-name).qcow2

        echo "Customisation complete"
```

<a id="f-manifests-guides-pipeline-task-test-golden-image-yaml"></a>
### `pipeline/task-test-golden-image.yaml`

Save as `pipeline/task-test-golden-image.yaml`. In the repository it is `manifests/guides/pipeline/task-test-golden-image.yaml`.

```yaml
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: test-golden-image
  namespace: golden-images
spec:
  params:
    - name: image-name
    - name: uploadproxy-url
      description: Route of the CDI upload proxy, for example https://cdi-uploadproxy-openshift-cnv.apps.<cluster-domain>
  workspaces:
    - name: data
  volumes:
    - name: upload-ca
      configMap:
        name: golden-image-upload-ca
  steps:
    - name: upload-test-image
      image: registry.redhat.io/container-native-virtualization/virtctl-rhel9:latest
      env:
        # Trust the cluster CA that signs the upload proxy route.
        - name: SSL_CERT_FILE
          value: /etc/upload-ca/ca-bundle.crt
      volumeMounts:
        - name: upload-ca
          mountPath: /etc/upload-ca
          readOnly: true
      script: |
        #!/bin/bash
        set -euo pipefail

        IMAGE_PATH="$(workspaces.data.path)/$(params.image-name).qcow2"
        DV_NAME="$(params.image-name)-test"

        # Upload the image as a DataVolume
        virtctl image-upload dv "$DV_NAME" \
          --size=30Gi \
          --image-path="$IMAGE_PATH" \
          --uploadproxy-url="$(params.uploadproxy-url)" \
          --namespace=golden-images

        echo "Test image uploaded as DV: $DV_NAME"

    - name: boot-and-validate
      image: bitnami/kubectl:latest
      script: |
        #!/bin/bash
        set -euo pipefail

        VM_NAME="$(params.image-name)-test-vm"
        NAMESPACE="golden-images"

        # Create a test VM
        cat <<EOF | kubectl apply -f -
        apiVersion: kubevirt.io/v1
        kind: VirtualMachine
        metadata:
          name: $VM_NAME
          namespace: $NAMESPACE
        spec:
          running: true
          template:
            spec:
              domain:
                cpu:
                  cores: 2
                memory:
                  guest: 2Gi
                devices:
                  disks:
                    - name: rootdisk
                      disk:
                        bus: virtio
              volumes:
                - name: rootdisk
                  dataVolume:
                    name: $(params.image-name)-test
        EOF

        # Wait for the VM to be ready
        echo "Waiting for VM to start..."
        kubectl wait --for=condition=Ready vmi/$VM_NAME \
          -n $NAMESPACE --timeout=300s

        # Wait for guest agent to report in
        echo "Waiting for guest agent..."
        for i in $(seq 1 30); do
          GA_STATUS=$(kubectl get vmi $VM_NAME -n $NAMESPACE \
            -o jsonpath='{.status.conditions[?(@.type=="AgentConnected")].status}' 2>/dev/null)
          if [ "$GA_STATUS" = "True" ]; then
            echo "Guest agent connected"
            break
          fi
          if [ "$i" -eq 30 ]; then
            echo "ERROR: Guest agent did not connect within timeout"
            exit 1
          fi
          sleep 10
        done

        # Verify guest OS info is reported
        OS_INFO=$(kubectl get vmi $VM_NAME -n $NAMESPACE \
          -o jsonpath='{.status.guestOSInfo.id}')
        echo "Guest OS: $OS_INFO"

        if [ -z "$OS_INFO" ]; then
          echo "WARNING: Guest OS info not reported"
        fi

        echo "Validation passed"

    - name: cleanup-test
      image: bitnami/kubectl:latest
      script: |
        #!/bin/bash
        set -euo pipefail

        VM_NAME="$(params.image-name)-test-vm"
        NAMESPACE="golden-images"

        # Delete the test VM and its DV
        kubectl delete vm $VM_NAME -n $NAMESPACE --wait=true
        kubectl delete dv $(params.image-name)-test -n $NAMESPACE --wait=true

        echo "Test resources cleaned up"
```

<a id="f-manifests-guides-pipeline-task-publish-golden-image-yaml"></a>
### `pipeline/task-publish-golden-image.yaml`

Save as `pipeline/task-publish-golden-image.yaml`. In the repository it is `manifests/guides/pipeline/task-publish-golden-image.yaml`.

```yaml
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: publish-golden-image
  namespace: golden-images
spec:
  params:
    - name: image-name
    - name: registry-url
  results:
    - name: image-digest
      description: Digest (sha256:...) of the image pushed to the registry
  workspaces:
    - name: data
    - name: registry-credentials
  steps:
    - name: build-and-push
      image: quay.io/buildah/stable:latest
      securityContext:
        privileged: true
      script: |
        #!/bin/bash
        set -euo pipefail

        WORK="$(workspaces.data.path)"
        REGISTRY="$(params.registry-url)"
        DATE_TAG=$(date +%Y.%m.%d)
        SHORT_SHA=$(head -c 8 /proc/sys/kernel/random/uuid | tr -d '-')

        # Create a minimal Containerfile
        cat > "$WORK/Containerfile" <<EOF
        FROM scratch
        ADD --chown=107:107 $(params.image-name).qcow2 /disk/
        EOF

        # Build
        buildah bud -t "$REGISTRY:$DATE_TAG" \
          -t "$REGISTRY:latest" \
          -t "$REGISTRY:$SHORT_SHA" \
          -f "$WORK/Containerfile" "$WORK"

        # Push all tags; the first push records the image digest
        AUTHFILE="$(workspaces.registry-credentials.path)/.dockerconfigjson"

        buildah push --authfile "$AUTHFILE" \
          --digestfile "$WORK/image-digest" "$REGISTRY:$DATE_TAG"
        buildah push --authfile "$AUTHFILE" "$REGISTRY:latest"
        buildah push --authfile "$AUTHFILE" "$REGISTRY:$SHORT_SHA"

        # Emit the digest as the task result, without a trailing newline
        tr -d '\n' < "$WORK/image-digest" > "$(results.image-digest.path)"

        echo "Published: $REGISTRY@$(cat "$(results.image-digest.path)") ($DATE_TAG, latest, $SHORT_SHA)"
```

<a id="f-manifests-guides-pipeline-task-update-datasource-yaml"></a>
### `pipeline/task-update-datasource.yaml`

Save as `pipeline/task-update-datasource.yaml`. In the repository it is `manifests/guides/pipeline/task-update-datasource.yaml`.

```yaml
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: update-datasource
  namespace: golden-images
spec:
  params:
    - name: image-name
    - name: registry-url
    - name: disk-size
    - name: image-digest
      description: Digest (sha256:...) of the tested and published image
  steps:
    - name: update
      image: bitnami/kubectl:latest
      script: |
        #!/bin/bash
        set -euo pipefail

        NAMESPACE="golden-images"
        DV_NAME="$(params.image-name)"
        REGISTRY="$(params.registry-url)"

        # Import the published image by digest, so the data source holds exactly the image that was tested
        cat <<EOF | kubectl apply -f -
        apiVersion: cdi.kubevirt.io/v1beta1
        kind: DataVolume
        metadata:
          name: $DV_NAME
          namespace: $NAMESPACE
        spec:
          source:
            registry:
              url: "docker://$REGISTRY@$(params.image-digest)"
          storage:
            resources:
              requests:
                storage: $(params.disk-size)
        EOF

        # Wait for import to complete
        echo "Waiting for DataVolume import..."
        kubectl wait --for=jsonpath='{.status.phase}'=Succeeded \
          dv/$DV_NAME -n $NAMESPACE --timeout=600s

        # Create or update the DataSource
        cat <<EOF | kubectl apply -f -
        apiVersion: cdi.kubevirt.io/v1beta1
        kind: DataSource
        metadata:
          name: $DV_NAME
          namespace: $NAMESPACE
        spec:
          source:
            pvc:
              name: $DV_NAME
              namespace: $NAMESPACE
        EOF

        echo "DataSource $DV_NAME updated — new VMs will use image $(params.image-digest)"
```

<a id="f-manifests-guides-pipeline-pipeline-yaml"></a>
### `pipeline/pipeline.yaml`

Save as `pipeline/pipeline.yaml`. In the repository it is `manifests/guides/pipeline/pipeline.yaml`.

```yaml
apiVersion: tekton.dev/v1
kind: Pipeline
metadata:
  name: golden-image-ubuntu
  namespace: golden-images
spec:
  params:
    - name: image-name
      type: string
      default: "ubuntu-2404-golden"
    - name: source-image-url
      type: string
      default: "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"
    - name: registry-url
      type: string
      default: "registry.example.com/golden/ubuntu-2404"
    - name: disk-size
      type: string
      default: "30Gi"
    - name: uploadproxy-url
      type: string
      default: "https://cdi-uploadproxy-openshift-cnv.apps.cluster.example.com"
  workspaces:
    - name: shared-data
    - name: registry-credentials
  tasks:
    - name: build-image
      taskRef:
        name: build-golden-image
      params:
        - name: image-name
          value: $(params.image-name)
        - name: source-image-url
          value: $(params.source-image-url)
        - name: disk-size
          value: $(params.disk-size)
      workspaces:
        - name: output
          workspace: shared-data

    - name: test-image
      taskRef:
        name: test-golden-image
      params:
        - name: image-name
          value: $(params.image-name)
        - name: uploadproxy-url
          value: $(params.uploadproxy-url)
      workspaces:
        - name: data
          workspace: shared-data
      runAfter:
        - build-image

    - name: publish-image
      taskRef:
        name: publish-golden-image
      params:
        - name: image-name
          value: $(params.image-name)
        - name: registry-url
          value: $(params.registry-url)
      workspaces:
        - name: data
          workspace: shared-data
        - name: registry-credentials
          workspace: registry-credentials
      runAfter:
        - test-image

    - name: update-datasource
      taskRef:
        name: update-datasource
      params:
        - name: image-name
          value: $(params.image-name)
        - name: registry-url
          value: $(params.registry-url)
        - name: disk-size
          value: $(params.disk-size)
        - name: image-digest
          value: $(tasks.publish-image.results.image-digest)
      runAfter:
        - publish-image
```

<a id="f-manifests-guides-pipeline-cronjob-weekly-yaml"></a>
### `pipeline/cronjob-weekly.yaml`

Save as `pipeline/cronjob-weekly.yaml`. In the repository it is `manifests/guides/pipeline/cronjob-weekly.yaml`.

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: golden-image-ubuntu-weekly
  namespace: golden-images
spec:
  schedule: "0 4 * * 1"    # Monday 04:00 UTC
  jobTemplate:
    spec:
      template:
        spec:
          serviceAccountName: pipeline-sa
          containers:
            - name: trigger
              image: registry.redhat.io/openshift-pipelines/pipelines-cli-tkn-rhel8:latest
              command:
                - tkn
              args:
                - pipeline
                - start
                - golden-image-ubuntu
                - -s
                - pipeline-sa
                - -n
                - golden-images
                - -p
                - image-name=ubuntu-2404-golden
                - -p
                - source-image-url=https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
                - -p
                - registry-url=registry.example.com/golden/ubuntu-2404
                - -w
                - name=shared-data,claimName=pipeline-workspace
                - -w
                - name=registry-credentials,secret=registry-push-creds
          restartPolicy: OnFailure
```

<a id="f-manifests-guides-pipeline-git-trigger-yaml"></a>
### `pipeline/git-trigger.yaml`

Save as `pipeline/git-trigger.yaml`. In the repository it is `manifests/guides/pipeline/git-trigger.yaml`.

```yaml
apiVersion: triggers.tekton.dev/v1beta1
kind: EventListener
metadata:
  name: golden-image-listener
  namespace: golden-images
spec:
  serviceAccountName: golden-image-listener-sa
  triggers:
    - name: on-push
      interceptors:
        - ref:
            name: github
          params:
            - name: secretRef
              value:
                secretName: github-webhook-secret
                secretKey: token
            - name: eventTypes
              value: ["push"]
        - ref:
            name: cel
          params:
            - name: filter
              value: "body.ref == 'refs/heads/main'"
      bindings:
        - ref: golden-image-binding
      template:
        ref: golden-image-trigger-template
---
apiVersion: triggers.tekton.dev/v1beta1
kind: TriggerBinding
metadata:
  name: golden-image-binding
  namespace: golden-images
spec:
  params:
    - name: git-revision
      value: $(body.after)
---
apiVersion: triggers.tekton.dev/v1beta1
kind: TriggerTemplate
metadata:
  name: golden-image-trigger-template
  namespace: golden-images
spec:
  params:
    - name: git-revision
  resourcetemplates:
    - apiVersion: tekton.dev/v1
      kind: PipelineRun
      metadata:
        generateName: golden-image-ubuntu-
      spec:
        pipelineRef:
          name: golden-image-ubuntu
        taskRunTemplate:
          serviceAccountName: pipeline-sa
        params:
          - name: image-name
            value: ubuntu-2404-golden
          - name: registry-url
            value: registry.example.com/golden/ubuntu-2404
        workspaces:
          - name: shared-data
            volumeClaimTemplate:
              spec:
                accessModes: ["ReadWriteOnce"]
                resources:
                  requests:
                    storage: 50Gi
          - name: registry-credentials
            secret:
              secretName: registry-push-creds
```

<a id="f-manifests-guides-pipeline-task-build-golden-image-windows-yaml"></a>
### `pipeline/task-build-golden-image-windows.yaml`

Save as `pipeline/task-build-golden-image-windows.yaml`. In the repository it is `manifests/guides/pipeline/task-build-golden-image-windows.yaml`.

```yaml
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: build-golden-image-windows
  namespace: golden-images
spec:
  params:
    - name: image-name
    - name: packer-repo
      default: "https://git.example.com/infra/golden-images.git"
    - name: packer-dir
      default: "windows-2022"
  workspaces:
    - name: output
  steps:
    - name: clone-packer-source
      image: alpine/git:latest
      script: |
        #!/bin/sh
        git clone $(params.packer-repo) /workspace/source

    - name: packer-build
      image: hashicorp/packer:latest
      workingDir: /workspace/source/$(params.packer-dir)
      securityContext:
        privileged: true    # Required for KVM access
      script: |
        #!/bin/sh
        set -euo pipefail
        packer init .
        packer build -var "vm_name=$(params.image-name).qcow2" .
        cp output-*/$(params.image-name).qcow2 $(workspaces.output.path)/
        echo "Packer build complete"
      resources:
        requests:
          memory: 10Gi      # Windows builds need more memory
          cpu: 4
```
