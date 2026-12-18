#!/bin/bash
set -uo pipefail

export HOME="${HOME:-/root}"
export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}:/snap/bin"

if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh >/dev/null
fi
declare -F log_summary >/dev/null || log_summary() { echo "[$3] $2: $4"; }
declare -F summary_full_log_url >/dev/null || summary_full_log_url() { echo ""; }

SPECS_FILE="${1:-}"
STOP_FILE="${2:-}"
if [ ! -f "${SPECS_FILE}" ] || [ -z "${STOP_FILE}" ]; then
  echo "usage: cp4i_summary_watch.sh <specs-file> <stop-file>"
  exit 1
fi

POLL_SECONDS="${CP4I_WATCH_POLL_SECONDS:-30}"
PROGRESS_SECONDS="${SUMMARY_PROGRESS_SECONDS:-300}"
MAX_SECONDS="${CP4I_WATCH_MAX_SECONDS:-14400}"
INSTANCE_NAMESPACE="${CP4I_INSTANCE_NAMESPACE:-cp4i}"
CATALOG_NAMESPACE="openshift-marketplace"
OC_TIMEOUT="--request-timeout=30s"

ITEMS=()
while IFS= read -r name; do
  [ -n "${name}" ] && ITEMS+=("catalog:${name}")
done < <(jq -r '.catalogSources[]?.name' "${SPECS_FILE}")
while IFS= read -r name; do
  [ -n "${name}" ] && ITEMS+=("operator:${name}")
done < <(jq -r '.subscriptions[]?.spec.name' "${SPECS_FILE}")
ITEMS+=("instance:platformnavigator" "instance:assetrepository")
TOTAL="${#ITEMS[@]}"

declare -A READY=()
declare -A REASON=()
SUBSCRIPTIONS_JSON=""

item_label() {
  case "$1" in
    catalog:*)                  echo "Catalog source ${1#catalog:}" ;;
    operator:*)                 echo "Operator ${1#operator:}" ;;
    instance:platformnavigator) echo "Platform UI (Platform Navigator)" ;;
    instance:assetrepository)   echo "Automation assets" ;;
    *)                          echo "$1" ;;
  esac
}

catalog_state() {
  local state
  state="$(oc get catalogsource "$1" -n "${CATALOG_NAMESPACE}" ${OC_TIMEOUT} \
    -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)"
  if [ "${state}" = "READY" ]; then
    echo "ready"
  elif [ -z "${state}" ]; then
    echo "the catalog source has not been created or has not reported a status"
  else
    echo "the catalog source connection state is ${state}"
  fi
}

operator_state() {
  local info namespace csv sub_state message phase csv_message
  info="$(echo "${SUBSCRIPTIONS_JSON}" | jq -r --arg n "$1" '
    [.items[]? | select(.spec.name == $n)] | .[0] // empty
    | [.metadata.namespace, (.status.installedCSV // ""), (.status.state // ""),
       ([.status.conditions[]? | select(.status == "True" and (.type | test("Failed|Unhealthy|Missing"))) | .message] | join("; "))]
    | join("|")' 2>/dev/null || true)"
  if [ -z "${info}" ]; then
    echo "the subscription has not been created"
    return 0
  fi
  IFS='|' read -r namespace csv sub_state message <<< "${info}"
  if [ -z "${csv}" ]; then
    echo "no version is installed yet (subscription state: ${sub_state:-unknown})${message:+: ${message}}"
    return 0
  fi
  phase="$(oc get csv "${csv}" -n "${namespace}" ${OC_TIMEOUT} -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [ "${phase}" = "Succeeded" ]; then
    echo "ready"
    return 0
  fi
  csv_message="$(oc get csv "${csv}" -n "${namespace}" ${OC_TIMEOUT} -o jsonpath='{.status.message}' 2>/dev/null || true)"
  echo "version ${csv} is in phase ${phase:-unknown}${csv_message:+: ${csv_message}}"
}

instance_state() {
  local json count ready phase message
  json="$(oc get "$1" -n "${INSTANCE_NAMESPACE}" ${OC_TIMEOUT} -o json 2>/dev/null || true)"
  count="$(echo "${json}" | jq -r '.items | length' 2>/dev/null || echo 0)"
  if [ "${count:-0}" = "0" ] || [ -z "${count}" ]; then
    echo "the instance has not been created"
    return 0
  fi
  ready="$(echo "${json}" | jq -r '[.items[0].status.conditions[]? | select(.type == "Ready") | .status] | .[0] // ""' 2>/dev/null || true)"
  phase="$(echo "${json}" | jq -r '.items[0].status.phase // ""' 2>/dev/null || true)"
  if [ "${ready}" = "True" ] || [ "${phase}" = "Ready" ]; then
    echo "ready"
    return 0
  fi
  message="$(echo "${json}" | jq -r '[.items[0].status.conditions[]? | .message // empty] | join("; ")' 2>/dev/null || true)"
  echo "the instance is not Ready${phase:+ (phase ${phase})}${message:+: ${message}}"
}

item_state() {
  case "$1" in
    catalog:*)  catalog_state "${1#catalog:}" ;;
    operator:*) operator_state "${1#operator:}" ;;
    instance:*) instance_state "${1#instance:}" ;;
  esac
}

pending_names() {
  local names=() item shown
  for item in "${ITEMS[@]}"; do
    [ -n "${READY[${item}]:-}" ] || names+=("${item#*:}")
  done
  shown="$(IFS=,; echo "${names[*]:0:4}" | sed 's/,/, /g')"
  if [ "${#names[@]}" -gt 4 ]; then
    shown="${shown} and $(( ${#names[@]} - 4 )) more"
  fi
  echo "${shown}"
}

check_items() {
  local item state
  SUBSCRIPTIONS_JSON="$(oc get subscriptions.operators.coreos.com -A ${OC_TIMEOUT} -o json 2>/dev/null || true)"
  for item in "${ITEMS[@]}"; do
    [ -n "${READY[${item}]:-}" ] && continue
    state="$(item_state "${item}")"
    if [ "${state}" = "ready" ]; then
      READY[${item}]=1
      log_summary 3 "$(item_label "${item}")" "SUCCESS" "Ready."
    else
      REASON[${item}]="${state}"
    fi
  done
}

log_summary 3 "CP4I install" "PROGRESS" "CP4I install started: ${TOTAL} components to install (catalog sources, operators, Platform UI and Automation assets)."

START_TIME="$(date +%s)"
LAST_PROGRESS="${START_TIME}"
STOP_RC=""

while true; do
  if [ -f "${STOP_FILE}" ]; then
    STOP_RC="$(head -n 1 "${STOP_FILE}" 2>/dev/null | tr -cd '0-9')"
    STOP_RC="${STOP_RC:-1}"
  fi
  check_items
  if [ -n "${STOP_RC}" ]; then
    break
  fi
  NOW="$(date +%s)"
  if (( NOW - START_TIME > MAX_SECONDS )); then
    STOP_RC="1"
    break
  fi
  if [ "${#READY[@]}" -lt "${TOTAL}" ] && (( NOW - LAST_PROGRESS >= PROGRESS_SECONDS )); then
    log_summary 3 "CP4I install" "PROGRESS" "CP4I install in progress ($(( (NOW - START_TIME) / 60 )) minutes elapsed): ${#READY[@]} of ${TOTAL} components ready. Waiting for: $(pending_names)."
    LAST_PROGRESS="${NOW}"
  fi
  sleep "${POLL_SECONDS}"
done

FULL_LOG_URL="$(summary_full_log_url)"
NOT_READY=$(( TOTAL - ${#READY[@]} ))

for item in "${ITEMS[@]}"; do
  if [ -z "${READY[${item}]:-}" ]; then
    log_summary 3 "$(item_label "${item}")" "FAILURE" "Not ready: ${REASON[${item}]:-no status available}." "${FULL_LOG_URL}"
  fi
done

if [ "${STOP_RC}" = "0" ] && [ "${NOT_READY}" -eq 0 ]; then
  log_summary 3 "CP4I install" "SUCCESS" "CP4I install complete: all ${TOTAL} components are ready."
  exit 0
fi
if [ "${STOP_RC}" = "0" ]; then
  log_summary 3 "CP4I install" "FAILURE" "The CP4I install finished, but ${NOT_READY} of ${TOTAL} components are not ready: $(pending_names)." "${FULL_LOG_URL}"
  exit 1
fi
if [ "${NOT_READY}" -eq 0 ]; then
  log_summary 3 "CP4I install" "FAILURE" "All ${TOTAL} components are ready, but the installer ended with an error." "${FULL_LOG_URL}"
  exit 1
fi
log_summary 3 "CP4I install" "FAILURE" "The CP4I install stopped with an error. ${#READY[@]} of ${TOTAL} components were ready. Not ready: $(pending_names)." "${FULL_LOG_URL}"
exit 1
