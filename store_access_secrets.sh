#!/bin/bash
set -uo pipefail

export HOME="${HOME:-/root}"
export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}:/snap/bin"

if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh >/dev/null
else
  log_step() { echo "[$2] $1: $3"; }
fi
declare -F log_summary >/dev/null || log_summary() { :; }

METADATA_ROOT="http://metadata.google.internal/computeMetadata/v1"
get_metadata() {
  curl -sf -H "Metadata-Flavor: Google" "${METADATA_ROOT}/instance/attributes/$1" 2>/dev/null || echo "$2"
}

PROJECT_ID="${PROJECT_ID:-$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_ROOT}/project/project-id" 2>/dev/null || echo "")}"
if [ -z "${PROJECT_ID}" ]; then
  log_step "STORE_ACCESS_SECRETS" "WARNING" "Could not read the project ID from the metadata server, so the console and Platform UI access details were not stored in Secret Manager."
  exit 1
fi

ADMIN_USER_SECRET_NAME="$(get_metadata "osd-cluster-admin-username-secret-name" "")"
PREFIX="${ADMIN_USER_SECRET_NAME%osd-cluster-admin-username}"
if [ -z "${ADMIN_USER_SECRET_NAME}" ]; then
  PREFIX="$(hostname | sed 's/-vm$//')-"
fi

CONSOLE_URL_SECRET="$(get_metadata "osd-console-url-secret-name" "${PREFIX}openshift-console-url")"
PN_URL_SECRET="$(get_metadata "osd-platform-navigator-url-secret-name" "${PREFIX}platform-navigator-url")"
PN_USER_SECRET="$(get_metadata "osd-platform-navigator-username-secret-name" "${PREFIX}platform-navigator-admin-username")"
PN_PASS_SECRET="$(get_metadata "osd-platform-navigator-password-secret-name" "${PREFIX}platform-navigator-admin-password")"

PN_CREDENTIALS_SECRET="integration-admin-initial-temporary-credentials"
PN_CREDENTIALS_NAMESPACE="ibm-common-services"

STORED=()
MISSING=()

store_secret() {
  local name="$1" value="$2" out
  if ! gcloud secrets describe "${name}" --project="${PROJECT_ID}" &>/dev/null; then
    if ! out="$(gcloud secrets create "${name}" --replication-policy=automatic --project="${PROJECT_ID}" 2>&1)" \
       && ! echo "${out}" | grep -qi "already exists"; then
      echo "${out}" | tail -n 3 | tr '\n' ' '
      return 1
    fi
  fi
  if ! out="$(printf '%s' "${value}" | gcloud secrets versions add "${name}" --data-file=- --project="${PROJECT_ID}" 2>&1)"; then
    echo "${out}" | tail -n 3 | tr '\n' ' '
    return 1
  fi
}

store_item() {
  local label="$1" name="$2" value="$3" err
  if [ -z "${value}" ]; then
    MISSING+=("${label} (not available on the cluster)")
    return 0
  fi
  if err="$(store_secret "${name}" "${value}")"; then
    STORED+=("${name}")
  else
    MISSING+=("${label} (secret '${name}': ${err})")
  fi
}

read_cluster_secret_key() {
  oc get secret "${PN_CREDENTIALS_SECRET}" -n "${PN_CREDENTIALS_NAMESPACE}" --request-timeout=30s \
    -o jsonpath="{.data.$1}" 2>/dev/null | base64 -d 2>/dev/null || true
}

CONSOLE_URL="$(oc whoami --show-console --request-timeout=30s 2>/dev/null || true)"
if [ -z "${CONSOLE_URL}" ]; then
  CONSOLE_HOST="$(oc get route console -n openshift-console --request-timeout=30s -o jsonpath='{.spec.host}' 2>/dev/null || true)"
  if [ -n "${CONSOLE_HOST}" ]; then
    CONSOLE_URL="https://${CONSOLE_HOST}"
  fi
fi

PN_URL="$(oc get platformnavigator -A --request-timeout=30s \
  -o jsonpath='{.items[0].status.endpoints[?(@.name=="navigator")].uri}' 2>/dev/null || true)"

PN_USER="$(read_cluster_secret_key username)"
PN_PASS="$(read_cluster_secret_key password)"

store_item "OpenShift console URL" "${CONSOLE_URL_SECRET}" "${CONSOLE_URL}"
store_item "Platform UI URL" "${PN_URL_SECRET}" "${PN_URL}"
store_item "Platform UI admin username" "${PN_USER_SECRET}" "${PN_USER}"
store_item "Platform UI admin password" "${PN_PASS_SECRET}" "${PN_PASS}"
unset PN_PASS

if [ "${#MISSING[@]}" -gt 0 ]; then
  log_step "STORE_ACCESS_SECRETS" "WARNING" "Stored ${#STORED[@]} of 4 access details in Secret Manager. Not stored: $(IFS=';'; echo "${MISSING[*]}"). Run /opt/osd-scripts/store_access_secrets.sh again after fixing the cause."
  log_summary 3 "Access details" "FAILURE" "Only ${#STORED[@]} of 4 access details were stored in Secret Manager. Not stored: $(IFS=';'; echo "${MISSING[*]}")." "$(summary_full_log_url 2>/dev/null || true)"
  exit 1
fi
log_summary 3 "Access details" "SUCCESS" "The OpenShift console URL, the Platform UI URL and the Platform UI admin username and password are stored in Secret Manager secrets: $(IFS=,; echo "${STORED[*]}" | sed 's/,/, /g')." "$(summary_secret_url "${PN_URL_SECRET}" 2>/dev/null || true)"
log_step "STORE_ACCESS_SECRETS" "SUCCESS" "Stored the OpenShift console URL, the Platform UI URL and the Platform UI admin username and password in Secret Manager (secrets: $(IFS=,; echo "${STORED[*]}" | sed 's/,/, /g'))"
