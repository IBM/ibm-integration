#!/bin/bash
set -e

export HOME="${HOME:-/root}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-${HOME}/.config}"
export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}"
mkdir -p "${HOME}" "${XDG_CONFIG_HOME}"

OSD_LOG="/var/log/osd-startup.log"
touch "$OSD_LOG" 2>/dev/null || true
chmod 666 "$OSD_LOG" 2>/dev/null || true
exec > >(tee -a "$OSD_LOG") 2>&1

echo "=== IBM OSD Cluster Teardown / Cleanup Script ==="

if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi
declare -F log_summary >/dev/null || log_summary() { :; }

trap 'log_step "CLEANUP_OSD" "FAILURE" "cleanup_osd.sh exited with error on line $LINENO."' ERR

METADATA_BASE="http://metadata.google.internal/computeMetadata/v1/instance/attributes"
get_metadata() {
  local key="$1"
  local fallback="${2:-}"
  curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/${key}" 2>/dev/null || echo "$fallback"
}

PROJECT_ID=$(curl -sf -H "Metadata-Flavor: Google" http://metadata.google.internal/computeMetadata/v1/project/project-id 2>/dev/null || echo "")
CLUSTER_NAME=$(get_metadata "osd-cluster-name" "osd-cluster")
WIF_NAME=$(get_metadata "osd-wif-name" "osd-wif")
OCM_CLIENT_ID_SECRET_NAME=$(get_metadata "osd-ocm-client-id-secret-name" "")
OCM_CLIENT_SECRET_SECRET_NAME=$(get_metadata "osd-ocm-client-secret-secret-name" "")

fetch_secret() {
  local ref="$1" project secret token val=""
  if [[ "$ref" =~ ^projects/([^/]+)/secrets/([^/]+)$ ]]; then
    project="${BASH_REMATCH[1]}"
    secret="${BASH_REMATCH[2]}"
  else
    project="$PROJECT_ID"
    secret="$ref"
  fi
  if [ -n "$project" ] && [ -n "$secret" ]; then
    token=$(curl -sf -m 10 -H "Metadata-Flavor: Google" \
      "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token" 2>/dev/null \
      | jq -r '.access_token // empty' 2>/dev/null || true)
    if [ -n "$token" ]; then
      val=$(curl -sf -m 15 -H "Authorization: Bearer ${token}" \
        "https://secretmanager.googleapis.com/v1/projects/${project}/secrets/${secret}/versions/latest:access" 2>/dev/null \
        | jq -r '.payload.data // empty' 2>/dev/null | base64 -d 2>/dev/null || true)
    fi
    if [ -z "$val" ] && command -v gcloud &>/dev/null; then
      val=$(gcloud secrets versions access latest --secret="$secret" --project="$project" 2>/dev/null || true)
    fi
  fi
  printf '%s' "$val"
}

secret_access_command() {
  local ref="$1" project secret
  if [[ "$ref" =~ ^projects/([^/]+)/secrets/([^/]+)$ ]]; then
    project="${BASH_REMATCH[1]}"
    secret="${BASH_REMATCH[2]}"
  else
    project="$PROJECT_ID"
    secret="$ref"
  fi
  printf 'gcloud secrets versions access latest --secret=%s --project=%s' "$secret" "$project"
}

wif_delete_steps() {
  local wif_id="$1"
  printf 'curl -sLo ocm https://github.com/openshift-online/ocm-cli/releases/latest/download/ocm-linux-amd64 && chmod +x ocm && ./ocm login --client-id "$(%s)" --client-secret "$(%s)" && ./ocm gcp delete wif-config %s' \
    "$(secret_access_command "$OCM_CLIENT_ID_SECRET_NAME")" "$(secret_access_command "$OCM_CLIENT_SECRET_SECRET_NAME")" "$wif_id"
}

console_note() { echo "CLEANUP_OSD +${SECONDS}s $*" > /dev/console 2>&1 || true; }
console_note "started for cluster '${CLUSTER_NAME}'"

STATE_DIR="/var/lib/osd-deploy"
CLUSTER_ID_FILE="${STATE_DIR}/cluster-id"

vm_is_being_deleted() {
  local token name zone resp
  token=$(curl -sf -m 10 -H "Metadata-Flavor: Google" \
    "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token" 2>/dev/null \
    | jq -r '.access_token // empty' 2>/dev/null || true)
  name=$(curl -sf -m 5 -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/instance/name" 2>/dev/null || true)
  zone=$(curl -sf -m 5 -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/instance/zone" 2>/dev/null | awk -F/ '{print $NF}' || true)
  if [ -z "$token" ] || [ -z "$name" ] || [ -z "$zone" ] || [ -z "$PROJECT_ID" ]; then
    return 2
  fi
  resp=$(curl -sf -m 20 -G -H "Authorization: Bearer ${token}" \
    --data-urlencode "filter=targetLink eq \".*/instances/${name}\"" \
    --data-urlencode "maxResults=500" \
    "https://compute.googleapis.com/compute/v1/projects/${PROJECT_ID}/zones/${zone}/operations" 2>/dev/null) || return 2
  echo "$resp" | jq -e --arg n "$name" \
    '[.items[]? | select(.operationType == "delete" and .status != "DONE" and (.targetLink | endswith("/instances/" + $n)))] | length > 0' \
    >/dev/null 2>&1
}

if [ "${CLEANUP_FORCE:-0}" != "1" ]; then
  GUARD_RC=0
  vm_is_being_deleted || GUARD_RC=$?
  if [ "$GUARD_RC" -eq 1 ]; then
    log_step "CLEANUP_OSD" "PROGRESS" "This VM is stopping but is not being deleted. The OSD cluster '${CLUSTER_NAME}' was left running."
    log_summary 4 "Teardown" "PROGRESS" "The deployment VM was stopped or restarted, not deleted. Your OpenShift cluster was left running. It is deleted only when the deployment is deleted."
    console_note "VM is not being deleted, cluster left running"
    exit 0
  elif [ "$GUARD_RC" -ne 0 ]; then
    log_step "CLEANUP_OSD" "FAILURE" "Could not confirm that this VM is being deleted, so the OSD cluster '${CLUSTER_NAME}' was left running. Check that the VM service account has compute.zoneOperations.list."
    log_summary 4 "Teardown" "FAILURE" "Could not confirm that the deployment is being deleted, so your OpenShift cluster '${CLUSTER_NAME}' was left running. If you meant to delete it, delete it in Red Hat OpenShift Cluster Manager."
    console_note "could not confirm VM deletion, cluster left running"
    exit 1
  fi
fi

log_step "CLEANUP_OSD" "PROGRESS" "Initiating automated cleanup for OSD cluster '$CLUSTER_NAME'..."

OCM_CLIENT_ID="${OCM_CLIENT_ID:-}"
OCM_CLIENT_SECRET="${OCM_CLIENT_SECRET:-}"

if [ -z "$OCM_CLIENT_ID" ] || [ -z "$OCM_CLIENT_SECRET" ]; then
  if [ -n "$OCM_CLIENT_ID_SECRET_NAME" ] && [ -n "$OCM_CLIENT_SECRET_SECRET_NAME" ]; then
    OCM_CLIENT_ID=$(fetch_secret "${OCM_CLIENT_ID_SECRET_NAME}")
    OCM_CLIENT_SECRET=$(fetch_secret "${OCM_CLIENT_SECRET_SECRET_NAME}")
    OCM_CLIENT_ID=$(echo "$OCM_CLIENT_ID" | sed 's/^["'\'']//;s/["'\'']$//' | tr -d ' \r\n\t')
    OCM_CLIENT_SECRET=$(echo "$OCM_CLIENT_SECRET" | sed 's/^["'\'']//;s/["'\'']$//' | tr -d ' \r\n\t')
  fi
fi

console_note "OCM credentials fetched: id=$([ -n "$OCM_CLIENT_ID" ] && echo yes || echo NO) secret=$([ -n "$OCM_CLIENT_SECRET" ] && echo yes || echo NO)"

if [ -z "$OCM_CLIENT_ID" ] || [ -z "$OCM_CLIENT_SECRET" ]; then
  log_step "CLEANUP_OSD" "FAILURE" "OCM Service Account credentials not found in Secret Manager (${OCM_CLIENT_ID_SECRET_NAME}, ${OCM_CLIENT_SECRET_SECRET_NAME}). Cannot delete the cluster."
  exit 1
fi

if ! LOGIN_OUT=$(ocm login --client-id="${OCM_CLIENT_ID}" --client-secret="${OCM_CLIENT_SECRET}" 2>&1); then
  log_step "CLEANUP_OSD" "FAILURE" "OCM login failed: $(echo "$LOGIN_OUT" | tail -n 3 | tr '\n' ' ')"
  exit 1
fi
log_step "CLEANUP_OSD" "PROGRESS" "Authenticated with Red Hat OCM."
console_note "authenticated with OCM"

CLUSTER_ID="$(tr -d ' \r\n\t' 2>/dev/null < "$CLUSTER_ID_FILE" || true)"
CLUSTER_STATE=""
CLUSTER_FOUND_NAME=""
find_cluster() {
  local attempt out kind
  for attempt in 1 2 3; do
    out=$(ocm get "/api/clusters_mgmt/v1/clusters/${CLUSTER_ID}" 2>&1 || true)
    kind=$(echo "$out" | jq -r '.kind // empty' 2>/dev/null || true)
    if [ "$kind" = "Cluster" ]; then
      CLUSTER_STATE=$(echo "$out" | jq -r '.state // empty')
      CLUSTER_FOUND_NAME=$(echo "$out" | jq -r '.name // empty')
      return 0
    fi
    if [ "$kind" = "Error" ] && [ "$(echo "$out" | jq -r '.status // empty' 2>/dev/null)" = "404" ]; then
      CLUSTER_STATE=""
      return 0
    fi
    echo "OCM cluster lookup failed (attempt ${attempt}/3). Retrying in 10s..."
    sleep 10
  done
  return 1
}

if [ -z "$CLUSTER_ID" ]; then
  log_step "CLEANUP_OSD" "PROGRESS" "No cluster ID was recorded by this deployment, so no cluster was deleted."
  log_summary 4 "Teardown" "PROGRESS" "No cluster was created by this deployment, so no cluster was deleted."
elif ! find_cluster; then
  log_step "CLEANUP_OSD" "FAILURE" "Could not query OCM for cluster ID ${CLUSTER_ID} after 3 attempts. The cluster may still be running; delete it manually with: ocm delete cluster ${CLUSTER_ID}"
  exit 1
elif [ -n "$CLUSTER_STATE" ] && [ -n "$CLUSTER_FOUND_NAME" ] && [ "$CLUSTER_FOUND_NAME" != "$CLUSTER_NAME" ]; then
  log_step "CLEANUP_OSD" "FAILURE" "Cluster ID ${CLUSTER_ID} is named '${CLUSTER_FOUND_NAME}', not '${CLUSTER_NAME}'. Nothing was deleted."
  log_summary 4 "Teardown" "FAILURE" "The recorded cluster ID belongs to a cluster named '${CLUSTER_FOUND_NAME}', not '${CLUSTER_NAME}', so nothing was deleted."
  exit 1
elif [ -z "$CLUSTER_STATE" ] || [ "$CLUSTER_STATE" = "archived" ] || [ "$CLUSTER_STATE" = "deleted" ]; then
  log_step "CLEANUP_OSD" "PROGRESS" "Cluster ID ${CLUSTER_ID} no longer exists in OCM. Nothing to delete."
elif [ "$CLUSTER_STATE" = "uninstalling" ]; then
  log_step "CLEANUP_OSD" "PROGRESS" "Cluster '${CLUSTER_NAME}' (ID: ${CLUSTER_ID}) is already uninstalling. Skipping delete request."
  log_summary 4 "Cluster deletion" "PROGRESS" "Red Hat is already removing your cluster '${CLUSTER_NAME}'. Follow it in Red Hat OpenShift Cluster Manager."
else
  log_step "CLEANUP_OSD" "PROGRESS" "Submitting deletion request for cluster '${CLUSTER_NAME}' (ID: ${CLUSTER_ID}, state: ${CLUSTER_STATE})..."
  if ! ocm delete cluster "$CLUSTER_ID"; then
    log_step "CLEANUP_OSD" "FAILURE" "ocm delete cluster failed for '${CLUSTER_NAME}' (ID: ${CLUSTER_ID}). The WIF config was NOT touched. Retry manually: ocm delete cluster ${CLUSTER_ID}"
    exit 1
  fi
  log_step "CLEANUP_OSD" "SUCCESS" "Cluster deletion request accepted by Red Hat OCM. OCM continues the teardown in the background."
  log_summary 4 "Cluster deletion" "SUCCESS" "Red Hat accepted the request to delete your cluster '${CLUSTER_NAME}'. Red Hat removes it in the background, which can take some time. Follow it in Red Hat OpenShift Cluster Manager."
  console_note "cluster delete request accepted"
fi

WIF_FAILED=false
if ! WIF_OUT=$(ocm get /api/clusters_mgmt/v1/gcp/wif_configs 2>&1) || ! echo "$WIF_OUT" | jq -e '.items' >/dev/null 2>&1; then
  log_step "CLEANUP_OSD" "WARNING" "Could not list WIF configs from OCM. Delete '${WIF_NAME}' manually later: ocm get /api/clusters_mgmt/v1/gcp/wif_configs, then ocm gcp delete wif-config <id>"
  log_summary 4 "WIF configuration" "WARNING" "The WIF configuration '${WIF_NAME}' could not be looked up, so it was not deleted. After your cluster has disappeared from Red Hat OpenShift Cluster Manager, find its ID with: ocm get /api/clusters_mgmt/v1/gcp/wif_configs and delete it with: ocm gcp delete wif-config <id>"
  WIF_FAILED=true
else
  WIF_ID=$(echo "$WIF_OUT" | jq -r --arg wname "$WIF_NAME" '[.items[] | select(.display_name == $wname)][0].id // empty')
  if [ -z "$WIF_ID" ]; then
    log_step "CLEANUP_OSD" "PROGRESS" "No WIF configuration named '${WIF_NAME}' found. Nothing to delete."
  else
    log_step "CLEANUP_OSD" "PROGRESS" "Deleting WIF configuration '${WIF_NAME}' (ID: ${WIF_ID})..."
    log_summary 4 "WIF configuration" "PROGRESS" "Deleting the WIF configuration '${WIF_NAME}'. If it still exists after your cluster has disappeared from Red Hat OpenShift Cluster Manager, delete it by running this in Google Cloud Shell: $(wif_delete_steps "${WIF_ID}")"
    WIF_DELETED=false
    for attempt in 1 2 3; do
      if WIF_DEL_OUT=$(ocm gcp delete wif-config "$WIF_ID" --fail-fast 2>&1); then
        WIF_DELETED=true
        break
      fi
      echo "WIF delete failed (attempt ${attempt}/3): $(echo "$WIF_DEL_OUT" | tail -n 1)"
      sleep 20
    done
    if [ "$WIF_DELETED" = true ]; then
      log_step "CLEANUP_OSD" "SUCCESS" "WIF configuration '${WIF_NAME}' deleted."
      log_summary 4 "WIF configuration" "SUCCESS" "The WIF configuration '${WIF_NAME}' was deleted."
    else
      log_step "CLEANUP_OSD" "WARNING" "Could not delete WIF configuration '${WIF_NAME}' after 3 attempts (it may still be in use while the cluster uninstalls). Delete it manually later: ocm gcp delete wif-config ${WIF_ID}"
      log_summary 4 "WIF configuration" "WARNING" "The WIF configuration '${WIF_NAME}' could not be deleted yet, because Red Hat is still removing your cluster. After the cluster has disappeared from Red Hat OpenShift Cluster Manager, delete it by running this in Google Cloud Shell: $(wif_delete_steps "${WIF_ID}")"
      WIF_FAILED=true
    fi
  fi
fi

if [ "$WIF_FAILED" = true ]; then
  log_step "CLEANUP_DONE" "WARNING" "Cluster deletion handled, but the WIF configuration '${WIF_NAME}' still needs manual deletion (see messages above)."
  exit 1
fi

log_step "CLEANUP_DONE" "SUCCESS" "OSD cluster deletion requested and WIF configuration cleaned up."
