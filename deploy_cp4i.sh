#!/bin/bash
set -euo pipefail

export CP4I_ENTITLEMENT_KEY="${CP4I_ENTITLEMENT_KEY:-${1:-}}"
if [ -z "${CP4I_ENTITLEMENT_KEY}" ]; then
  echo "[FAILURE] CP4I_INIT: CP4I_ENTITLEMENT_KEY is not set."
  exit 1
fi

if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi
declare -F log_summary >/dev/null || log_summary() { :; }

fail_version_check() {
  log_step "$1" "FAILURE" "$2"
  log_summary 3 "CP4I version and license" "FAILURE" "$2" "$(summary_full_log_url 2>/dev/null || true)"
  exit 1
}

VERSION_DIR="${VERSION_DIR:-/opt/osd-scripts/cp4i-ansible/version-files}"
VERSIONS_FILE="${VERSION_DIR}/versions.json"
if ! jq -e '.versions' "${VERSIONS_FILE}" >/dev/null 2>&1; then
  fail_version_check "CP4I_VERSION" "${VERSIONS_FILE} is missing or is not valid. It must list the CP4I versions and their license IDs."
fi
if [ "$(jq -r '[.versions | keys[] | select(test("^[0-9]+(\\.[0-9]+)(\\.[0-9]+)?(\\.[0-9]+)?$") | not)] | length' "${VERSIONS_FILE}")" != "0" ]; then
  fail_version_check "CP4I_VERSION" "Every version in versions.json must be 2 to 4 numbers separated by dots, for example 16.2.0 or 16.2.0.1 (no letters). Found: $(jq -r '.versions | keys | join(", ")' "${VERSIONS_FILE}")."
fi
CP4I_LICENSE_AGREEMENT="${CP4I_LICENSE_AGREEMENT:-}"
if [ -n "${CP4I_LICENSE_AGREEMENT}" ] && [ "${CP4I_LICENSE_AGREEMENT}" != "accept" ]; then
  fail_version_check "CP4I_LICENSE" "The IBM license agreement was not accepted (value: '${CP4I_LICENSE_AGREEMENT}'). CP4I is not installed."
fi

SELECTED_LICENSE="${CP4I_LICENSE:-}"
CP4I_VERSION="${CP4I_VERSION:-}"
if [ -z "${CP4I_VERSION}" ] && [ -n "${SELECTED_LICENSE}" ]; then
  CP4I_VERSION="$(jq -r --arg l "${SELECTED_LICENSE}" '[.versions | to_entries[] | select((.value.licenses // {}) | has($l)) | .key] | sort_by(split(".") | map(tonumber)) | last // empty' "${VERSIONS_FILE}")"
  if [ -z "${CP4I_VERSION}" ]; then
    fail_version_check "CP4I_VERSION" "License '${SELECTED_LICENSE}' is not listed for any version in versions.json. Listed licenses: $(jq -r '[.versions[] | (.licenses // {}) | keys[]] | unique | join(", ")' "${VERSIONS_FILE}")."
  fi
fi
CP4I_VERSION="${CP4I_VERSION:-$(jq -r '.versions | keys | sort_by(split(".") | map(tonumber)) | last // empty' "${VERSIONS_FILE}")}"
if [ -z "${CP4I_VERSION}" ] || [ "$(jq -r --arg v "${CP4I_VERSION}" '.versions | has($v)' "${VERSIONS_FILE}")" != "true" ]; then
  fail_version_check "CP4I_VERSION" "CP4I version '${CP4I_VERSION}' is not listed in versions.json. Listed versions: $(jq -r '.versions | keys | join(", ")' "${VERSIONS_FILE}")."
fi
if [ -n "${SELECTED_LICENSE}" ]; then
  if [ "$(jq -r --arg v "${CP4I_VERSION}" --arg l "${SELECTED_LICENSE}" '(.versions[$v].licenses // {}) | has($l)' "${VERSIONS_FILE}")" != "true" ]; then
    fail_version_check "CP4I_VERSION" "License '${SELECTED_LICENSE}' is not listed for CP4I ${CP4I_VERSION} in versions.json. Licenses for this version: $(jq -r --arg v "${CP4I_VERSION}" '(.versions[$v].licenses // {}) | keys | join(", ")' "${VERSIONS_FILE}")."
  fi
  CP4I_LICENSE="${SELECTED_LICENSE}"
else
  CP4I_LICENSE="$(jq -r --arg v "${CP4I_VERSION}" '.versions[$v].license // empty' "${VERSIONS_FILE}")"
fi
if [ -z "${CP4I_LICENSE}" ]; then
  fail_version_check "CP4I_VERSION" "No license is listed for CP4I ${CP4I_VERSION} in versions.json."
fi
CP4I_OFFERING="$(jq -r --arg v "${CP4I_VERSION}" --arg l "${CP4I_LICENSE}" '.versions[$v].licenses[$l] // empty' "${VERSIONS_FILE}")"
if [ ! -f "${VERSION_DIR}/specs-${CP4I_VERSION}.json" ]; then
  fail_version_check "CP4I_VERSION" "CP4I ${CP4I_VERSION} is listed in versions.json but ${VERSION_DIR}/specs-${CP4I_VERSION}.json does not exist."
fi
export CP4I_VERSION CP4I_LICENSE
log_step "CP4I_VERSION" "SUCCESS" "Installing CP4I ${CP4I_VERSION} with license ${CP4I_LICENSE}${CP4I_OFFERING:+ (${CP4I_OFFERING})}"
log_summary 3 "CP4I version and license" "SUCCESS" "Installing CP4I ${CP4I_VERSION} with license ${CP4I_LICENSE}${CP4I_OFFERING:+ (${CP4I_OFFERING})}. License agreement accepted."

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
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ansible
fi
ansible-playbook --version | head -1

echo "[2/3] Generating Ansible extra-vars..."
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

export ANSIBLE_STDOUT_CALLBACK=debug
export ANSIBLE_HOST_KEY_CHECKING=False

WATCH_STOP_FILE="${STATE_DIR}/cp4i-summary.stop"
WATCH_PID=""
rm -f "${WATCH_STOP_FILE}"
if [ -f /opt/osd-scripts/cp4i_summary_watch.sh ]; then
  bash /opt/osd-scripts/cp4i_summary_watch.sh "${VERSION_DIR}/specs-${CP4I_VERSION}.json" "${WATCH_STOP_FILE}" >> /var/log/osd-summary-watch.log 2>&1 &
  WATCH_PID=$!
fi

PLAYBOOK_RC=0
ansible-playbook main.yaml --extra-vars "@/tmp/cp4i-vars.json" || PLAYBOOK_RC=$?

echo "${PLAYBOOK_RC}" > "${WATCH_STOP_FILE}"
if [ -n "${WATCH_PID}" ]; then
  wait "${WATCH_PID}" 2>/dev/null || true
fi
if [ "${PLAYBOOK_RC}" -ne 0 ]; then
  log_step "CP4I_INSTALL" "FAILURE" "The CP4I Ansible playbook ended with exit code ${PLAYBOOK_RC}. See the task output above."
  exit "${PLAYBOOK_RC}"
fi

if [ -f "${AR_WARNING_FILE}" ]; then
  mv -f "${AR_WARNING_FILE}" "${STATE_DIR}/automation-assets.warning"
  log_step "CP4I_AUTOMATION_ASSETS" "WARNING" "Automation assets did not become ready. Operators and the Platform UI are installed. Check it with: oc get assetrepository -n cp4i"
fi

echo "=========================================="
echo "  CP4I Ansible Deployment Complete"
echo "=========================================="
