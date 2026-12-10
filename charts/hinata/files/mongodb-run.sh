#!/bin/bash
# Starts mongod with TLS, X.509 sign-in and the replica set key, then makes sure
# that the replica set exists and that the Hinata server has its X.509 user.
# Runs on every start and changes nothing when everything is already in place.
# The pod only reports ready once this is done.
set -euo pipefail

PKI=/etc/mongo-pki
umask 077
rm -f /tmp/hinata-ready
install -m 400 "$PKI/keyfile" /tmp/keyfile
cat "$PKI/tls.key" "$PKI/tls.crt" > /tmp/server.pem

mongod --replSet "$HINATA_RS_NAME" --bind_ip_all --dbpath /data/db \
  --keyFile /tmp/keyfile \
  --tlsMode requireTLS --tlsCertificateKeyFile /tmp/server.pem --tlsCAFile "$PKI/ca.crt" \
  --wiredTigerCacheSizeGB "$HINATA_WT_CACHE_GB" &
pid=$!
trap 'kill -TERM "$pid" 2>/dev/null; wait "$pid"; exit $?' TERM INT

local_shell() {
  mongosh --quiet --tls --tlsCAFile "$PKI/ca.crt" --tlsCertificateKeyFile /tmp/server.pem \
    --host localhost "$@"
}

for attempt in $(seq 1 120); do
  if local_shell --eval 'db.runCommand({ ping: 1 }).ok' >/dev/null 2>&1; then
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid"
    exit $?
  fi
  if [ "$attempt" -eq 120 ]; then
    echo "hinata: mongod does not answer on localhost" >&2
    exit 1
  fi
  sleep 1
done

export MONGO_ROOT_PASSWORD
MONGO_ROOT_PASSWORD="$(cat "$PKI/root-password")"
local_shell /opt/hinata/bootstrap.js
touch /tmp/hinata-ready
echo "hinata: MongoDB is ready"
wait "$pid"
