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

SUMMARY_FILE="/var/log/osd-summary.log"
SUMMARY_SENT_FILE="/var/lib/osd-deploy/summary.sent"
SUMMARY_PROGRESS_SECONDS="${SUMMARY_PROGRESS_SECONDS:-300}"

_summary_meta() {
  curl -sf -m 5 -H 'Metadata-Flavor: Google' "http://metadata.google.internal/computeMetadata/v1/$1" 2>/dev/null || true
}

_SUMMARY_INSTANCE_ID="${_SUMMARY_INSTANCE_ID:-$(_summary_meta instance/id)}"
_SUMMARY_ZONE="${_SUMMARY_ZONE:-$(_summary_meta instance/zone | awk -F/ '{print $NF}')}"

summary_full_log_url() {
  echo "https://console.developers.google.com/logs/viewer?project=${_GCP_PROJECT}&advancedFilter=logName:osd_startup%20AND%20resource.labels.instance_id=${_SUMMARY_INSTANCE_ID}"
}

summary_secret_url() {
  echo "https://console.cloud.google.com/security/secret-manager/secret/$1/versions?project=${_GCP_PROJECT}"
}

log_summary() {
  local phase="${1:-0}" check="${2:-UNKNOWN}" status="${3:-PROGRESS}" message="${4:-}" link="${5:-}"
  local title severity key text ts token body

  case "$phase" in
    1) title="Phase 1 Pre-checks" ;;
    2) title="Phase 2 OSD cluster" ;;
    3) title="Phase 3 CP4I install" ;;
    *) title="Deployment" ;;
  esac
  case "$status" in
    SUCCESS) severity="NOTICE" ;;
    FAILURE) severity="ERROR" ;;
    *)       severity="INFO" ;;
  esac

  key="${phase}|${check}|${status}"
  if [ "$status" != "PROGRESS" ] && grep -qxF -- "$key" "$SUMMARY_SENT_FILE" 2>/dev/null; then
    return 0
  fi

  text="[${status}] ${title} | ${check}: ${message}"
  if [ -n "$link" ]; then
    text="${text} | Details: ${link}"
  fi
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  echo "${ts} ${text}" >> "$SUMMARY_FILE" 2>/dev/null || true
  mkdir -p "$(dirname "$SUMMARY_SENT_FILE")" 2>/dev/null || true
  echo "$key" >> "$SUMMARY_SENT_FILE" 2>/dev/null || true

  if [ -z "${_GCP_PROJECT:-}" ]; then
    return 0
  fi
  if command -v jq &>/dev/null && command -v curl &>/dev/null && [ -n "${_SUMMARY_INSTANCE_ID}" ]; then
    token=$(curl -sf -m 5 -H 'Metadata-Flavor: Google' \
      http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token 2>/dev/null \
      | jq -r '.access_token // empty' 2>/dev/null || true)
    if [ -n "$token" ]; then
      body=$(jq -n --arg log "projects/${_GCP_PROJECT}/logs/osd_summary" --arg proj "${_GCP_PROJECT}" \
        --arg id "${_SUMMARY_INSTANCE_ID}" --arg zone "${_SUMMARY_ZONE}" \
        --arg sev "$severity" --arg txt "$text" --arg phase "$phase" --arg check "$check" --arg status "$status" \
        '{logName:$log,resource:{type:"gce_instance",labels:{project_id:$proj,instance_id:$id,zone:$zone}},entries:[{severity:$sev,textPayload:$txt,labels:{phase:$phase,check:$check,status:$status}}]}' 2>/dev/null || true)
      if [ -n "$body" ] && curl -sf -m 10 -X POST -H "Authorization: Bearer ${token}" \
           -H "Content-Type: application/json" -d "$body" \
           https://logging.googleapis.com/v2/entries:write >/dev/null 2>&1; then
        return 0
      fi
    fi
  fi
  if command -v gcloud &>/dev/null; then
    gcloud logging write osd_summary --project="${_GCP_PROJECT}" --severity="${severity}" "$text" >/dev/null 2>&1 || true
  fi
  return 0
}

run_in_background() {
  return 0
}

echo "[OK] log_helper.sh loaded. Logging to Cloud Logging under: osd_startup"
