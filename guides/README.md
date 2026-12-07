# Create golden images for OpenShift Virtualization

These guides take you from the idea of a golden image to automated builds. Read them in order. The first page explains the design, and the rest are procedures.

![Golden image guides: a VMware vCenter template imported with MTV, five template methods, and Packer builds each produce a golden image in the cluster. OpenShift Pipelines rebuilds the image. A new VM clones the golden image.](images/README.drawio.svg)

The diagram shows how the guides fit together. Callout 1 is the golden image and the VMs cloned from it (guide 1). Callout 2 is the vCenter template import (guide 2). Callout 3 is the five template methods (guide 3). Callout 4 is the Packer builds (guides 4 and 5). Callout 6 is the pipeline that rebuilds the image (guide 6). [Download the editable diagram](images/README.drawio.svg).

| Order | Page | Type | What you get |
|---|---|---|---|
| 1 | [Understand golden images in OpenShift Virtualization](01-golden-images.md) | Concept | The parts of a golden image and how a VM is made from one |
| 2 | [Import VMware templates with MTV in OpenShift Virtualization](02-mtv-template-migration.md) | Tutorial | Your vCenter templates as boot sources |
| 3 | [Choose a template method in OpenShift Virtualization](03-creating-templates.md) | How-to | A comparison of five ways to create a template, with the commands for each |
| 4 | [Build a Linux image with Packer for OpenShift Virtualization](04-packer-image-builds.md) | Tutorial, part 1 of 2 | A sealed Ubuntu 24.04 image built from code |
| 5 | [Build Windows images with Packer on OpenShift Virtualization](04-packer-image-builds-2-windows.md) | Tutorial, part 2 of 2 | A sealed Windows Server 2022 image built from code |
| 6 | [Automate golden image builds with OpenShift Pipelines](05-pipeline-image-builds.md) | Tutorial | A pipeline that builds, tests, publishes and updates the boot source |

Each page prints in full the example manifests, templates and scripts it uses, in its section "Files used in this page". For hands-on tutorials that run end to end on a cluster, see the [tutorials](../tutorials/README.md).
