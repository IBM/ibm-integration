#!/bin/bash
# validate_preflight.sh
# Preflight validation for IBM OpenShift Dedicated (OSD) deployment on GCP.
# Sourced by setup_osd.sh — do not run directly.

# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi

validate_preflight() {
  log_step "PREFLIGHT" "PROGRESS" "Running preflight validation checks"

  # ── 1. Metadata reachability ──────────────────────────────────────────────
  if ! curl -sf -H "Metadata-Flavor: Google" \
    http://metadata.google.internal/computeMetadata/v1/ > /dev/null; then
    log_step "PREFLIGHT" "FAILURE" "GCE metadata server not reachable"
    exit 1
  fi

  # ── 2. Required tools present ─────────────────────────────────────────────
  # Retry up to 3 times (30s apart) to handle the startup race where
  # validate_preflight is called while startup.sh is still installing tools.
  local all_present attempt
  for attempt in 1 2 3; do
    all_present=true
    for tool in ocm oc kubectl gcloud jq terraform; do
      if ! command -v "$tool" &>/dev/null; then
        all_present=false
        break
      fi
    done
    if $all_present; then
      break
    fi
    log_step "PREFLIGHT" "PROGRESS" \
      "Required tools not ready yet (attempt ${attempt}/3). Retrying in 30s..."
    sleep 30
  done

  if ! $all_present; then
    for tool in ocm oc kubectl gcloud jq terraform; do
      if ! command -v "$tool" &>/dev/null; then
        log_step "PREFLIGHT" "FAILURE" \
          "Required tool not found after 3 attempts: $tool. Startup script may not have completed."
        exit 1
      fi
    done
  fi

  # ── 3. Required metadata keys present ────────────────────────────────────
  local METADATA_BASE="http://metadata.google.internal/computeMetadata/v1/instance/attributes"
  for key in osd-project-id osd-region osd-vpc-name osd-cluster-name \
             osd-scripts-repo-url osd-machine-cidr osd-service-cidr osd-pod-cidr; do
    local val
    val=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/${key}" 2>/dev/null || true)
    if [ -z "$val" ]; then
      log_step "PREFLIGHT" "FAILURE" "Required instance metadata key missing: $key. Check Terraform variables."
      exit 1
    fi
  done

  # ── 4. Validate existing VPC and subnets exist in GCP ────────────────────
  # Since customers pre-create the VPC/subnets/NAT, we verify they actually
  # exist before attempting OSD cluster creation — fail fast with a clear error.
  local PROJECT_ID VPC_NAME MASTER_SUBNET WORKER_SUBNET PSC_SUBNET REGION CLUSTER_ACCESS
  PROJECT_ID=$(curl -sf -H "Metadata-Flavor: Google" \
    http://metadata.google.internal/computeMetadata/v1/project/project-id 2>/dev/null || echo "")
  VPC_NAME=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-vpc-name" 2>/dev/null || echo "")
  MASTER_SUBNET=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-master-subnet" 2>/dev/null || echo "")
  WORKER_SUBNET=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-worker-subnet" 2>/dev/null || echo "")
  PSC_SUBNET=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-psc-subnet" 2>/dev/null || echo "")
  REGION=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-region" 2>/dev/null || echo "")
  CLUSTER_ACCESS=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-cluster-access" 2>/dev/null || echo "private")

  if [ -n "$PROJECT_ID" ] && [ -n "$VPC_NAME" ]; then
    log_step "PREFLIGHT" "PROGRESS" "Verifying existing VPC '$VPC_NAME' exists in project '$PROJECT_ID'..."

    # Helper: run gcloud describe and distinguish "permission denied" vs "not found"
    # Returns: 0=found, 1=not_found, 2=permission_denied
    # The callers run under `set -e`, so the failing command is tested inside `if` here and the
    # result is collected with `|| rc=$?` at each call. A bare failing command would end the
    # script before the result could be looked at.
    _gcloud_check() {
      local err_output
      if err_output=$("$@" 2>&1 >/dev/null); then return 0; fi
      if echo "$err_output" | grep -qi "permission\|PERMISSION_DENIED\|Required.*permission\|403"; then
        return 2
      fi
      return 1
    }

    # Check VPC exists
    local vpc_rc=0
    _gcloud_check gcloud compute networks describe "$VPC_NAME" \
      --project="$PROJECT_ID" --format="value(name)" || vpc_rc=$?
    if [ $vpc_rc -eq 1 ]; then
      log_step "PREFLIGHT" "FAILURE" \
        "VPC '$VPC_NAME' does not exist in project '$PROJECT_ID'. Create the VPC as a prerequisite before deploying. See EXISTING_VPC.md."
      exit 1
    elif [ $vpc_rc -eq 2 ]; then
      log_step "PREFLIGHT" "WARNING" \
        "Cannot verify VPC '$VPC_NAME' — missing compute.networks.get permission on the Bastion SA. Skipping VPC existence check. Run 'terraform apply' to update IAM roles."
    else
      log_step "PREFLIGHT" "SUCCESS" "VPC '$VPC_NAME' found."
    fi

    # Check master subnet exists
    if [ -n "$MASTER_SUBNET" ] && [ -n "$REGION" ]; then
      local mrc=0
      _gcloud_check gcloud compute networks subnets describe "$MASTER_SUBNET" \
        --region="$REGION" --project="$PROJECT_ID" --format="value(name)" || mrc=$?
      if [ $mrc -eq 1 ]; then
        log_step "PREFLIGHT" "FAILURE" \
          "Master subnet '$MASTER_SUBNET' does not exist in region '$REGION'. Create it as a prerequisite. See EXISTING_VPC.md."
        exit 1
      elif [ $mrc -eq 2 ]; then
        log_step "PREFLIGHT" "WARNING" "Cannot verify master subnet '$MASTER_SUBNET' — permission denied. Skipping."
      else
        log_step "PREFLIGHT" "SUCCESS" "Master subnet '$MASTER_SUBNET' found."
      fi
    fi

    # Check worker subnet exists
    if [ -n "$WORKER_SUBNET" ] && [ -n "$REGION" ]; then
      local wrc=0
      _gcloud_check gcloud compute networks subnets describe "$WORKER_SUBNET" \
        --region="$REGION" --project="$PROJECT_ID" --format="value(name)" || wrc=$?
      if [ $wrc -eq 1 ]; then
        log_step "PREFLIGHT" "FAILURE" \
          "Worker subnet '$WORKER_SUBNET' does not exist in region '$REGION'. Create it as a prerequisite. See EXISTING_VPC.md."
        exit 1
      elif [ $wrc -eq 2 ]; then
        log_step "PREFLIGHT" "WARNING" "Cannot verify worker subnet '$WORKER_SUBNET' — permission denied. Skipping."
      else
        log_step "PREFLIGHT" "SUCCESS" "Worker subnet '$WORKER_SUBNET' found."
      fi
    fi

    # Check PSC subnet exists and has correct purpose (private clusters only)
    if [ "$CLUSTER_ACCESS" = "public" ]; then
      log_step "PREFLIGHT" "PROGRESS" "Public cluster selected — skipping PSC subnet check."
    elif [ -n "$PSC_SUBNET" ] && [ -n "$REGION" ]; then
      local PSC_PURPOSE psc_err
      psc_err=$(gcloud compute networks subnets describe "$PSC_SUBNET" \
        --region="$REGION" --project="$PROJECT_ID" --format="value(purpose)" 2>&1 >/dev/null || true)
      PSC_PURPOSE=$(gcloud compute networks subnets describe "$PSC_SUBNET" \
        --region="$REGION" --project="$PROJECT_ID" --format="value(purpose)" 2>/dev/null || echo "")
      if echo "$psc_err" | grep -qi "permission\|PERMISSION_DENIED\|Required.*permission\|403"; then
        log_step "PREFLIGHT" "WARNING" "Cannot verify PSC subnet '$PSC_SUBNET' — permission denied. Skipping."
      elif [ -z "$PSC_PURPOSE" ]; then
        log_step "PREFLIGHT" "FAILURE" \
          "PSC subnet '$PSC_SUBNET' does not exist in region '$REGION'. Create it with purpose=PRIVATE_SERVICE_CONNECT. See EXISTING_VPC.md."
        exit 1
      elif [ "$PSC_PURPOSE" != "PRIVATE_SERVICE_CONNECT" ]; then
        log_step "PREFLIGHT" "FAILURE" \
          "PSC subnet '$PSC_SUBNET' has incorrect purpose '$PSC_PURPOSE'. It must be set to PRIVATE_SERVICE_CONNECT. See EXISTING_VPC.md."
        exit 1
      else
        log_step "PREFLIGHT" "SUCCESS" "PSC subnet '$PSC_SUBNET' found with correct purpose (PRIVATE_SERVICE_CONNECT)."
      fi
    fi
  else
    log_step "PREFLIGHT" "PROGRESS" "Skipping VPC existence check — project or VPC name not available from metadata."
  fi

  # ── 5. OCM auth check ─────────────────────────────────────────────────────
  if ! ocm whoami &>/dev/null; then
    log_step "PREFLIGHT" "FAILURE" "Not authenticated with OCM. Authenticate with OCM before proceeding."
    exit 1
  fi

  # ── 6. Check for cluster name conflicts ───────────────────────────────────
  local CLUSTER_NAME
  CLUSTER_NAME=$(curl -sf -H "Metadata-Flavor: Google" \
    "${METADATA_BASE}/osd-cluster-name" 2>/dev/null || echo "")
  if [ -n "$CLUSTER_NAME" ]; then
    if ocm list clusters --columns name 2>/dev/null | grep -qw "$CLUSTER_NAME"; then
      log_step "PREFLIGHT" "WARNING" \
        "Cluster '$CLUSTER_NAME' already exists in OCM. setup_osd.sh will skip creation and configure existing cluster."
    fi
  fi

  log_step "PREFLIGHT" "SUCCESS" "All preflight checks passed."
}
