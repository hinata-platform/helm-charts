#!/bin/sh
# Starts SeaweedFS as the S3 store of Hinata, the same way as
# hinata-server/deploy/seaweedfs/entrypoint.sh does for Docker Compose:
#
# - S3 only with credentials: one identity for Hinata, limited to its bucket, one
#   admin identity for the setup below and, if enabled, a read-only backup identity.
# - Encryption at rest with SSE-S3 under WEED_S3_SSE_KEK. The bucket default asks
#   for it and Hinata asks again on every write (HINATA_S3_SSE=AES256).
# - Requests between the SeaweedFS parts are signed (WEED_JWT_*).
#
# Once S3 answers, it creates the bucket if it is missing and sets SSE-S3 as its
# default. The pod only reports ready after that.
set -eu

for name in HINATA_S3_ACCESS_KEY HINATA_S3_SECRET_KEY SEAWEEDFS_ADMIN_ACCESS_KEY \
    SEAWEEDFS_ADMIN_SECRET_KEY WEED_S3_SSE_KEK WEED_JWT_SIGNING_KEY WEED_JWT_SIGNING_READ_KEY \
    WEED_JWT_FILER_SIGNING_KEY WEED_JWT_FILER_SIGNING_READ_KEY; do
  eval "value=\${$name:-}"
  if [ -z "$value" ]; then
    echo "seaweedfs: $name is not set, refusing to start" >&2
    exit 1
  fi
done

rm -f /tmp/hinata-ready
BUCKET=${HINATA_S3_BUCKET:-hinata}
BACKUP_IDENTITY=""
if [ -n "${SEAWEEDFS_BACKUP_ACCESS_KEY:-}" ] && [ -n "${SEAWEEDFS_BACKUP_SECRET_KEY:-}" ]; then
  BACKUP_IDENTITY=",
    {
      \"name\": \"backup\",
      \"credentials\": [{\"accessKey\": \"$SEAWEEDFS_BACKUP_ACCESS_KEY\", \"secretKey\": \"$SEAWEEDFS_BACKUP_SECRET_KEY\"}],
      \"actions\": [\"Read:$BUCKET\", \"List:$BUCKET\"]
    }"
fi
umask 077
cat > /etc/seaweedfs/s3.json <<JSON
{
  "identities": [
    {
      "name": "hinata",
      "credentials": [{"accessKey": "$HINATA_S3_ACCESS_KEY", "secretKey": "$HINATA_S3_SECRET_KEY"}],
      "actions": ["Read:$BUCKET", "Write:$BUCKET", "List:$BUCKET", "Tagging:$BUCKET"]
    },
    {
      "name": "admin",
      "credentials": [{"accessKey": "$SEAWEEDFS_ADMIN_ACCESS_KEY", "secretKey": "$SEAWEEDFS_ADMIN_SECRET_KEY"}],
      "actions": ["Admin", "Read", "Write", "List", "Tagging"]
    }$BACKUP_IDENTITY
  ]
}
JSON

weed server \
  -dir=/data \
  -ip=127.0.0.1 \
  -ip.bind=0.0.0.0 \
  -master.volumeSizeLimitMB=1024 \
  -volume.max=0 \
  -filer \
  -s3 \
  -s3.port=8333 \
  -s3.config=/etc/seaweedfs/s3.json &
pid=$!
trap 'kill -TERM "$pid" 2>/dev/null; wait "$pid"; exit $?' TERM INT

U=http://127.0.0.1:8333
s3() {
  curl -sS --aws-sigv4 "aws:amz:us-east-1:s3" \
    --user "$SEAWEEDFS_ADMIN_ACCESS_KEY:$SEAWEEDFS_ADMIN_SECRET_KEY" "$@"
}

attempt=0
until s3 -f -o /dev/null "$U/" 2>/dev/null; do
  attempt=$((attempt + 1))
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid"
    exit $?
  fi
  if [ "$attempt" -ge 150 ]; then
    echo "seaweedfs: S3 does not answer" >&2
    exit 1
  fi
  sleep 2
done

code=$(s3 -o /dev/null -w '%{http_code}' -I "$U/$BUCKET")
case "$code" in
  200) echo "seaweedfs: bucket $BUCKET present" ;;
  404) s3 -f -o /dev/null -X PUT "$U/$BUCKET"; echo "seaweedfs: created bucket $BUCKET" ;;
  *) echo "seaweedfs: cannot tell whether bucket $BUCKET exists (HTTP $code)" >&2; exit 1 ;;
esac
s3 -f -o /dev/null -X PUT -H "Content-Type: application/xml" --data-binary \
  '<ServerSideEncryptionConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Rule><ApplyServerSideEncryptionByDefault><SSEAlgorithm>AES256</SSEAlgorithm></ApplyServerSideEncryptionByDefault></Rule></ServerSideEncryptionConfiguration>' \
  "$U/$BUCKET?encryption"
s3 -f "$U/$BUCKET?encryption" | grep -q '<SSEAlgorithm>AES256</SSEAlgorithm>' \
  || { echo "seaweedfs: SSE-S3 default is missing on $BUCKET" >&2; exit 1; }

touch /tmp/hinata-ready
echo "seaweedfs: bucket $BUCKET ready, SSE-S3 is its default"
wait "$pid"
