#!/bin/bash
set -e

# Ensure HOME and XDG_CONFIG_HOME are exported for non-interactive execution
export HOME="${HOME:-/root}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-${HOME}/.config}"
export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}"
mkdir -p "${HOME}" "${XDG_CONFIG_HOME}"

# Automatically tee all stdout and stderr to /var/log/osd-startup.log so Cloud Logging captures cleanup
OSD_LOG="/var/log/osd-startup.log"
touch "$OSD_LOG" 2>/dev/null || true
chmod 666 "$OSD_LOG" 2>/dev/null || true
exec > >(tee -a "$OSD_LOG") 2>&1

echo "=== IBM OSD Cluster Teardown / Cleanup Script ==="

# Load shared Cloud Logging helper
# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi

trap 'log_step "CLEANUP_OSD" "FAILURE" "cleanup_osd.sh exited with error on line $LINENO."' ERR

# Metadata URL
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

# gcloud is a snap on this image and fails instantly while the VM is shutting down
# ("cannot create transient scope ... TransactionIsDestructive"), so secrets are read over
# the Secret Manager REST API with the VM's metadata-server token. gcloud is only a fallback.
fetch_secret() {
  # The metadata value is the full resource name projects/<project>/secrets/<id>; a bare ID means this VM's project.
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

# Progress lines also go to the serial console, which outlives the VM, with the seconds used so far.
console_note() { echo "CLEANUP_OSD +${SECONDS}s $*" > /dev/console 2>&1 || true; }
console_note "started for cluster '${CLUSTER_NAME}'"

log_step "CLEANUP_OSD" "PROGRESS" "Initiating automated cleanup for OSD cluster '$CLUSTER_NAME'..."

# 1. Fetch OCM Service Account credentials from Secret Manager or Environment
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

# 2. Authenticate with OCM (Service Account credentials only)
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

# 3. Look up the cluster. Distinguishes "OCM call failed" from "no such cluster",
#    so an API error is never mistaken for "nothing to delete".
CLUSTER_ID=""
CLUSTER_STATE=""
find_cluster() {
  local attempt out
  for attempt in 1 2 3; do
    if out=$(ocm get /api/clusters_mgmt/v1/clusters --parameter search="name='${CLUSTER_NAME}'" 2>&1) \
       && echo "$out" | jq -e '.items' >/dev/null 2>&1; then
      CLUSTER_ID=$(echo "$out" | jq -r '[.items[] | select(.state != "archived" and .state != "deleted")][0].id // empty')
      CLUSTER_STATE=$(echo "$out" | jq -r '[.items[] | select(.state != "archived" and .state != "deleted")][0].state // empty')
      return 0
    fi
    echo "OCM cluster lookup failed (attempt ${attempt}/3). Retrying in 10s..."
    sleep 10
  done
  return 1
}

if ! find_cluster; then
  log_step "CLEANUP_OSD" "FAILURE" "Could not query OCM for cluster '${CLUSTER_NAME}' after 3 attempts. The cluster may still be running; delete it manually with: ocm delete cluster ${CLUSTER_NAME}"
  exit 1
fi

if [ -z "$CLUSTER_ID" ]; then
  log_step "CLEANUP_OSD" "PROGRESS" "No active OSD cluster found matching '${CLUSTER_NAME}'. Nothing to delete."
elif [ "$CLUSTER_STATE" = "uninstalling" ]; then
  log_step "CLEANUP_OSD" "PROGRESS" "Cluster '${CLUSTER_NAME}' (ID: ${CLUSTER_ID}) is already uninstalling. Skipping delete request."
else
  log_step "CLEANUP_OSD" "PROGRESS" "Submitting deletion request for cluster '${CLUSTER_NAME}' (ID: ${CLUSTER_ID}, state: ${CLUSTER_STATE})..."
  if ! ocm delete cluster "$CLUSTER_ID"; then
    log_step "CLEANUP_OSD" "FAILURE" "ocm delete cluster failed for '${CLUSTER_NAME}' (ID: ${CLUSTER_ID}). The WIF config was NOT touched. Retry manually: ocm delete cluster ${CLUSTER_ID}"
    exit 1
  fi
  log_step "CLEANUP_OSD" "SUCCESS" "Cluster deletion request accepted by Red Hat OCM. OCM continues the teardown in the background."
  console_note "cluster delete request accepted"
fi

# 4. Delete the WIF config. Reached only when the cluster is gone or its deletion
#    was accepted, so a live cluster's WIF config is never touched.
WIF_FAILED=false
if ! WIF_OUT=$(ocm get /api/clusters_mgmt/v1/gcp/wif_configs 2>&1) || ! echo "$WIF_OUT" | jq -e '.items' >/dev/null 2>&1; then
  log_step "CLEANUP_OSD" "WARNING" "Could not list WIF configs from OCM. Delete '${WIF_NAME}' manually later: ocm get /api/clusters_mgmt/v1/gcp/wif_configs, then ocm gcp delete wif-config <id>"
  WIF_FAILED=true
else
  WIF_ID=$(echo "$WIF_OUT" | jq -r --arg wname "$WIF_NAME" '[.items[] | select(.display_name == $wname)][0].id // empty')
  if [ -z "$WIF_ID" ]; then
    log_step "CLEANUP_OSD" "PROGRESS" "No WIF configuration named '${WIF_NAME}' found. Nothing to delete."
  else
    log_step "CLEANUP_OSD" "PROGRESS" "Deleting WIF configuration '${WIF_NAME}' (ID: ${WIF_ID})..."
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
    else
      log_step "CLEANUP_OSD" "WARNING" "Could not delete WIF configuration '${WIF_NAME}' after 3 attempts (it may still be in use while the cluster uninstalls). Delete it manually later: ocm gcp delete wif-config ${WIF_ID}"
      WIF_FAILED=true
    fi
  fi
fi

if [ "$WIF_FAILED" = true ]; then
  log_step "CLEANUP_DONE" "WARNING" "Cluster deletion handled, but the WIF configuration '${WIF_NAME}' still needs manual deletion (see messages above)."
  exit 1
fi

log_step "CLEANUP_DONE" "SUCCESS" "OSD cluster deletion requested and WIF configuration cleaned up."
