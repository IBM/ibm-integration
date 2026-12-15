#!/bin/bash
# wait_for.sh
# Shared polling waiter functions for IBM OSD deployment on GCP.
# Sourced by setup_osd.sh and deploy_grafana.sh — do not execute directly.

# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi

# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/cluster_login.sh ]; then
  source /opt/osd-scripts/cluster_login.sh
fi

# ── wait_for_osd_cluster ───────────────────────────────────────────────────────
# Polls OCM until cluster state = "ready"
# Usage: wait_for_osd_cluster CLUSTER_NAME [TIMEOUT_MINUTES]
wait_for_osd_cluster() {
  local CLUSTER="$1"
  local TIMEOUT="${2:-60}"            # default 60 minutes (OSD takes ~40 min)
  local INTERVAL=60                   # poll every 60 seconds
  local MAX=$(( TIMEOUT * 60 / INTERVAL ))
  local count=0

  log_step "OSD_CLUSTER_WAIT" "PROGRESS" \
    "Polling for cluster '$CLUSTER' to become ready (timeout: ${TIMEOUT}min, polling every ${INTERVAL}s)"

  while true; do
    local STATE
    STATE=$(ocm describe cluster "$CLUSTER" --json 2>/dev/null \
      | jq -r '.state // .status.state // empty' 2>/dev/null || true)

    if [ -z "$STATE" ]; then
      STATE=$(ocm get /api/clusters_mgmt/v1/clusters --parameter search="name='$CLUSTER'" 2>/dev/null \
        | jq -r '.items[0].state // .items[0].status.state // empty' 2>/dev/null || true)
    fi

    STATE="${STATE:-unknown}"

    if [[ "$STATE" == "ready" ]]; then
      log_step "OSD_CLUSTER_WAIT" "SUCCESS" "Cluster '$CLUSTER' is ready"
      return 0
    fi

    if [[ "$STATE" == "error" ]]; then
      local MSG
      MSG=$(ocm describe cluster "$CLUSTER" --json 2>/dev/null \
        | jq -r '.status.description // .description // "no details"' 2>/dev/null || echo "no details")
      log_step "OSD_CLUSTER_WAIT" "FAILURE" \
        "Cluster '$CLUSTER' entered error state: $MSG"
      exit 1
    fi

    count=$(( count + 1 ))
    if (( count > MAX )); then
      log_step "OSD_CLUSTER_WAIT" "FAILURE" \
        "Timeout: cluster '$CLUSTER' not ready after ${TIMEOUT} minutes. State: $STATE"
      exit 1
    fi

    echo "INFO: Cluster '$CLUSTER' state='$STATE'. Waited $(( count * INTERVAL / 60 ))min / ${TIMEOUT}min."
    sleep "$INTERVAL"
  done
}

# ── wait_for_cluster_operators ────────────────────────────────────────────────
# Polls oc until NO cluster operator is degraded or progressing.
# Usage: wait_for_cluster_operators [TIMEOUT_MINUTES]
wait_for_cluster_operators() {
  local TIMEOUT="${1:-30}"
  local INTERVAL=60
  local MAX=$(( TIMEOUT * 60 / INTERVAL ))
  local count=0

  log_step "CLUSTER_OPERATORS" "PROGRESS" \
    "Waiting for all cluster operators to be available (timeout: ${TIMEOUT}min)"

  while true; do
    local DEGRADED PROGRESSING
    DEGRADED=$(oc get clusteroperators -o json 2>/dev/null \
      | jq '[.items[]? | select(.status.conditions[]? | select(.type=="Degraded" and .status=="True"))] | length' || echo "99")
    PROGRESSING=$(oc get clusteroperators -o json 2>/dev/null \
      | jq '[.items[]? | select(.status.conditions[]? | select(.type=="Progressing" and .status=="True"))] | length' || echo "99")

    if [[ "$DEGRADED" == "0" && "$PROGRESSING" == "0" ]]; then
      log_step "CLUSTER_OPERATORS" "SUCCESS" "All cluster operators are available and healthy"
      return 0
    fi

    count=$(( count + 1 ))
    if (( count > MAX )); then
      log_step "CLUSTER_OPERATORS" "FAILURE" \
        "Timeout: cluster operators not healthy after ${TIMEOUT}min. Degraded: $DEGRADED, Progressing: $PROGRESSING"
      exit 1
    fi

    echo "INFO: Cluster operators not ready (Degraded=$DEGRADED, Progressing=$PROGRESSING). Waited $(( count * INTERVAL / 60 ))min / ${TIMEOUT}min."
    sleep "$INTERVAL"
  done
}

# ── 2stcc9edrajlri5a3tdgqo9l8gi20u78 ───────────────────────────────────────────────────
# Polls oc until all nodes are Ready (worker + master).
# Usage: wait_for_node_readiness [TIMEOUT_MINUTES]
wait_for_node_readiness() {
  local TIMEOUT="${1:-20}"
  local INTERVAL=30
  local MAX=$(( TIMEOUT * 60 / INTERVAL ))
  local count=0

  log_step "NODE_READINESS" "PROGRESS" \
    "Waiting for all cluster nodes to be Ready (timeout: ${TIMEOUT}min)"

  while true; do
    if ! oc whoami &>/dev/null; then
      # Attempt auto login using secrets in Secret Manager if present
      local METADATA_BASE="http://metadata.google.internal/computeMetadata/v1/instance/attributes"
      local ADMIN_PASS_SECRET
      ADMIN_PASS_SECRET=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-cluster-admin-password-secret-name" 2>/dev/null || echo "")
      local CLUSTER_NAME_VAL
      CLUSTER_NAME_VAL=$(curl -sf -H "Metadata-Flavor: Google" "${METADATA_BASE}/osd-cluster-name" 2>/dev/null || echo "")
      local PROJ_ID
      PROJ_ID=$(curl -sf -H "Metadata-Flavor: Google" http://metadata.google.internal/computeMetadata/v1/project/project-id 2>/dev/null || echo "")

      if [ -n "$ADMIN_PASS_SECRET" ] && [ -n "$PROJ_ID" ] && [ -n "$CLUSTER_NAME_VAL" ]; then
        local PASS USER API_URL
        PASS=$(gcloud secrets versions access latest --secret="${ADMIN_PASS_SECRET}" --project="${PROJ_ID}" 2>/dev/null || true)
        USER="osdadmin"
        API_URL=$(ocm describe cluster "${CLUSTER_NAME_VAL}" --json 2>/dev/null | jq -r '.api.url // empty' 2>/dev/null || true)
        if [ -n "$PASS" ] && [ -n "$API_URL" ]; then
          oc_login_with_password "${API_URL}" "${USER}" "${PASS}" &>/dev/null || true
        fi
      fi
    fi

    local NODES_OUTPUT
    NODES_OUTPUT=$(oc get nodes --no-headers 2>/dev/null || true)

    local NOT_READY
    if [ -z "$NODES_OUTPUT" ]; then
      NOT_READY=999
    else
      NOT_READY=$(echo "$NODES_OUTPUT" | (grep -v " Ready" || true) | wc -l | tr -d ' \t\n')
    fi

    if [ "$NOT_READY" -eq 0 ] 2>/dev/null && [ -n "$NODES_OUTPUT" ]; then
      local TOTAL
      TOTAL=$(echo "$NODES_OUTPUT" | wc -l | tr -d ' \t\n')
      log_step "NODE_READINESS" "SUCCESS" "All $TOTAL cluster nodes are Ready"
      return 0
    fi

    count=$(( count + 1 ))
    if (( count > MAX )); then
      log_step "NODE_READINESS" "FAILURE" \
        "Timeout: node(s) still not Ready after ${TIMEOUT}min"
      echo "$NODES_OUTPUT" || true
      exit 1
    fi

    echo "INFO: $NOT_READY node(s) not Ready. Waited $(( count * INTERVAL / 60 ))min / ${TIMEOUT}min."
    sleep "$INTERVAL"
  done
}

# ── wait_for_deployment ───────────────────────────────────────────────────────
# Polls oc rollout status until a deployment is Available.
# Usage: wait_for_deployment NAMESPACE DEPLOYMENT [TIMEOUT_MINUTES]
wait_for_deployment() {
  local NS="$1"
  local DEPLOY="$2"
  local TIMEOUT="${3:-15}"

  log_step "DEPLOY_WAIT" "PROGRESS" \
    "Waiting for deployment '$DEPLOY' in namespace '$NS' (timeout: ${TIMEOUT}min)"

  if oc rollout status deployment/"$DEPLOY" -n "$NS" \
      --timeout="${TIMEOUT}m" 2>/dev/null; then
    log_step "DEPLOY_WAIT" "SUCCESS" "Deployment '$DEPLOY' in namespace '$NS' is healthy"
  else
    log_step "DEPLOY_WAIT" "FAILURE" \
      "Deployment '$DEPLOY' in '$NS' did not become ready within ${TIMEOUT}min. Check: oc get pods -n $NS"
    oc get pods -n "$NS" --no-headers 2>/dev/null || true
    exit 1
  fi
}

# ── wait_for_route ────────────────────────────────────────────────────────────
# Polls until an OSD Route returns HTTP 200/301/302.
# Usage: wait_for_route NAMESPACE ROUTE_NAME [TIMEOUT_MINUTES]
wait_for_route() {
  local NS="$1"
  local ROUTE_NAME="$2"
  local TIMEOUT="${3:-10}"
  local INTERVAL=30
  local MAX=$(( TIMEOUT * 60 / INTERVAL ))
  local count=0

  local ROUTE_HOST
  ROUTE_HOST=$(oc get route "$ROUTE_NAME" -n "$NS" \
    -o jsonpath='{.spec.host}' 2>/dev/null || true)

  if [ -z "$ROUTE_HOST" ]; then
    log_step "ROUTE_HEALTH" "FAILURE" \
      "Route '$ROUTE_NAME' in '$NS' not found or has no host"
    exit 1
  fi

  log_step "ROUTE_HEALTH" "PROGRESS" \
    "Polling route health: http://$ROUTE_HOST (timeout: ${TIMEOUT}min)"

  while true; do
    local HTTP_CODE
    HTTP_CODE=$(curl -sSo /dev/null -w "%{http_code}" \
      --max-time 10 "http://$ROUTE_HOST" 2>/dev/null || echo "000")

    if [[ "$HTTP_CODE" =~ ^(200|301|302|303)$ ]]; then
      log_step "ROUTE_HEALTH" "SUCCESS" \
        "Route '$ROUTE_NAME' is serving traffic. URL: http://$ROUTE_HOST (HTTP $HTTP_CODE)"
      return 0
    fi

    count=$(( count + 1 ))
    if (( count > MAX )); then
      log_step "ROUTE_HEALTH" "FAILURE" \
        "Timeout: route '$ROUTE_NAME' (http://$ROUTE_HOST) not responding after ${TIMEOUT}min. Last HTTP code: $HTTP_CODE"
      exit 1
    fi

    echo "INFO: Route not ready yet (HTTP $HTTP_CODE). Waited $(( count * INTERVAL / 60 ))min / ${TIMEOUT}min."
    sleep "$INTERVAL"
  done
}
