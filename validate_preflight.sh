#!/bin/bash

if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi
declare -F log_summary >/dev/null || log_summary() { :; }

validate_preflight() {
  log_step "PREFLIGHT" "PROGRESS" "Running preflight validation checks"

  if ! curl -sf -H "Metadata-Flavor: Google" \
    http://metadata.google.internal/computeMetadata/v1/ > /dev/null; then
    log_step "PREFLIGHT" "FAILURE" "GCE metadata server not reachable"
    log_summary 1 "Metadata server" "FAILURE" "The VM cannot reach the GCE metadata server."
    exit 1
  fi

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
        log_summary 1 "Required tools" "FAILURE" "Required tool '$tool' is not installed on the deployment VM."
        exit 1
      fi
    done
  fi

  log_summary 1 "Required tools" "SUCCESS" "All required command-line tools are installed on the deployment VM."

  local METADATA_BASE="http://metadata.google.internal/computeMetadata/v1/instance/attributes"
  for key in osd-project-id osd-region osd-vpc-name osd-cluster-name \
             osd-scripts-repo-url osd-machine-cidr osd-service-cidr osd-pod-cidr; do
    local val
    val=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/${key}" 2>/dev/null || true)
    if [ -z "$val" ]; then
      log_step "PREFLIGHT" "FAILURE" "Required instance metadata key missing: $key. Check Terraform variables."
      log_summary 1 "Deployment settings" "FAILURE" "Required deployment setting '$key' is missing from the VM metadata."
      exit 1
    fi
  done
  log_summary 1 "Deployment settings" "SUCCESS" "All required deployment settings are present."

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

    _gcloud_check() {
      local err_output
      if err_output=$("$@" 2>&1 >/dev/null); then return 0; fi
      if echo "$err_output" | grep -qi "permission\|PERMISSION_DENIED\|Required.*permission\|403"; then
        return 2
      fi
      return 1
    }

    local vpc_rc=0
    _gcloud_check gcloud compute networks describe "$VPC_NAME" \
      --project="$PROJECT_ID" --format="value(name)" || vpc_rc=$?
    if [ $vpc_rc -eq 1 ]; then
      log_step "PREFLIGHT" "FAILURE" \
        "VPC '$VPC_NAME' does not exist in project '$PROJECT_ID'. Create the VPC as a prerequisite before deploying. See EXISTING_VPC.md."
      log_summary 1 "VPC network" "FAILURE" "VPC '$VPC_NAME' does not exist in project '$PROJECT_ID'. Create it before deploying."
      exit 1
    elif [ $vpc_rc -eq 2 ]; then
      log_step "PREFLIGHT" "WARNING" \
        "Cannot verify VPC '$VPC_NAME' — missing compute.networks.get permission on the Bastion SA. Skipping VPC existence check. Run 'terraform apply' to update IAM roles."
      log_summary 1 "VPC network" "PROGRESS" "VPC '$VPC_NAME' could not be verified (permission denied). Check skipped."
    else
      log_step "PREFLIGHT" "SUCCESS" "VPC '$VPC_NAME' found."
      log_summary 1 "VPC network" "SUCCESS" "VPC '$VPC_NAME' found."
    fi

    if [ -n "$MASTER_SUBNET" ] && [ -n "$REGION" ]; then
      local mrc=0
      _gcloud_check gcloud compute networks subnets describe "$MASTER_SUBNET" \
        --region="$REGION" --project="$PROJECT_ID" --format="value(name)" || mrc=$?
      if [ $mrc -eq 1 ]; then
        log_step "PREFLIGHT" "FAILURE" \
          "Master subnet '$MASTER_SUBNET' does not exist in region '$REGION'. Create it as a prerequisite. See EXISTING_VPC.md."
        log_summary 1 "Master subnet" "FAILURE" "Master subnet '$MASTER_SUBNET' does not exist in region '$REGION'. Create it before deploying."
        exit 1
      elif [ $mrc -eq 2 ]; then
        log_step "PREFLIGHT" "WARNING" "Cannot verify master subnet '$MASTER_SUBNET' — permission denied. Skipping."
        log_summary 1 "Master subnet" "PROGRESS" "Master subnet '$MASTER_SUBNET' could not be verified (permission denied). Check skipped."
      else
        log_step "PREFLIGHT" "SUCCESS" "Master subnet '$MASTER_SUBNET' found."
        log_summary 1 "Master subnet" "SUCCESS" "Master subnet '$MASTER_SUBNET' found in region '$REGION'."
      fi
    fi

    if [ -n "$WORKER_SUBNET" ] && [ -n "$REGION" ]; then
      local wrc=0
      _gcloud_check gcloud compute networks subnets describe "$WORKER_SUBNET" \
        --region="$REGION" --project="$PROJECT_ID" --format="value(name)" || wrc=$?
      if [ $wrc -eq 1 ]; then
        log_step "PREFLIGHT" "FAILURE" \
          "Worker subnet '$WORKER_SUBNET' does not exist in region '$REGION'. Create it as a prerequisite. See EXISTING_VPC.md."
        log_summary 1 "Worker subnet" "FAILURE" "Worker subnet '$WORKER_SUBNET' does not exist in region '$REGION'. Create it before deploying."
        exit 1
      elif [ $wrc -eq 2 ]; then
        log_step "PREFLIGHT" "WARNING" "Cannot verify worker subnet '$WORKER_SUBNET' — permission denied. Skipping."
        log_summary 1 "Worker subnet" "PROGRESS" "Worker subnet '$WORKER_SUBNET' could not be verified (permission denied). Check skipped."
      else
        log_step "PREFLIGHT" "SUCCESS" "Worker subnet '$WORKER_SUBNET' found."
        log_summary 1 "Worker subnet" "SUCCESS" "Worker subnet '$WORKER_SUBNET' found in region '$REGION'."
      fi
    fi

    if [ "$CLUSTER_ACCESS" = "public" ]; then
      log_step "PREFLIGHT" "PROGRESS" "Public cluster selected — skipping PSC subnet check."
      log_summary 1 "PSC subnet" "SUCCESS" "Public cluster selected, so the PSC subnet is not used and was not checked."
    elif [ -n "$PSC_SUBNET" ] && [ -n "$REGION" ]; then
      local PSC_PURPOSE psc_err
      psc_err=$(gcloud compute networks subnets describe "$PSC_SUBNET" \
        --region="$REGION" --project="$PROJECT_ID" --format="value(purpose)" 2>&1 >/dev/null || true)
      PSC_PURPOSE=$(gcloud compute networks subnets describe "$PSC_SUBNET" \
        --region="$REGION" --project="$PROJECT_ID" --format="value(purpose)" 2>/dev/null || echo "")
      if echo "$psc_err" | grep -qi "permission\|PERMISSION_DENIED\|Required.*permission\|403"; then
        log_step "PREFLIGHT" "WARNING" "Cannot verify PSC subnet '$PSC_SUBNET' — permission denied. Skipping."
        log_summary 1 "PSC subnet" "PROGRESS" "PSC subnet '$PSC_SUBNET' could not be verified (permission denied). Check skipped."
      elif [ -z "$PSC_PURPOSE" ]; then
        log_step "PREFLIGHT" "FAILURE" \
          "PSC subnet '$PSC_SUBNET' does not exist in region '$REGION'. Create it with purpose=PRIVATE_SERVICE_CONNECT. See EXISTING_VPC.md."
        log_summary 1 "PSC subnet" "FAILURE" "PSC subnet '$PSC_SUBNET' does not exist in region '$REGION'. Create it with purpose PRIVATE_SERVICE_CONNECT."
        exit 1
      elif [ "$PSC_PURPOSE" != "PRIVATE_SERVICE_CONNECT" ]; then
        log_step "PREFLIGHT" "FAILURE" \
          "PSC subnet '$PSC_SUBNET' has incorrect purpose '$PSC_PURPOSE'. It must be set to PRIVATE_SERVICE_CONNECT. See EXISTING_VPC.md."
        log_summary 1 "PSC subnet" "FAILURE" "PSC subnet '$PSC_SUBNET' has purpose '$PSC_PURPOSE'. It must be PRIVATE_SERVICE_CONNECT."
        exit 1
      else
        log_step "PREFLIGHT" "SUCCESS" "PSC subnet '$PSC_SUBNET' found with correct purpose (PRIVATE_SERVICE_CONNECT)."
        log_summary 1 "PSC subnet" "SUCCESS" "PSC subnet '$PSC_SUBNET' found with purpose PRIVATE_SERVICE_CONNECT."

        local OWN_CLUSTER PSC_ATTACHMENTS PSC_USED_BY
        OWN_CLUSTER=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-cluster-name" 2>/dev/null || echo "")
        if PSC_ATTACHMENTS=$(gcloud compute service-attachments list --project="$PROJECT_ID" \
              --format="value(name,natSubnets)" 2>/dev/null); then
          PSC_USED_BY=$(echo "$PSC_ATTACHMENTS" \
            | grep -E "/regions/${REGION}/subnetworks/${PSC_SUBNET}([^a-z0-9-]|\$)" \
            | awk '{print $1}' | grep -v -E "^${OWN_CLUSTER:-no-cluster-name}-" | head -n 1 || true)
          if [ -n "$PSC_USED_BY" ]; then
            log_step "PREFLIGHT" "FAILURE" \
              "PSC subnet '$PSC_SUBNET' is already used by another private cluster (service attachment '$PSC_USED_BY'). Each private cluster needs its own PSC subnet. Choose another PSC subnet or delete that cluster first."
            log_summary 1 "PSC subnet availability" "FAILURE" "PSC subnet '$PSC_SUBNET' is already used by another private cluster (service attachment '$PSC_USED_BY'). Each private cluster needs its own PSC subnet. Choose another PSC subnet or delete that cluster first."
            exit 1
          fi
          log_step "PREFLIGHT" "SUCCESS" "PSC subnet '$PSC_SUBNET' is not used by another cluster."
          log_summary 1 "PSC subnet availability" "SUCCESS" "PSC subnet '$PSC_SUBNET' is not used by another cluster."
        else
          log_step "PREFLIGHT" "WARNING" "Cannot check whether PSC subnet '$PSC_SUBNET' is already in use (service attachments could not be listed). Skipping."
          log_summary 1 "PSC subnet availability" "PROGRESS" "Could not check whether PSC subnet '$PSC_SUBNET' is already in use. Check skipped."
        fi
      fi
    fi
  else
    log_step "PREFLIGHT" "PROGRESS" "Skipping VPC existence check — project or VPC name not available from metadata."
  fi

  if ! ocm whoami &>/dev/null; then
    log_step "PREFLIGHT" "FAILURE" "Not authenticated with OCM. Authenticate with OCM before proceeding."
    log_summary 1 "Red Hat login" "FAILURE" "The deployment VM is not logged in to Red Hat OpenShift Cluster Manager. Check the Red Hat client ID and client secret." "$(summary_full_log_url 2>/dev/null || true)"
    exit 1
  fi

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
  log_summary 1 "Pre-checks" "SUCCESS" "All pre-checks passed."
}
