# Set up OpenShift GitOps for golden images on ROKS

Install the OpenShift GitOps operator on a ROKS cluster, connect ArgoCD to a Git repository and sync a namespace with its access rules and storage quota.

This is part 1 of 4 in the series "Manage golden images with GitOps". Time: 30 minutes. By the end of this tutorial you will have:

- the OpenShift GitOps operator and its ArgoCD instance running in `openshift-gitops`;
- a Git repository with a Kustomize layout for golden images;
- an ArgoCD application named `golden-images` that syncs the repository to the cluster;
- the namespace `vm-golden-images` with a cluster role, a role binding and a storage quota, all managed from Git.

Parts 2 to 4 build on this one:

1. Set up OpenShift GitOps for golden images on ROKS (this page).
2. [Import a Fedora golden image with ArgoCD on ROKS](gitops-golden-images-2-first-image.md).
3. [Clone a golden image into a consumer VM with ArgoCD](gitops-golden-images-3-consumer-vm.md).
4. [Rotate golden image versions through Git with ArgoCD](gitops-golden-images-4-version-rotation.md).

The series is for platform engineers who manage OpenShift Virtualization golden images through Git. After part 1, the Git repository is the single source of truth for the namespace. ArgoCD reverts any manual change to these resources.

![The OpenShift GitOps operator in openshift-operators runs an ArgoCD instance in openshift-gitops. The golden-images Application reads the golden-images folder of a Git repository and creates the vm-golden-images namespace, a cluster role, a role binding and a resource quota.](images/gitops-1-foundation.drawio.svg)

The diagram shows the cluster after this part. Callout 1 is the operator subscription and the ArgoCD instance (step 1). Callout 2 is the Git repository (step 2). Callout 3 is the ArgoCD application (step 3). Callout 4 is the namespace, cluster role, role binding and resource quota, created by the first sync (step 4). The frames are the Git repository, the ROKS cluster, the openshift-gitops namespace and the vm-golden-images namespace. [Download the editable diagram](images/gitops-1-foundation.drawio.svg).

## Before you begin

- A ROKS VPC cluster runs OpenShift 4.20 or later.
- The OpenShift Virtualization operator is installed.
- OpenShift Data Foundation (ODF) is installed, and the `ocs-storagecluster-ceph-rbd-virtualization` storage class exists.
- `oc` and `virtctl` are signed in to the cluster.
- You have a Git repository that you control, on GitHub, GitLab or Bitbucket. The series creates its content.
- `kustomize` is installed, or you use `oc apply -k`, which includes it.

## Terms used in this tutorial

- **GitOps:** a way of working where Git holds the desired state of the cluster and a controller applies it.
- **OpenShift GitOps:** the Red Hat operator that installs ArgoCD.
- **ArgoCD:** the controller that compares a Git repository with the cluster and syncs the differences.
- **Application:** the ArgoCD resource that links a Git path to a cluster namespace.
- **Kustomize:** a tool that builds Kubernetes manifests from folders of YAML files and a `kustomization.yaml` in each.
- **Self-heal:** the ArgoCD setting that reverts manual changes in the cluster.
- **Prune:** the ArgoCD setting that deletes cluster resources that are no longer in Git.
- **Golden image:** a configured disk that new VMs clone.
- **ClusterRole and RoleBinding:** the Kubernetes objects that define a set of permissions and grant them in a namespace.
- **ResourceQuota:** a limit on what a namespace can use.

## Step 1: Install the OpenShift GitOps operator

The operator installs from a `Subscription`. It also bootstraps an ArgoCD instance in the `openshift-gitops` namespace. Apply [argocd/subscription.yaml](#f-tutorials-gitops-golden-images-argocd-subscription-yaml). It names the package `openshift-gitops-operator`, the channel `latest`, the catalog source `redhat-operators` and automatic install plan approval.

```bash
oc apply -f argocd/subscription.yaml
```

Wait 2 to 3 minutes, then check the operator, the ArgoCD pods and the ArgoCD address.

```bash
oc get csv -n openshift-operators | grep gitops
oc get pods -n openshift-gitops
oc get route openshift-gitops-server -n openshift-gitops -o jsonpath='{.spec.host}'
```

The first command lists `openshift-gitops-operator.v<version>` with the phase `Succeeded`. The second lists the ArgoCD component pods in the `Running` state. The third prints the ArgoCD host name. Open it in a browser. You can sign in with your OpenShift credentials through the SSO button.

## Step 2: Create the Git repository content

The repository holds the namespace, its access rules and, from part 2, the images. Create this layout in your repository. Every file except the image files that parts 2 and 4 add is printed in [Files used in this page](#files-used-in-this-page).

```text
golden-images/
  base/
    namespace.yaml
    rbac/
      clone-source-clusterrole.yaml
      clone-source-rolebinding.yaml
    resource-quota.yaml
    kustomization.yaml
  images/
    kustomization.yaml
  kustomization.yaml
```

Create each file from its source:

| File | What it holds |
|---|---|
| [kustomization.yaml](#f-tutorials-gitops-golden-images-golden-images-kustomization-yaml) | Lists `base` and `images` as the resources to build |
| [base/kustomization.yaml](#f-tutorials-gitops-golden-images-golden-images-base-kustomization-yaml) | Lists the namespace, the two RBAC files and the quota |
| [base/namespace.yaml](#f-tutorials-gitops-golden-images-golden-images-base-namespace-yaml) | The namespace `vm-golden-images` with the label `purpose: golden-images` |
| [base/rbac/clone-source-clusterrole.yaml](#f-tutorials-gitops-golden-images-golden-images-base-rbac-clone-source-clusterrole-yaml) | The cluster role `golden-image-clone-source`, which allows `create` on `datavolumes/source` in `cdi.kubevirt.io` |
| [base/rbac/clone-source-rolebinding.yaml](#f-tutorials-gitops-golden-images-golden-images-base-rbac-clone-source-rolebinding-yaml) | A role binding in `vm-golden-images` that gives the `default` service account of the `tutorial-consumer` namespace that cluster role |
| [base/resource-quota.yaml](#f-tutorials-gitops-golden-images-golden-images-base-resource-quota-yaml) | A quota named `golden-image-storage` that limits `requests.storage` to 500 Gi |

The permission `create` on `datavolumes/source` is what lets CDI clone a PVC out of `vm-golden-images`. The `tutorial-consumer` namespace does not exist yet. Part 3 creates it.

`images/kustomization.yaml` has `resources: []` for now, because part 2 adds the images:

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources: []
```

Commit and push the repository:

```bash
git init
git add .
git commit -m "feat: scaffold golden-images GitOps repo - base infrastructure"
git remote add origin https://github.com/<your-org>/golden-images.git
git push -u origin main
```

## Step 3: Create the ArgoCD application

The application tells ArgoCD which Git path to sync and where to put it. Edit [argocd/application.yaml](#f-tutorials-gitops-golden-images-argocd-application-yaml) and replace `REPLACE_WITH_YOUR_ORG` in `repoURL` with your GitHub organisation or user name. These fields matter:

- `source.repoURL`, `targetRevision: main` and `path: golden-images` select the repository, branch and folder.
- `destination.server` is `https://kubernetes.default.svc`, the cluster that ArgoCD runs in, and `destination.namespace` is `vm-golden-images`.
- `syncPolicy.automated.prune: true` deletes cluster resources that you remove from Git.
- `syncPolicy.automated.selfHeal: true` reverts manual changes in the cluster.
- `syncOptions: CreateNamespace=true` creates the namespace if it is missing.

If the repository is private, add credentials first. In the ArgoCD UI, go to **Settings > Repositories** and add the repository address with a personal access token. Or use the ArgoCD CLI: `argocd repo add https://github.com/<your-org>/golden-images.git --username <user> --password <token>`.

```bash
oc apply -f argocd/application.yaml
```

ArgoCD detects the application and starts the first sync at once.

## Step 4: Check the sync

Wait 30 to 60 seconds for the first sync. Then check each resource.

```bash
oc get application golden-images -n openshift-gitops
oc get ns vm-golden-images --show-labels
oc get clusterrole golden-image-clone-source
oc get rolebinding allow-clone-from-golden-images -n vm-golden-images
oc get resourcequota golden-image-storage -n vm-golden-images
```

The first command shows `Synced` for the sync status and `Healthy` for the health. The second shows the namespace with the label `purpose=golden-images`. The other three each show the resource. The quota limits storage to 500 Gi.

The namespace, cluster role, role binding and quota are now managed by ArgoCD from Git. A manual change to them is reverted by self-heal.

## Next steps

- Continue with [Import a Fedora golden image with ArgoCD on ROKS](gitops-golden-images-2-first-image.md).
- To remove everything the series creates, follow the clean-up in [Rotate golden image versions through Git with ArgoCD](gitops-golden-images-4-version-rotation.md).

## Where these come from

This page draws on the files printed in [Files used in this page](#files-used-in-this-page). It cites no vendor URL.

## Files used in this page

The files are in the public repository `commsology/rove-images`. `git clone https://github.com/commsology/rove-images.git` gives you the same files at the paths shown. Each file is printed in full below, so you can also create it by hand. The commands in this page name each file by the path under its heading; create the file at that path in your working folder.

<a id="f-tutorials-gitops-golden-images-argocd-subscription-yaml"></a>
### `argocd/subscription.yaml`

Save as `argocd/subscription.yaml`. In the repository it is `tutorials/gitops-golden-images/argocd/subscription.yaml`.

```yaml
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-gitops-operator
  namespace: openshift-operators
spec:
  channel: latest
  installPlanApproval: Automatic
  name: openshift-gitops-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
```

<a id="f-tutorials-gitops-golden-images-golden-images-kustomization-yaml"></a>
### `golden-images/kustomization.yaml`

Save as `golden-images/kustomization.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/kustomization.yaml`.

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - base
  - images
```

<a id="f-tutorials-gitops-golden-images-golden-images-base-kustomization-yaml"></a>
### `golden-images/base/kustomization.yaml`

Save as `golden-images/base/kustomization.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/base/kustomization.yaml`.

```yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - namespace.yaml
  - rbac/clone-source-clusterrole.yaml
  - rbac/clone-source-rolebinding.yaml
  - resource-quota.yaml
```

<a id="f-tutorials-gitops-golden-images-golden-images-base-namespace-yaml"></a>
### `golden-images/base/namespace.yaml`

Save as `golden-images/base/namespace.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/base/namespace.yaml`.

```yaml
apiVersion: v1
kind: Namespace
metadata:
  name: vm-golden-images
  labels:
    purpose: golden-images
```

<a id="f-tutorials-gitops-golden-images-golden-images-base-rbac-clone-source-clusterrole-yaml"></a>
### `golden-images/base/rbac/clone-source-clusterrole.yaml`

Save as `golden-images/base/rbac/clone-source-clusterrole.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/base/rbac/clone-source-clusterrole.yaml`.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: golden-image-clone-source
rules:
  - apiGroups: ["cdi.kubevirt.io"]
    resources: ["datavolumes/source"]
    verbs: ["create"]
```

<a id="f-tutorials-gitops-golden-images-golden-images-base-rbac-clone-source-rolebinding-yaml"></a>
### `golden-images/base/rbac/clone-source-rolebinding.yaml`

Save as `golden-images/base/rbac/clone-source-rolebinding.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/base/rbac/clone-source-rolebinding.yaml`.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: allow-clone-from-golden-images
  namespace: vm-golden-images
subjects:
  - kind: ServiceAccount
    name: default
    namespace: tutorial-consumer
roleRef:
  kind: ClusterRole
  name: golden-image-clone-source
  apiGroup: rbac.authorization.k8s.io
```

<a id="f-tutorials-gitops-golden-images-golden-images-base-resource-quota-yaml"></a>
### `golden-images/base/resource-quota.yaml`

Save as `golden-images/base/resource-quota.yaml`. In the repository it is `tutorials/gitops-golden-images/golden-images/base/resource-quota.yaml`.

```yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: golden-image-storage
  namespace: vm-golden-images
spec:
  hard:
    requests.storage: 500Gi
```

<a id="f-tutorials-gitops-golden-images-argocd-application-yaml"></a>
### `argocd/application.yaml`

Save as `argocd/application.yaml`. In the repository it is `tutorials/gitops-golden-images/argocd/application.yaml`.

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: golden-images
  namespace: openshift-gitops
spec:
  project: default
  source:
    repoURL: https://github.com/REPLACE_WITH_YOUR_ORG/golden-images.git
    targetRevision: main
    path: golden-images
  destination:
    server: https://kubernetes.default.svc
    namespace: vm-golden-images
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
```
