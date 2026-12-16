#!/bin/bash

LOG_FILE="/var/log/osd-startup.log"

_GCP_PROJECT="${_GCP_PROJECT:-$(curl -sf -H 'Metadata-Flavor: Google' \
  http://metadata.google.internal/computeMetadata/v1/project/project-id 2>/dev/null || echo '')}"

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

log_step() {
  local step="${1:-UNKNOWN}"
  local status="${2:-INFO}"
  local message="${3:-}"

  local log_entry="[${status}] ${step}: ${message}"
  local ts_entry
  ts_entry="$(date -u +%Y-%m-%dT%H:%M:%SZ) ${log_entry}"

  echo "$ts_entry" >> "$LOG_FILE" 2>/dev/null || true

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

  logger -t "osd_startup" "$log_entry" 2>/dev/null || true

  echo "$log_entry"
}

run_in_background() {
  return 0
}

echo "[OK] log_helper.sh loaded. Logging to Cloud Logging under: osd_startup"
