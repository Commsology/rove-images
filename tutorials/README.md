# Build and manage golden images with OpenShift Virtualization

These tutorials build golden images on a ROKS cluster and manage them. New to golden images? Read the [guides](../guides/README.md) first.

![Three ways to build a golden image: Packer on a build machine, a Git repository managed by ArgoCD, and a Windows build by hand or with a Tekton pipeline. Each ends as a golden image DataVolume and DataSource in the cluster, and a VM clones it.](images/README.drawio.svg)

The diagram shows what the tutorials build. Callout 1 is the Packer build on page 1. Callout 2 is the Git and ArgoCD series on pages 2 to 5. Callout 3 is the Windows image on pages 6 to 8. Callout 4 is the golden image in the cluster, and callout 5 is a VM that clones it. [Download the editable diagram](images/README.drawio.svg).

| Order | Page | What you build |
|---|---|---|
| 1 | [Build a Fedora image with Packer on OpenShift Virtualization](packer/README.md) | A Fedora 41 image built with Packer and a VM that clones it |
| 2 | [Set up OpenShift GitOps for golden images on ROKS](gitops-golden-images/gitops-golden-images.md) | ArgoCD and a Git repository that manage the golden image namespace |
| 3 | [Import a Fedora golden image with ArgoCD on ROKS](gitops-golden-images/gitops-golden-images-2-first-image.md) | A Fedora image imported through Git |
| 4 | [Clone a golden image into a consumer VM with ArgoCD](gitops-golden-images/gitops-golden-images-3-consumer-vm.md) | A VM cloned from the golden image |
| 5 | [Rotate golden image versions through Git with ArgoCD](gitops-golden-images/gitops-golden-images-4-version-rotation.md) | A version 2 image, with version 1 retired |
| 6 | [Create a Windows image by hand on OpenShift Virtualization](windows/windows-image-manual.md) | A Windows Server 2022 image in the catalog |
| 7 | [Build a BIOS Windows golden image with Tekton pipelines](windows/windows-image-pipeline.md) | The same image from a pipeline, BIOS firmware |
| 8 | [Build a UEFI Windows golden image with Tekton pipelines](windows/windows-image-pipeline-uefi.md) | The same image from a pipeline, UEFI firmware |

Pages 1 to 5 use Fedora 41. They were written in April 2026, reworded in December 2026, and are kept as a dated record. They are not updated to newer Fedora releases.

Pages 2 to 5 are a series and go in order. Pages 6 to 8 build the same Windows image three ways. If a Windows build fails, see [Troubleshoot Windows golden image builds on ROKS](windows/windows-image-troubleshooting.md).
