# CP4I on OpenShift Dedicated: deployment scripts

These scripts run on a small VM that the Google Cloud Marketplace listing creates in the customer's
project. The VM downloads the `gcp-marketplace-automation` branch of this repository every time it starts a
new deployment, then creates an OpenShift Dedicated cluster on Google Cloud and installs IBM Cloud Pak for
Integration on it. The VM does **not** read `main`.
The Terraform that creates the VM is in a separate, private repository.

> **Temporary location.** This repository and branch (`IBM/ibm-integration`, `gcp-marketplace-automation`)
> are not final. When IBM supplies the final repository, the repository URL and branch in the Terraform
> package and the branch name in this README must be replaced. The full checklist is in the Terraform
> repository README ("Temporary values to replace before the production listing").

## What is here

| Path | What it does | Who changes it |
|---|---|---|
| `cp4i-ansible/` | Playbook that installs cert-manager, the IBM operators, the Platform UI and Automation assets | IBM |
| `cp4i-ansible/version-files/` | The CP4I versions that can be installed (see below) | IBM, for every new release |
| `deploy_cp4i.sh` | Picks the CP4I version and runs the playbook | IBM |
| `setup_osd.sh`, `cleanup_osd.sh`, `validate_preflight.sh`, `wait_for.sh`, `log_helper.sh` | Cluster creation, checks, logging and teardown | Searce (Red Hat and Google Cloud behaviour) |

## Adding a new CP4I version

The version and its license ID are read from `cp4i-ansible/version-files/versions.json`. The highest version
listed there is the one installed, so a release goes live when its entry is merged to
`gcp-marketplace-automation`.

1. Add `cp4i-ansible/version-files/specs-<version>.json`: the operator versions, channels and catalog image
   digests for that release. It has the same layout as `specs-16.2.0.json`, which follows the files in IBM's
   `aws-marketplace-cp4i` repository.
2. Add the version to `versions.json`, for example `"16.3.0": { "license": "<license ID>" }`. The version must
   match the spec file name exactly. Use 2 to 4 numbers separated by dots, with no letters (for example
   `16.3.0` or `16.3.0.1`).
3. Test it on a branch before merging. Deploy once with the branch as the scripts reference and the version
   forced (`scripts_repo_ref = "<branch>"`, `cp4i_version = "16.3.0"`, both hidden Terraform variables).
4. Merge to `gcp-marketplace-automation`. New deployments install the new version. Deployments that already
   exist are not changed.

Do not merge an untested version to `gcp-marketplace-automation`: it reaches every new customer. To hold a
release back, leave it on its own branch. The Marketplace listing text must state the installed version; the Searce team updates it when
the highest version changes.

If a version is listed but its spec file is missing, or a version is named wrongly, the install stops with a
clear message in Cloud Logging, so nothing is installed by mistake.

## How the Platform UI and Automation assets are created

Their definitions are not stored here. After each operator installs, the playbook reads the example resource
that the operator publishes in its ClusterServiceVersion (`alm-examples`) and changes only the name, namespace,
license acceptance, license ID and, for Automation assets, the storage classes. A new operator release brings
its own updated example. The Automation assets example used is set in `main.yaml` (`example_name`).

## Changes that need code, not only data

A release that changes the install procedure itself needs a playbook change: a new required operator or step,
a new namespace rule, or a renamed field in an example that the playbook overrides. Test those on a branch
the same way.

## Layout rule

The scripts sit at the root of this repository. The Terraform setting `scripts_repo_path` (default `.`) names
the folder that holds `setup_osd.sh`; change it only if you move the scripts into a subfolder.
