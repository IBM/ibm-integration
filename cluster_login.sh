#!/bin/bash

if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi

oc_login_with_password() {
  local api="$1" user="$2" pass="$3" out
  if out="$(printf '%s\n' "$pass" | oc login "$api" -u "$user" --insecure-skip-tls-verify=true 2>&1)"; then
    echo "$out"
    return 0
  fi
  echo "$out"
  return 1
}

create_htpasswd_idp() {
  local cluster_id="$1" idp_name="$2" user="$3" pass="$4" body out rc
  body="$(umask 077 && mktemp)"
  if ! IDP_USER="$user" IDP_PASS="$pass" jq -n --arg name "$idp_name" '{
        name: $name,
        type: "HTPasswdIdentityProvider",
        mapping_method: "claim",
        htpasswd: { users: { items: [ { username: env.IDP_USER, password: env.IDP_PASS } ] } }
      }' > "$body"; then
    rm -f "$body"
    echo "could not build the identity provider request"
    return 1
  fi
  if out="$(ocm post "/api/clusters_mgmt/v1/clusters/${cluster_id}/identity_providers" --body "$body" 2>&1)"; then
    rc=0
  else
    rc=1
  fi
  rm -f "$body"
  echo "$out"
  return "$rc"
}
