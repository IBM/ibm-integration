#!/bin/bash
set -uo pipefail

export HOME="${HOME:-/root}"
export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}:/snap/bin"

if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh >/dev/null
else
  log_step() { echo "[$2] $1: $3"; }
fi

LABEL_QUIET="${LABEL_QUIET:-0}"
STATE_DIR="/var/lib/osd-deploy"
INFRA_ID_FILE="${STATE_DIR}/infra-id"

METADATA_ROOT="http://metadata.google.internal/computeMetadata/v1"
PROJECT_ID="${PROJECT_ID:-$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_ROOT}/project/project-id" 2>/dev/null || echo "")}"
PARTNER_LABELS="${PARTNER_LABELS:-$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_ROOT}/instance/attributes/osd-partner-labels" 2>/dev/null || echo "")}"

if [ -z "${PARTNER_LABELS}" ]; then
  log_step "LABEL_RESOURCES" "PROGRESS" "No partner labels in instance metadata (osd-partner-labels). Nothing to label."
  exit 0
fi
if ! [[ "${PARTNER_LABELS}" =~ ^[a-z][a-z0-9_-]{0,62}=[a-z0-9_-]{0,63}(,[a-z][a-z0-9_-]{0,62}=[a-z0-9_-]{0,63})*$ ]]; then
  log_step "LABEL_RESOURCES" "FAILURE" "osd-partner-labels is not a valid label list (key=value[,key=value...]): '${PARTNER_LABELS}'."
  exit 1
fi
if [ -z "${PROJECT_ID}" ]; then
  log_step "LABEL_RESOURCES" "FAILURE" "Could not read the project ID from the metadata server."
  exit 1
fi

INFRA_ID="$(oc get infrastructure cluster --request-timeout=20s -o jsonpath='{.status.infrastructureName}' 2>/dev/null || true)"
if [ -n "${INFRA_ID}" ]; then
  mkdir -p "${STATE_DIR}" 2>/dev/null || true
  printf '%s\n' "${INFRA_ID}" > "${INFRA_ID_FILE}" 2>/dev/null || true
elif [ -s "${INFRA_ID_FILE}" ]; then
  INFRA_ID="$(head -n 1 "${INFRA_ID_FILE}" | tr -d ' \r\n\t')"
fi
if ! [[ "${INFRA_ID}" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]]; then
  log_step "LABEL_RESOURCES" "FAILURE" "Could not read the cluster infrastructure ID (oc get infrastructure cluster) and no saved ID was found in ${INFRA_ID_FILE}. Is oc logged in?"
  exit 1
fi

CLUSTER_FILTER="labels.kubernetes-io-cluster-${INFRA_ID}=owned OR name~'^${INFRA_ID}-'"
HAS_LABELS="labels.${PARTNER_LABELS//,/ AND labels.}"
MISSING_FILTER="(${CLUSTER_FILTER}) AND NOT (${HAS_LABELS})"

FOUND=0
LABELLED=0
FAILED=0

label_kind() {
  local kind="$1" total list name zone region out
  if ! total="$(gcloud compute "${kind}" list --project="${PROJECT_ID}" --filter="${CLUSTER_FILTER}" \
        --format="value(name)" 2>&1)"; then
    log_step "LABEL_RESOURCES" "WARNING" "Could not list ${kind}: $(echo "${total}" | tail -n 2 | tr '\n' ' ')"
    FAILED=$((FAILED + 1))
    return 0
  fi
  FOUND=$((FOUND + $(printf '%s\n' "${total}" | grep -c .)))
  if ! list="$(gcloud compute "${kind}" list --project="${PROJECT_ID}" --filter="${MISSING_FILTER}" \
        --format="csv[no-heading](name,zone.basename(),region.basename())" 2>&1)"; then
    log_step "LABEL_RESOURCES" "WARNING" "Could not list ${kind} without the label: $(echo "${list}" | tail -n 2 | tr '\n' ' ')"
    FAILED=$((FAILED + 1))
    return 0
  fi
  while IFS=, read -r name zone region; do
    [ -z "${name}" ] && continue
    local location=()
    if [ -n "${zone}" ]; then
      location=(--zone="${zone}")
    elif [ -n "${region}" ]; then
      location=(--region="${region}")
    else
      continue
    fi
    if out="$(gcloud compute "${kind}" add-labels "${name}" "${location[@]}" \
          --project="${PROJECT_ID}" --labels="${PARTNER_LABELS}" --quiet 2>&1)"; then
      LABELLED=$((LABELLED + 1))
      echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) Labelled ${kind} '${name}'"
    else
      FAILED=$((FAILED + 1))
      echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) Could not label ${kind} '${name}': $(echo "${out}" | tail -n 2 | tr '\n' ' ')"
    fi
  done <<< "${list}"
}

label_kind instances
label_kind disks

if [ "${FAILED}" -gt 0 ]; then
  log_step "LABEL_RESOURCES" "WARNING" "Cluster '${INFRA_ID}': ${FOUND} node VM(s) and disk(s) found, ${LABELLED} newly labelled, ${FAILED} could not be listed or labelled (see the lines above). Run /opt/osd-scripts/label_osd_resources.sh again after fixing the cause."
  exit 1
fi
if [ "${FOUND}" -eq 0 ]; then
  if [ "${LABEL_QUIET}" = "1" ]; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [WARNING] LABEL_RESOURCES: no node VMs or disks were found for cluster '${INFRA_ID}'"
    exit 0
  fi
  log_step "LABEL_RESOURCES" "WARNING" "No node VMs or disks were found for cluster '${INFRA_ID}', so nothing was labelled."
  exit 1
fi
if [ "${LABELLED}" -eq 0 ] && [ "${LABEL_QUIET}" = "1" ]; then
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [OK] LABEL_RESOURCES: all ${FOUND} node VM(s) and disk(s) of cluster '${INFRA_ID}' already carry ${PARTNER_LABELS}"
  exit 0
fi
log_step "LABEL_RESOURCES" "SUCCESS" "Cluster '${INFRA_ID}': ${FOUND} node VM(s) and disk(s) found, ${LABELLED} newly labelled, all now carry: ${PARTNER_LABELS}"
