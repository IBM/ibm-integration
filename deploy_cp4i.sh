#!/bin/bash
set -euo pipefail

# This script is invoked by modules/vm/startup.sh during the Bastion VM initialization.
# It installs Ansible and executes the CP4I Ansible playbook.
#
# Environment variables from startup.sh:
#   CP4I_ENTITLEMENT_KEY  IBM entitlement key. Read from the environment so that it is never on a
#                         command line (a command line is visible in the process list).
#   CP4I_VERSION (optional; blank = the highest version in versions.json), CLUSTER_NAME

# Older startup scripts passed the key as the first argument; still accepted.
export CP4I_ENTITLEMENT_KEY="${CP4I_ENTITLEMENT_KEY:-${1:-}}"
if [ -z "${CP4I_ENTITLEMENT_KEY}" ]; then
  echo "[FAILURE] CP4I_INIT: CP4I_ENTITLEMENT_KEY is not set."
  exit 1
fi

# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi

# ── Which CP4I version to install ────────────────────────────────────────────
# The version and its license ID come from version-files/versions.json in the scripts repository,
# not from the Marketplace form, so a new release is added by pushing files to GitHub.
# The highest version listed in versions.json is installed. Versions are compared part by part as
# numbers, so 16.10.0 is higher than 16.3.0, 14.0.1 is higher than 13.6.1.2, and 14.0.1.2 is higher
# than 14.0.1 (a version with more parts wins only when all the earlier parts are equal). So a release goes live when its entry is merged to the branch the VMs read (gcp-marketplace-automation) of the scripts
# repository. CP4I_VERSION may pin a specific listed version instead (hidden Terraform variable
# cp4i_version, for testing). Each version also needs version-files/specs-<version>.json.
VERSION_DIR="${VERSION_DIR:-/opt/osd-scripts/cp4i-ansible/version-files}"
VERSIONS_FILE="${VERSION_DIR}/versions.json"
if ! jq -e '.versions' "${VERSIONS_FILE}" >/dev/null 2>&1; then
  log_step "CP4I_VERSION" "FAILURE" "${VERSIONS_FILE} is missing or is not valid. It must list the CP4I versions and their license IDs."
  exit 1
fi
if [ "$(jq -r '[.versions | keys[] | select(test("^[0-9]+(\\.[0-9]+)(\\.[0-9]+)?(\\.[0-9]+)?$") | not)] | length' "${VERSIONS_FILE}")" != "0" ]; then
  log_step "CP4I_VERSION" "FAILURE" "Every version in versions.json must be 2 to 4 numbers separated by dots, for example 16.2.0 or 16.2.0.1 (no letters). Found: $(jq -r '.versions | keys | join(", ")' "${VERSIONS_FILE}")."
  exit 1
fi
CP4I_VERSION="${CP4I_VERSION:-$(jq -r '.versions | keys | sort_by(split(".") | map(tonumber)) | last // empty' "${VERSIONS_FILE}")}"
CP4I_LICENSE="$(jq -r --arg v "${CP4I_VERSION}" '.versions[$v].license // empty' "${VERSIONS_FILE}")"
if [ -z "${CP4I_VERSION}" ] || [ -z "${CP4I_LICENSE}" ]; then
  log_step "CP4I_VERSION" "FAILURE" "CP4I version '${CP4I_VERSION}' is not listed in versions.json. Listed versions: $(jq -r '.versions | keys | join(", ")' "${VERSIONS_FILE}")."
  exit 1
fi
if [ ! -f "${VERSION_DIR}/specs-${CP4I_VERSION}.json" ]; then
  log_step "CP4I_VERSION" "FAILURE" "CP4I ${CP4I_VERSION} is listed in versions.json but ${VERSION_DIR}/specs-${CP4I_VERSION}.json does not exist."
  exit 1
fi
export CP4I_VERSION CP4I_LICENSE
log_step "CP4I_VERSION" "SUCCESS" "Installing CP4I ${CP4I_VERSION} with license ${CP4I_LICENSE}"

STATE_DIR="/var/lib/osd-deploy"
AR_WARNING_FILE="/tmp/cp4i-automation-assets-warning"
mkdir -p "${STATE_DIR}"
rm -f "${AR_WARNING_FILE}" "${STATE_DIR}/automation-assets.warning"

echo "=========================================="
echo "  Starting CP4I Ansible Deployment"
echo "=========================================="

echo "[1/3] Installing Ansible..."
while fuser /var/lib/dpkg/lock >/dev/null 2>&1 || fuser /var/lib/apt/lists/lock >/dev/null 2>&1 || fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do
  echo "Waiting for apt locks to be released..."
  sleep 5
done
if ! command -v ansible-playbook >/dev/null 2>&1; then
  # Ubuntu 24.04 (PEP 668) blocks system-wide `pip install`; use the distro package instead.
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ansible
fi
ansible-playbook --version | head -1

echo "[2/3] Generating Ansible extra-vars..."
# Install layout (IBM's recommended mode for one cluster per environment): the IBM operators are
# installed for all namespaces, in openshift-operators. cert-manager gets its own namespace (set in
# the spec file). The Platform UI and Automation assets instances go in the cp4i namespace.
# Foundational services puts its own workloads in ibm-common-services.
# The entitlement key is NOT written to this file; the playbook reads it from the environment.
umask 077
trap 'rm -f /tmp/cp4i-vars.json' EXIT
cat <<EOF > /tmp/cp4i-vars.json
{
  "cloud_pak": {
    "version": "${CP4I_VERSION}",
    "license": "${CP4I_LICENSE}",
    "license_accepted": "true"
  },
  "operator": {
    "scope": "cluster",
    "namespace": "openshift-operators"
  },
  "instance": {
    "name": "platform-navigator",
    "namespace": "cp4i"
  }
}
EOF

echo "[3/3] Executing CP4I Ansible playbook..."
cd /opt/osd-scripts/cp4i-ansible

# Provide a wrapper config to log Ansible output beautifully
export ANSIBLE_STDOUT_CALLBACK=debug
export ANSIBLE_HOST_KEY_CHECKING=False

# The cluster is already logged in as osdadmin from setup_osd.sh.
# The Ansible playbook main.yaml will check `oc status` and skip oc-login automatically.
ansible-playbook main.yaml --extra-vars "@/tmp/cp4i-vars.json"

# Automation assets not becoming ready does not fail the deployment; it is reported as a warning.
if [ -f "${AR_WARNING_FILE}" ]; then
  mv -f "${AR_WARNING_FILE}" "${STATE_DIR}/automation-assets.warning"
  log_step "CP4I_AUTOMATION_ASSETS" "WARNING" "Automation assets did not become ready. Operators and the Platform UI are installed. Check it with: oc get assetrepository -n cp4i"
fi

echo "=========================================="
echo "  CP4I Ansible Deployment Complete"
echo "=========================================="
