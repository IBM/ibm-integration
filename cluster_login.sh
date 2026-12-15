#!/bin/bash
# cluster_login.sh
# Helpers that sign in to the OpenShift cluster and create its admin identity provider WITHOUT
# putting the admin password on a command line. A command line can be read by any user on the VM
# (for example with `ps`); a password sent on standard input or in a private temporary file cannot.
# Sourced by setup_osd.sh and wait_for.sh - do not run directly.

# shellcheck source=/dev/null
if [ -f /opt/osd-scripts/log_helper.sh ]; then
  source /opt/osd-scripts/log_helper.sh
else
  log_step() { echo "[$2] $1: $3"; }
fi

# oc_login_with_password <api-url> <user> <password>
# The password goes to `oc login` on standard input. The cluster's certificate is verified.
# If it is NOT trusted (the message mentions a certificate / x509), one retry is made with
# --insecure-skip-tls-verify and a WARNING is logged, so a deployment is not lost to a trust problem.
# Remove that retry once a deployment has shown that verification always works (look for the
# OC_LOGIN_TLS warning in the logs; if it never appears, verification is fine).
# Prints oc's output. Returns 0 on success, 1 on failure.
oc_login_with_password() {
  local api="$1" user="$2" pass="$3" out
  if out="$(printf '%s\n' "$pass" | oc login "$api" -u "$user" 2>&1)"; then
    echo "$out"
    return 0
  fi
  if echo "$out" | grep -qi -E 'x509|certificate'; then
    log_step "OC_LOGIN_TLS" "WARNING" "The cluster API certificate is not trusted by this VM, so oc login is retrying without certificate verification. Last message: $(echo "$out" | tail -n 1 | cut -c1-200)"
    if out="$(printf '%s\n' "$pass" | oc login "$api" -u "$user" --insecure-skip-tls-verify=true 2>&1)"; then
      echo "$out"
      return 0
    fi
  fi
  echo "$out"
  return 1
}

# create_htpasswd_idp <cluster-id> <idp-name> <user> <password>
# Creates the htpasswd identity provider through the OCM API. The request body, which holds the
# password, is written to a private temporary file (readable by the owner only) that is deleted at
# once; the password is never on a command line. Prints OCM's output.
# Returns 0 on success, 1 on failure. "already exists" is reported through the output text,
# as it is for `ocm create idp`.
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
