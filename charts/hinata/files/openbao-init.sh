#!/bin/sh
# Runs next to OpenBao in its pod (container "init") and sets it up once:
#
#   1. initialises OpenBao with one recovery key, printed once to this
#      container's log,
#   2. enables Transit with the key HINATA_KEY_NAME, the policy hinata-server
#      (wrap, unwrap and read the key version, nothing else) and Kubernetes
#      sign-in for the server's ServiceAccount,
#   3. revokes the root token.
#
# An initialised OpenBao is left as it is. To check and complete the setup
# later, run this script by hand with a token in BAO_TOKEN (made with
# "bao operator generate-root" and the recovery key).
set -eu

# In the pod the container has to keep running once the work is done.
done_() {
  if [ -n "${HINATA_SIDECAR:-}" ]; then
    while :; do sleep 3600; done
  fi
  exit 0
}

while :; do
  rc=0
  bao status >/dev/null 2>&1 || rc=$?
  [ "$rc" != 1 ] && break
  sleep 2
done

if bao status 2>/dev/null | grep -q '^Initialized *true' && [ -z "${BAO_TOKEN:-}" ]; then
  echo "OpenBao is already initialised; nothing to do."
  done_
fi

revoke=false
if [ -z "${BAO_TOKEN:-}" ]; then
  out=$(bao operator init -recovery-shares=1 -recovery-threshold=1)
  recovery=$(printf '%s\n' "$out" | awk -F': ' '/^Recovery Key 1:/ {print $2}')
  BAO_TOKEN=$(printf '%s\n' "$out" | awk -F': ' '/^Initial Root Token:/ {print $2}')
  export BAO_TOKEN
  unset out
  [ -n "$recovery" ] && [ -n "$BAO_TOKEN" ] || { echo "bao operator init gave no recovery key or root token" >&2; exit 1; }
  revoke=true
  cat <<EOF

OpenBao's recovery key, shown only this once:

  $recovery

Keep it offline, apart from the cluster. You need it to make a new root token
(bao operator generate-root) when you change OpenBao's setup later.

EOF
  i=0
  until bao status >/dev/null 2>&1; do
    i=$((i + 1)); [ "$i" -lt 60 ] || { echo "OpenBao did not unseal itself" >&2; exit 1; }
    sleep 1
  done
fi

key=$HINATA_KEY_NAME
bao secrets list | grep -q '^transit/' || bao secrets enable transit >/dev/null
bao read "transit/keys/$key" >/dev/null 2>&1 || bao write -f "transit/keys/$key" type=aes256-gcm96 >/dev/null
bao policy write hinata-server - >/dev/null <<EOF
path "transit/encrypt/$key" { capabilities = ["update"] }
path "transit/decrypt/$key" { capabilities = ["update"] }
path "transit/keys/$key" { capabilities = ["read"] }
EOF
bao auth list | grep -q '^kubernetes/' || bao auth enable kubernetes >/dev/null
# OpenBao checks the server's token with the TokenReview API, using its own
# ServiceAccount (bound to system:auth-delegator by the chart).
bao write auth/kubernetes/config kubernetes_host="https://kubernetes.default.svc" >/dev/null
bao write auth/kubernetes/role/hinata-server \
  bound_service_account_names="$HINATA_SERVER_SA" \
  bound_service_account_namespaces="$HINATA_NAMESPACE" \
  audience=openbao token_policies=hinata-server token_ttl=1h token_max_ttl=4h >/dev/null

if [ "$revoke" = true ]; then
  bao token revoke -self >/dev/null
  echo "OpenBao is ready; the root token is revoked."
else
  echo "OpenBao setup checked."
fi
done_
