#!/bin/bash
# log_helper.sh
# Shared Cloud Logging helper for IBM OSD deployment scripts.
# Source this file at the top of any deployment script to enable
# structured JSON logging to Google Cloud Logging.
#
# Usage:
#   source /opt/osd-scripts/log_helper.sh
#   log_step "STEP_NAME" "STATUS" "Human readable message"
#
# STATUS values:
#   PROGRESS  — step has started (INFO severity)
#   SUCCESS   — step completed successfully (NOTICE severity)
#   FAILURE   — step failed (ERROR severity)
#
# Logging strategy (dual path):
#   1. File: writes to /var/log/osd-startup.log → forwarded by Ops Agent at startup
#   2. Direct: calls `gcloud logging write` directly → works even during VM shutdown
#      when the Ops Agent has already been stopped by systemd

# ── Log file location monitored by Google Cloud Ops Agent ─────────────────────
LOG_FILE="/var/log/osd-startup.log"

# ── Detect project ID once (used for direct Cloud Logging writes) ─────────────
_GCP_PROJECT="${_GCP_PROJECT:-$(curl -sf -H 'Metadata-Flavor: Google' \
  http://metadata.google.internal/computeMetadata/v1/project/project-id 2>/dev/null || echo '')}"

# ── Cloud Logging write ───────────────────────────────────────────────────────
# REST first, with the VM's metadata-server token: the gcloud snap fails instantly while the
# VM is shutting down, which is exactly when the teardown logs matter. gcloud is the fallback
# (also used before jq is installed at the start of the startup script).
_cloud_log_write() {
  local severity="$1" text="$2" token body
  if command -v jq &>/dev/null && command -v curl &>/dev/null; then
    token=$(curl -sf -m 5 -H 'Metadata-Flavor: Google' \
      http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token 2>/dev/null \
      | jq -r '.access_token // empty' 2>/dev/null || true)
    if [ -n "$token" ]; then
      body=$(jq -n --arg log "projects/${_GCP_PROJECT}/logs/osd_startup" --arg proj "${_GCP_PROJECT}" \
        --arg sev "$severity" --arg txt "$text" \
        '{logName:$log,resource:{type:"global",labels:{project_id:$proj}},entries:[{severity:$sev,textPayload:$txt}]}' 2>/dev/null || true)
      if [ -n "$body" ] && curl -sf -m 10 -X POST -H "Authorization: Bearer ${token}" \
           -H "Content-Type: application/json" -d "$body" \
           https://logging.googleapis.com/v2/entries:write >/dev/null 2>&1; then
        return 0
      fi
    fi
  fi
  if command -v gcloud &>/dev/null; then
    gcloud logging write osd_startup --project="${_GCP_PROJECT}" --severity="${severity}" "$text" 2>/dev/null || true
  fi
  return 0
}

# ── log_step function ──────────────────────────────────────────────────────────
log_step() {
  local step="${1:-UNKNOWN}"
  local status="${2:-INFO}"
  local message="${3:-}"

  local log_entry="[${status}] ${step}: ${message}"
  local ts_entry
  ts_entry="$(date -u +%Y-%m-%dT%H:%M:%SZ) ${log_entry}"

  # 1. Append to /var/log/osd-startup.log (Ops Agent → Cloud Logging at startup)
  echo "$ts_entry" >> "$LOG_FILE" 2>/dev/null || true

  # 2. Write directly to Cloud Logging via gcloud API.
  #    This works even during VM shutdown when the Ops Agent is already stopped.
  local severity="INFO"
  case "$status" in
    SUCCESS) severity="NOTICE"  ;;
    FAILURE) severity="ERROR"   ;;
    WARNING) severity="WARNING" ;;
    *)       severity="INFO"    ;;
  esac

  if [ -n "${_GCP_PROJECT:-}" ]; then
    _cloud_log_write "${severity}" "${ts_entry}"
  fi

  # 3. Also write to syslog as backup
  logger -t "osd_startup" "$log_entry" 2>/dev/null || true

  # 4. Echo to stdout for terminal visibility
  echo "$log_entry"
}

# ── Helper: Self-background execution (Disabled — Foreground Execution Active) ─
run_in_background() {
  return 0
}

# ── log_step is now available to the sourcing script ──────────────────────────
echo "[OK] log_helper.sh loaded. Logging to Cloud Logging under: osd_startup"
