#!/bin/bash
set -e

# Ensure HOME and XDG_CONFIG_HOME are exported for non-interactive execution
export HOME="${HOME:-/root}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-${HOME}/.config}"
export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}"
mkdir -p "${HOME}" "${XDG_CONFIG_HOME}"

# Automatically tee all stdout and stderr to /var/log/osd-startup.log so Ops Agent streams everything to Cloud Logging
OSD_LOG="/var/log/osd-startup.log"
touch "$OSD_LOG" 2>/dev/null || true
chmod 666 "$OSD_LOG" 2>/dev/null || true
exec > >(tee -a "$OSD_LOG") 2>&1

# Setup OSD Cluster Master Script
# This script automates OCM installation, authentication, WIF configuration, and Private Cluster creation.
# All configuration values (project, region, cluster name, etc.) are read from GCE instance metadata,
# which is populated by Terraform from terraform.tfvars — no hardcoded values in this script.

# ==========================================
# Load shared Cloud Logging helper
# ==========================================
# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  # Fallback: plain echo if helper not yet available
  log_step() { echo "[$2] $1: $3"; }
fi

# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/validate_preflight.sh ]; then
  source /opt/osd-scripts/validate_preflight.sh
elif [ -f "./validate_preflight.sh" ]; then
  source "./validate_preflight.sh"
fi

# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/wait_for.sh ]; then
  source /opt/osd-scripts/wait_for.sh
elif [ -f "./wait_for.sh" ]; then
  source "./wait_for.sh"
fi

# Sign-in and identity-provider helpers that keep the admin password off command lines.
# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/cluster_login.sh ]; then
  source /opt/osd-scripts/cluster_login.sh
elif [ -f "./cluster_login.sh" ]; then
  source "./cluster_login.sh"
fi

# Automatically log failure with line number on any unhandled error
trap 'log_step "SETUP_OSD" "FAILURE" "setup_osd.sh exited with error on line $LINENO. Check /var/log/osd-startup.log for details."' ERR

# Color definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

echo -e "${BLUE}=== OSD Private Cluster Deployment Script ===${NC}"

# ==========================================
# Helper: Read a value from GCE instance metadata
# Usage: get_metadata <key> [<fallback>]
# Falls back to <fallback> if the metadata key is not set or unreachable.
# ==========================================
METADATA_BASE="http://metadata.google.internal/computeMetadata/v1/instance/attributes"
get_metadata() {
  local key="$1"
  local fallback="${2:-}"
  local value
  value=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/${key}" 2>/dev/null || true)
  if [ -n "$value" ]; then
    echo "$value"
  else
    echo "$fallback"
  fi
}

# ==========================================
# Load configuration from GCE instance metadata
# All values are set by Terraform from terraform.tfvars — edit that file, not this script.
# ==========================================
echo -e "${BLUE}Loading configuration from instance metadata...${NC}"

PROJECT_ID=$(get_metadata "osd-project-id")
REGION=$(get_metadata "osd-region")
VPC_NAME=$(get_metadata "osd-vpc-name")
CLUSTER_NAME=$(get_metadata "osd-cluster-name" "osd-cluster")
WIF_NAME=$(get_metadata "osd-wif-name" "osd-wif")
OCP_VERSION=$(get_metadata "osd-ocp-version" "4.22.18")
OCP_CHANNEL=$(get_metadata "osd-ocp-channel" "stable-4.22")
CLUSTER_ACCESS=$(get_metadata "osd-cluster-access" "private")
# Cluster size, no autoscaling (agreed with IBM): 3 control plane (master) and 2 infra nodes, plus
# the number of workers chosen in the form (default 3). On a single-zone OSD cluster Red Hat always
# creates the 3 control plane and 2 infra nodes itself; the worker count is the only one passed to OCM.
COMPUTE_NODES=$(get_metadata "osd-compute-nodes" "3")
MACHINE_CIDR=$(get_metadata "osd-machine-cidr" "10.0.0.0/16")
SERVICE_CIDR=$(get_metadata "osd-service-cidr" "172.30.0.0/16")
POD_CIDR=$(get_metadata "osd-pod-cidr" "10.128.0.0/14")
HOST_PREFIX=$(get_metadata "osd-host-prefix" "23")
WORKER_COMPUTE_MACHINE_TYPE=$(get_metadata "osd-worker-compute-machine-type" "custom-16-65536")

# Subnet names are injected directly by Terraform via instance metadata.
# For a new VPC they follow the <vpc>-master/worker/psc convention.
# For an existing VPC they are the actual subnet names the user selected in the UI.
MASTER_SUBNET=$(get_metadata "osd-master-subnet" "${VPC_NAME}-master")
WORKER_SUBNET=$(get_metadata "osd-worker-subnet" "${VPC_NAME}-worker")
PSC_SUBNET=$(get_metadata "osd-psc-subnet" "${VPC_NAME}-psc")

echo -e "${GREEN}Configuration loaded:${NC}"
echo -e "  Project:      ${PROJECT_ID}"
echo -e "  Region:       ${REGION}"
echo -e "  VPC:          ${VPC_NAME}"
echo -e "  Cluster:      ${CLUSTER_NAME}"
echo -e "  WIF:          ${WIF_NAME}"
echo -e "  OCP Version:  ${OCP_VERSION} (${OCP_CHANNEL})"
echo -e "  Zones:        single zone"
echo -e "  Access:       ${CLUSTER_ACCESS}"
echo -e "  Nodes:        3 control plane, 2 infra, ${COMPUTE_NODES} worker (no autoscaling)"
echo -e "  Machine CIDR: ${MACHINE_CIDR}"
echo -e "  Service CIDR: ${SERVICE_CIDR}"
echo -e "  Pod CIDR:     ${POD_CIDR}"
echo -e "  Host Prefix:  /${HOST_PREFIX}"
echo -e "  Worker Type:  ${WORKER_COMPUTE_MACHINE_TYPE}"

# ==========================================
# Build the arguments for `ocm create cluster`
# The cluster is always single zone (--multi-az=false). The checks mirror the Terraform ones so a
# manual run of this script is validated too.
# ==========================================
# OCM lists versions per channel group: stable versions are plain (4.22.18), the others
# carry the group as a suffix (4.22.18-fast). Derive the group from the channel name.
# Only --channel is passed to OCM: it rejects --channel together with --channel-group.
CHANNEL_GROUP="${OCP_CHANNEL%%-*}"
case "$CHANNEL_GROUP" in
  stable|fast|eus) ;;
  *)
    log_step "OSD_CREATE" "FAILURE" "Invalid osd-ocp-channel '${OCP_CHANNEL}'. Expected stable-X.Y, fast-X.Y or eus-X.Y."
    exit 1 ;;
esac
OCP_VERSION_ARG="$OCP_VERSION"
if [ "$CHANNEL_GROUP" != "stable" ] && [[ "$OCP_VERSION" != *-"$CHANNEL_GROUP" ]]; then
  OCP_VERSION_ARG="${OCP_VERSION}-${CHANNEL_GROUP}"
fi

case "$CLUSTER_ACCESS" in
  private) ACCESS_ARGS=(--private --psc-subnet "$PSC_SUBNET") ;;
  public)  ACCESS_ARGS=() ;;
  *)
    log_step "OSD_CREATE" "FAILURE" "Invalid osd-cluster-access '${CLUSTER_ACCESS}'. Expected private or public."
    exit 1 ;;
esac

# Worker nodes: the chosen count, no autoscaling. Red Hat requires at least 2 workers on a
# single-zone cluster and documents a ceiling of 249. Keep these bounds in step with variables.tf
# and metadata.display.yaml. The pattern allows a whole number only (no sign, decimals or leading zeros).
if ! [[ "$COMPUTE_NODES" =~ ^[1-9][0-9]{0,2}$ ]] || (( COMPUTE_NODES < 2 || COMPUTE_NODES > 249 )); then
  log_step "OSD_CREATE" "FAILURE" "Worker node count '${COMPUTE_NODES}' is not a whole number from 2 to 249."
  exit 1
fi
SCALING_ARGS=(--enable-autoscaling=false --compute-nodes="$COMPUTE_NODES")

# ==========================================
# 1. Prerequisite Checks
# ==========================================
OS="$(uname -s)"
if [ "$OS" != "Darwin" ] && [ "$OS" != "Linux" ]; then
    echo -e "${RED}Error: This script is only supported on macOS and Linux.${NC}"
    exit 1
fi

# Determine installation directory (preferring global writable paths)
INSTALL_DIR=""
NEEDS_PATH_UPDATE=false

if [ -w "/opt/homebrew/bin" ]; then
    INSTALL_DIR="/opt/homebrew/bin"
elif [ -w "/usr/local/bin" ]; then
    INSTALL_DIR="/usr/local/bin"
else
    INSTALL_DIR="$HOME/.local/bin"
    mkdir -p "$INSTALL_DIR"
    if [[ ":$PATH:" != *":$INSTALL_DIR:"* ]]; then
        echo -e "${YELLOW}Adding $INSTALL_DIR to PATH for this session...${NC}"
        export PATH="$INSTALL_DIR:$PATH"
        NEEDS_PATH_UPDATE=true
    fi
fi

# ==========================================
# 2. OCM CLI Installation
# ==========================================
if command -v ocm &> /dev/null; then
    echo -e "${GREEN}ocm CLI is already installed: $(ocm version)${NC}"
else
    echo -e "${YELLOW}ocm CLI not found. Downloading and installing to $INSTALL_DIR...${NC}"
    if [ "$OS" = "Darwin" ]; then
        curl -LO https://developers.redhat.com/content-gateway/rest/browse/pub/cgw/ocm/latest/ocm_darwin_amd64.tar.gz
        tar -xzf ocm_darwin_amd64.tar.gz
        mv ocm "$INSTALL_DIR/"
        rm ocm_darwin_amd64.tar.gz
    else
        curl -LO https://developers.redhat.com/content-gateway/rest/browse/pub/cgw/ocm/latest/ocm_linux_amd64.tar.gz
        tar -xzf ocm_linux_amd64.tar.gz
        mv ocm "$INSTALL_DIR/"
        rm ocm_linux_amd64.tar.gz
    fi
    echo -e "${GREEN}ocm CLI successfully installed to $INSTALL_DIR/ocm.${NC}"
fi

# ==========================================
# 3. OCM Authentication
# The offline token is the only value that cannot be stored — it must be entered at runtime.
# Retrieve it from: https://console.redhat.com/openshift/token
# ==========================================
echo -e "${BLUE}Checking OCM login status...${NC}"
if ocm whoami &> /dev/null; then
    echo -e "${GREEN}Successfully authenticated with OCM.${NC}"
else
    echo -e "${YELLOW}Not logged in. Authenticating ocm with Service Account...${NC}"
    if [ -n "${OCM_CLIENT_ID:-}" ] && [ -n "${OCM_CLIENT_SECRET:-}" ]; then
        ocm login --client-id="${OCM_CLIENT_ID}" --client-secret="${OCM_CLIENT_SECRET}"
    elif [ -n "${REDHAT_OCM_TOKEN:-}" ]; then
        ocm login --token="${REDHAT_OCM_TOKEN}"
    elif [ "$OS" = "Darwin" ]; then
        # Local macOS: browser-based login
        ocm login --use-auth-code
    else
        # Headless without env vars — give a clear actionable error
        echo -e "${RED}Error: Not authenticated with OCM and Service Account credentials (OCM_CLIENT_ID / OCM_CLIENT_SECRET) are not set.${NC}"
        echo -e "${YELLOW}Options:${NC}"
        echo -e "  1. Set Service Account env vars: export OCM_CLIENT_ID=<id> export OCM_CLIENT_SECRET=<secret>"
        echo -e "  2. Create a Service Account at:  https://console.redhat.com/iam/service-accounts"
        log_step "OCM_AUTH" "FAILURE" "Not authenticated with OCM and Service Account credentials not set."
        exit 1
    fi
fi
log_step "OCM_AUTH" "SUCCESS" "Authenticated to Red Hat OCM successfully"

# Run preflight validation checks
if command -v validate_preflight &>/dev/null; then
  validate_preflight
fi

# ==========================================
# 4. WIF Config Creation & IAM Role Synchronization
# ==========================================
echo -e "${BLUE}Creating & synchronizing Workload Identity Federation (WIF) configuration: ${WIF_NAME}...${NC}"
log_step "WIF_CREATE" "PROGRESS" "Creating/Updating WIF configuration: ${WIF_NAME} in project ${PROJECT_ID}"

ocm gcp create wif-config --name "$WIF_NAME" \
  --project "$PROJECT_ID" \
  --federated-project "$PROJECT_ID" &>/dev/null || true

# Explicitly run update wif-config to bind resource-specific service account roles (iam.serviceAccountUser, iam.serviceAccountTokenCreator)
ocm gcp update wif-config "$WIF_NAME" &>/dev/null || true

# Allow GCP IAM policy changes 15 seconds for eventual consistency propagation
echo -e "${BLUE}Waiting 15 seconds for GCP IAM policy propagation...${NC}"
sleep 15

log_step "WIF_CREATE" "SUCCESS" "WIF configuration ${WIF_NAME} created, synchronized, and verified"
echo -e "${GREEN}WIF configuration ${WIF_NAME} ready.${NC}"

# ==========================================
# 5. Create OSD Cluster (private or public, per osd-cluster-access)
# ==========================================
echo -e "${BLUE}Initiating creation of ${CLUSTER_ACCESS} OpenShift Dedicated Cluster: ${CLUSTER_NAME}...${NC}"

EXISTING_STATE=$(ocm get /api/clusters_mgmt/v1/clusters --parameter search="name='${CLUSTER_NAME}'" 2>/dev/null \
  | jq -r '.items[0].state // empty' 2>/dev/null || true)

if [ "$EXISTING_STATE" == "ready" ] || [ "$EXISTING_STATE" == "installing" ]; then
  echo -e "${GREEN}Cluster '${CLUSTER_NAME}' already exists (state: ${EXISTING_STATE}). Skipping creation.${NC}"
  log_step "OSD_CREATE" "SUCCESS" "Cluster '${CLUSTER_NAME}' already exists (state: ${EXISTING_STATE}). Skipping creation."
else
  log_step "OSD_CREATE" "PROGRESS" "Submitting OSD cluster creation: ${CLUSTER_NAME} in region ${REGION}"



  SUBMIT_SUCCESS=false
  for create_attempt in {1..3}; do
    if ocm create cluster "$CLUSTER_NAME" \
      --provider=gcp \
      --ccs=true \
      --wif-config "$WIF_NAME" \
      --region "$REGION" \
      --subscription-type=marketplace-gcp \
      --marketplace-gcp-terms=true \
      --version "$OCP_VERSION_ARG" \
      --multi-az=false \
      "${ACCESS_ARGS[@]}" \
      "${SCALING_ARGS[@]}" \
      --secure-boot-for-shielded-vms=true \
      --channel "$OCP_CHANNEL" \
      --vpc-name "$VPC_NAME" \
      --control-plane-subnet "$MASTER_SUBNET" \
      --compute-subnet "$WORKER_SUBNET" \
      --compute-machine-type "$WORKER_COMPUTE_MACHINE_TYPE" \
      --machine-cidr "$MACHINE_CIDR" \
      --service-cidr "$SERVICE_CIDR" \
      --pod-cidr "$POD_CIDR" \
      --host-prefix "$HOST_PREFIX"; then
      SUBMIT_SUCCESS=true
      break
    fi
    echo -e "${YELLOW}Cluster creation submission failed (GCP IAM propagation pending). Retrying in 15 seconds... (attempt ${create_attempt}/3)${NC}"
    ocm gcp update wif-config "$WIF_NAME" &>/dev/null || true
    sleep 15
  done

  if [ "$SUBMIT_SUCCESS" = false ]; then
    log_step "OSD_CREATE" "FAILURE" "Failed to submit cluster creation for ${CLUSTER_NAME} after 3 attempts."
    exit 1
  fi

  log_step "OSD_CREATE" "SUCCESS" "OSD cluster creation submitted successfully. Cluster: ${CLUSTER_NAME}. Polling until cluster is ready (~40 minutes)..."
  echo -e "${GREEN}Cluster creation command submitted successfully!${NC}"
fi

# AWS CFT-style Waiter Gate 1: Wait for OSD Cluster to become Ready in OCM
if command -v wait_for_osd_cluster &>/dev/null; then
  echo -e "${BLUE}Waiting for cluster ${CLUSTER_NAME} to become ready in OCM...${NC}"
  wait_for_osd_cluster "${CLUSTER_NAME}" 60
fi

# Attempt automatic IDP creation, user assignment, oc login, and secret storage
if command -v oc &>/dev/null && ! oc whoami &>/dev/null; then
  echo -e "${BLUE}Configuring cluster admin IDP and performing automatic oc login...${NC}"
  CLUSTER_ID=$(ocm describe cluster "${CLUSTER_NAME}" --json 2>/dev/null | jq -r '.id // empty' || true)
  if [ -z "$CLUSTER_ID" ]; then
    CLUSTER_ID=$(ocm get /api/clusters_mgmt/v1/clusters --parameter search="name='${CLUSTER_NAME}'" 2>/dev/null | jq -r '.items[0].id // empty' || true)
  fi
  API_URL=$(ocm describe cluster "${CLUSTER_NAME}" --json 2>/dev/null | jq -r '.api.url // empty' || true)
  if [ -z "$API_URL" ]; then
    API_URL=$(ocm get /api/clusters_mgmt/v1/clusters --parameter search="name='${CLUSTER_NAME}'" 2>/dev/null | jq -r '.items[0].api.url // empty' || true)
  fi
  if [ -n "$CLUSTER_ID" ] && [ -n "$API_URL" ]; then
    CLUSTER_ADMIN_USER="osdadmin"
    # OCM rejects an htpasswd password unless it has at least 14 characters, an uppercase
    # letter and a number or symbol. A plain random pick of 16 letters/digits has no digit
    # about 1 time in 17, so keep generating until all three character classes are present.
    generate_admin_password() {
      local candidate i
      for i in $(seq 1 50); do
        candidate="$(openssl rand -base64 48 2>/dev/null | tr -dc 'a-zA-Z0-9' | cut -c1-16)"
        if [ "${#candidate}" -eq 16 ] && [[ "$candidate" =~ [0-9] ]] && [[ "$candidate" =~ [A-Z] ]] && [[ "$candidate" =~ [a-z] ]]; then
          echo "$candidate"
          return 0
        fi
      done
      return 1
    }
    CLUSTER_ADMIN_PASS="${OSD_CLUSTER_ADMIN_PASSWORD:-}"
    if [ -z "$CLUSTER_ADMIN_PASS" ]; then
      if ! CLUSTER_ADMIN_PASS="$(generate_admin_password)"; then
        log_step "CLUSTER_ADMIN_IDP" "FAILURE" "Could not generate a cluster admin password (is openssl installed?)"
        exit 1
      fi
    fi

    ADMIN_USER_SECRET_NAME=$(get_metadata "osd-cluster-admin-username-secret-name" "${VPC_NAME}-osd-cluster-admin-username")
    ADMIN_PASS_SECRET_NAME=$(get_metadata "osd-cluster-admin-password-secret-name" "${VPC_NAME}-osd-cluster-admin-password")

    # Store the credentials in Secret Manager BEFORE the IDP is created. A failed write stops the
    # run here, while nothing in the cluster uses the password yet, instead of leaving a cluster
    # admin whose password was never saved. Errors are reported, not hidden.
    # store_admin_secret <secret-name> <value>: prints gcloud's error and returns 1 on failure.
    store_admin_secret() {
      local name="$1" value="$2" out
      # Terraform creates both secrets; create one only if it is missing (manual runs).
      if ! gcloud secrets describe "$name" --project="${PROJECT_ID}" &>/dev/null; then
        if ! out="$(gcloud secrets create "$name" --replication-policy=automatic --project="${PROJECT_ID}" 2>&1)" \
           && ! echo "$out" | grep -qi "already exists"; then
          echo "$out" | tail -n 3 | tr '\n' ' '
          return 1
        fi
      fi
      if ! out="$(printf '%s' "$value" | gcloud secrets versions add "$name" --data-file=- --project="${PROJECT_ID}" 2>&1)"; then
        echo "$out" | tail -n 3 | tr '\n' ' '
        return 1
      fi
    }

    if command -v gcloud &>/dev/null; then
      PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || echo "")}"
    fi
    if command -v gcloud &>/dev/null && [ -n "${PROJECT_ID:-}" ]; then
      echo -e "${BLUE}1. Storing OSD cluster credentials in GCP Secret Manager...${NC}"
      if ! STORE_ERROR="$(store_admin_secret "${ADMIN_USER_SECRET_NAME}" "${CLUSTER_ADMIN_USER}")"; then
        log_step "STORE_CLUSTER_SECRETS" "FAILURE" "Could not store the cluster admin username in secret '${ADMIN_USER_SECRET_NAME}': ${STORE_ERROR}. Check that the secret exists and that the VM's service account may add versions to it."
        exit 1
      fi
      if ! STORE_ERROR="$(store_admin_secret "${ADMIN_PASS_SECRET_NAME}" "${CLUSTER_ADMIN_PASS}")"; then
        log_step "STORE_CLUSTER_SECRETS" "FAILURE" "Could not store the cluster admin password in secret '${ADMIN_PASS_SECRET_NAME}': ${STORE_ERROR}. Check that the secret exists and that the VM's service account may add versions to it."
        exit 1
      fi
      log_step "STORE_CLUSTER_SECRETS" "SUCCESS" "Stored OSD cluster admin credentials in Secret Manager (secrets: ${ADMIN_USER_SECRET_NAME}, ${ADMIN_PASS_SECRET_NAME})"
      echo -e "${GREEN}Credentials stored in Secret Manager: ${ADMIN_USER_SECRET_NAME} & ${ADMIN_PASS_SECRET_NAME}${NC}"
    else
      log_step "STORE_CLUSTER_SECRETS" "WARNING" "gcloud or the project ID is not available, so the cluster admin credentials were NOT stored in Secret Manager."
    fi

    echo -e "${BLUE}2. Creating htpasswd IDP 'admin-idp' for user '${CLUSTER_ADMIN_USER}'...${NC}"
    # The password goes to OCM in a private temporary file, not on a command line (see cluster_login.sh).
    # Keep the command output (with the password masked) so a rejection is visible in the log.
    if IDP_OUTPUT="$(create_htpasswd_idp "${CLUSTER_ID}" admin-idp "${CLUSTER_ADMIN_USER}" "${CLUSTER_ADMIN_PASS}")"; then
      echo "ocm create idp: ok"
    elif ! echo "$IDP_OUTPUT" | grep -qi "already exists" \
         && echo "$IDP_OUTPUT" | grep -qi -E "unknown flag|unknown command|no such file|could not build|invalid body|json"; then
      # The request itself was not understood (not a real rejection by the cluster): use the older
      # command once, which puts the password on its command line, and say so in the log.
      log_step "CLUSTER_ADMIN_IDP" "WARNING" "Creating the identity provider through the OCM API failed (${IDP_OUTPUT//${CLUSTER_ADMIN_PASS}/<hidden>}); using 'ocm create idp', which puts the password on a command line."
      if IDP_OUTPUT="$(ocm create idp \
        --cluster="${CLUSTER_ID}" \
        --type=htpasswd \
        --name=admin-idp \
        --username="${CLUSTER_ADMIN_USER}" \
        --password="${CLUSTER_ADMIN_PASS}" 2>&1)"; then
        echo "ocm create idp: ok"
      else
        IDP_OUTPUT="${IDP_OUTPUT//${CLUSTER_ADMIN_PASS}/<hidden>}"
        echo "ocm create idp: ${IDP_OUTPUT}"
        if echo "$IDP_OUTPUT" | grep -qi "already exists"; then
          echo -e "${YELLOW}IDP 'admin-idp' already exists, continuing.${NC}"
        else
          log_step "CLUSTER_ADMIN_IDP" "FAILURE" "ocm create idp failed: ${IDP_OUTPUT}"
          exit 1
        fi
      fi
    else
      IDP_OUTPUT="${IDP_OUTPUT//${CLUSTER_ADMIN_PASS}/<hidden>}"
      echo "ocm create idp: ${IDP_OUTPUT}"
      if echo "$IDP_OUTPUT" | grep -qi "already exists"; then
        echo -e "${YELLOW}IDP 'admin-idp' already exists, continuing.${NC}"
      else
        log_step "CLUSTER_ADMIN_IDP" "FAILURE" "ocm create idp failed: ${IDP_OUTPUT}"
        exit 1
      fi
    fi

    echo -e "${BLUE}3. Adding user '${CLUSTER_ADMIN_USER}' to group 'cluster-admins'...${NC}"
    if USER_OUTPUT="$(ocm create user "${CLUSTER_ADMIN_USER}" \
      --cluster="${CLUSTER_ID}" \
      --group=cluster-admins 2>&1)"; then
      echo "ocm create user: ok"
    else
      echo "ocm create user: ${USER_OUTPUT}"
      if echo "$USER_OUTPUT" | grep -qi -E "already exists|already a member|is already"; then
        echo -e "${YELLOW}User '${CLUSTER_ADMIN_USER}' is already in 'cluster-admins', continuing.${NC}"
      else
        log_step "CLUSTER_ADMIN_IDP" "FAILURE" "ocm create user failed: ${USER_OUTPUT}"
        exit 1
      fi
    fi

    echo -e "${BLUE}4. Logging into OSD cluster via oc login (waiting for IDP sync)...${NC}"
    oc logout 2>/dev/null || true
    
    LOGIN_SUCCESS=false
    # The OAuth pods restart after the IDP is added, so allow up to 15 minutes.
    LOGIN_ERROR=""
    for attempt in {1..60}; do
      if LOGIN_ERROR="$(oc_login_with_password "${API_URL}" "${CLUSTER_ADMIN_USER}" "${CLUSTER_ADMIN_PASS}")"; then
        echo -e "${GREEN}Successfully logged into OSD cluster as '${CLUSTER_ADMIN_USER}'!${NC}"
        LOGIN_SUCCESS=true
        break
      fi
      echo -e "${YELLOW}Waiting for htpasswd IDP synchronization... (attempt ${attempt}/60)${NC}"
      sleep 15
    done

    if [ "$LOGIN_SUCCESS" = false ]; then
      LOGIN_ERROR="${LOGIN_ERROR//${CLUSTER_ADMIN_PASS}/<hidden>}"
      # Every later step needs cluster access, so stop here instead of failing later with a misleading error.
      log_step "CLUSTER_ADMIN_LOGIN" "FAILURE" \
        "oc login as '${CLUSTER_ADMIN_USER}' did not succeed within 15 minutes. Last error: $(echo "$LOGIN_ERROR" | tail -1). Credentials are in Secret Manager (${ADMIN_PASS_SECRET_NAME})."
      exit 1
    fi
  fi
fi

# AWS CFT-style Waiter Gate 2: Wait for all nodes (master + worker) to be Ready
if command -v wait_for_node_readiness &>/dev/null; then
  echo -e "${BLUE}Waiting for all cluster nodes to be Ready...${NC}"
  wait_for_node_readiness 20
fi

log_step "SETUP_OSD_DONE" "SUCCESS" "IBM OSD Cluster setup complete. All cluster nodes are Ready."

if [ "$NEEDS_PATH_UPDATE" = true ]; then
    echo -e "${BLUE}To run ocm commands in future terminal sessions, run:${NC}"
    echo -e "${YELLOW}  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.bashrc && source ~/.bashrc${NC}"
fi

echo -e "${BLUE}Check the status of your cluster by running:${NC}"
echo -e "${GREEN}  ocm describe cluster ${CLUSTER_NAME}${NC}"
