# Golden images on OpenShift Virtualization

This repository holds the guides, tutorials and example files for building golden images on Red Hat OpenShift Virtualization, including the OpenShift Virtualization service on IBM Cloud (ROKS clusters). A golden image is a prepared boot disk that new virtual machines clone. The material covers importing VMware templates with MTV, five ways to create a template, building Linux and Windows images with Packer, managing images through Git with OpenShift GitOps (ArgoCD), and rebuilding them with Tekton pipelines.

This is not an IBM product. It is not supported by IBM or by Red Hat.

## Status

As of 28 December 2026: the material was first written in April 2026 against one lab cluster on IBM Cloud. The pages and several example files were rewritten in December 2026 and have not been run on a cluster since. The Windows pipelines were tested end to end in April 2026, before that rewrite. There is no run record for the other pages. The Fedora 41 tutorials are kept as a dated record and are not updated. The example files are teaching examples, not a supported product. Check each file against your own cluster before you use it, and replace every example password and address.

## What is not here

This repository contains no operating system images, install media, licence keys or product keys. You supply your own installation media and licences. The build-time passwords in the examples are dummy values that you must replace.

## Requirements

- An OpenShift Virtualization cluster with the OpenShift Pipelines and OpenShift GitOps operators where a page uses them, and the `oc` command-line tool signed in to it.
- Packer, for the Packer pages.
- Installation media you are licensed to use, for the Windows pages.

Each page lists its own prerequisites.

## Use

```
git clone https://github.com/commsology/rove-images.git
cd rove-images
```

Read the guides in `guides/` in order, starting at `guides/README.md`. Then follow the tutorials in `tutorials/`, starting at `tutorials/README.md`. Each page prints the files it uses in full and names the path of each one in this repository. The files are in `manifests/` and `tutorials/`.

## Pages

The same pages are on the site:

- Guides: <https://www.commsology.com/guides/rove-images/>
- Tutorials: <https://www.commsology.com/tutorials/rove-images/>

## Licence

Apache License 2.0. See `LICENSE`.

## Contributions

This repository is published from a private source repository, and each publish replaces its files. Pull requests and issues are not accepted here. To contact the author, use the contact details on <https://www.commsology.com>.
