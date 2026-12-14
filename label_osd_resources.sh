#!/bin/bash
# label_osd_resources.sh
# Post-install step: puts the Marketplace partner label(s) on the Google Cloud resources that
# OpenShift Dedicated created for the cluster (node VMs and disks). Red Hat OCM creates those
# outside Terraform, so the provider default label in the Terraform package never reaches them.
#
# The labels come from the instance metadata key "osd-partner-labels" (key=value[,key=value...]),
# which Terraform fills from local.partner_labels. With no value there, the step does nothing.
#
# It is safe to run again: add-labels on a resource that already has the label changes nothing.
# Run it again after nodes are replaced or added, or after new persistent volumes are created;
# resources created after a run are not labelled until the next run.
#
# Needs: oc logged in to the cluster, and on the VM's service account compute.instances.list,
# compute.instances.setLabels, compute.disks.list and compute.disks.setLabels.
# Exit code: 0 = everything found was labelled (or nothing to do), 1 = something failed.
set -uo pipefail

export HOME="${HOME:-/root}"
export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}"

# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi

METADATA_ROOT="http://metadata.google.internal/computeMetadata/v1"
PROJECT_ID="${PROJECT_ID:-$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_ROOT}/project/project-id" 2>/dev/null || echo "")}"
PARTNER_LABELS="${PARTNER_LABELS:-$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_ROOT}/instance/attributes/osd-partner-labels" 2>/dev/null || echo "")}"

if [ -z "${PARTNER_LABELS}" ]; then
  log_step "LABEL_RESOURCES" "PROGRESS" "No partner labels in instance metadata (osd-partner-labels). Nothing to label."
  exit 0
fi
# Google Cloud label rules: lowercase letters, digits, underscore and hyphen; a key starts with a letter.
if ! [[ "${PARTNER_LABELS}" =~ ^[a-z][a-z0-9_-]{0,62}=[a-z0-9_-]{0,63}(,[a-z][a-z0-9_-]{0,62}=[a-z0-9_-]{0,63})*$ ]]; then
  log_step "LABEL_RESOURCES" "FAILURE" "osd-partner-labels is not a valid label list (key=value[,key=value...]): '${PARTNER_LABELS}'."
  exit 1
fi
if [ -z "${PROJECT_ID}" ]; then
  log_step "LABEL_RESOURCES" "FAILURE" "Could not read the project ID from the metadata server."
  exit 1
fi

# Every resource the OpenShift installer and the cluster create carries the cluster's
# infrastructure ID: as a name prefix (<infra-id>-...) and as the label
# kubernetes-io-cluster-<infra-id>=owned (persistent volume disks have only the label).
INFRA_ID="$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}' 2>/dev/null || true)"
if [ -z "${INFRA_ID}" ]; then
  log_step "LABEL_RESOURCES" "FAILURE" "Could not read the cluster infrastructure ID (oc get infrastructure cluster). Is oc logged in?"
  exit 1
fi
FILTER="labels.kubernetes-io-cluster-${INFRA_ID}=owned OR name~'^${INFRA_ID}-'"

log_step "LABEL_RESOURCES" "PROGRESS" "Labelling the node VMs and disks of cluster '${INFRA_ID}' in project '${PROJECT_ID}' with: ${PARTNER_LABELS}"

LABELLED=0
FAILED=0

# label_kind <instances|disks>
label_kind() {
  local kind="$1" list name zone region out
  if ! list="$(gcloud compute "${kind}" list --project="${PROJECT_ID}" --filter="${FILTER}" \
        --format="csv[no-heading](name,zone.basename(),region.basename())" 2>&1)"; then
    log_step "LABEL_RESOURCES" "WARNING" "Could not list ${kind}: $(echo "${list}" | tail -n 2 | tr '\n' ' ')"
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
    else
      FAILED=$((FAILED + 1))
      echo "Could not label ${kind} '${name}': $(echo "${out}" | tail -n 2 | tr '\n' ' ')"
    fi
  done <<< "${list}"
}

label_kind instances
label_kind disks

if [ "${FAILED}" -gt 0 ]; then
  log_step "LABEL_RESOURCES" "WARNING" "Labelled ${LABELLED} cluster resource(s); ${FAILED} could not be listed or labelled (see the lines above). Run /opt/osd-scripts/label_osd_resources.sh again after fixing the cause."
  exit 1
fi
if [ "${LABELLED}" -eq 0 ]; then
  log_step "LABEL_RESOURCES" "WARNING" "No node VMs or disks were found for cluster '${INFRA_ID}', so nothing was labelled."
  exit 1
fi
log_step "LABEL_RESOURCES" "SUCCESS" "Labelled ${LABELLED} cluster resource(s) (node VMs and disks) with: ${PARTNER_LABELS}"
