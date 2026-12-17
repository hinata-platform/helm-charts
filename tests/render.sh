#!/usr/bin/env bash
# Renders the GitOps cases in tests/render and checks what Argo CD would apply:
# no Secret from the chart, images exactly as given, every container with CPU and
# memory limits and a read-only root filesystem, no test pod. Then checks that
# misconfigurations stop with a clear message. Needs helm and yq (mikefarah).
set -euo pipefail
cd "$(dirname "$0")/.."
chart=charts/hinata
fail() { echo "FAIL $*" >&2; exit 1; }

render() { helm template hinata "$chart" -n hinata -f "tests/render/$1.yaml" 2>/dev/null; }

check_common() {
  local case=$1 out=$2
  [ "$(yq ea '[select(.kind == "Secret")] | length' "$out")" = 0 ] || fail "$case: the chart rendered a Secret"
  [ "$(yq ea '[select(.kind == "Pod")] | length' "$out")" = 0 ] || fail "$case: the chart rendered a test pod"
  local bad
  bad=$(yq ea '[select(.kind == "Deployment" or .kind == "StatefulSet") | .spec.template.spec | (.containers + (.initContainers // []))[]
    | select((.resources.limits.cpu == null) or (.resources.limits.memory == null) or (.securityContext.readOnlyRootFilesystem != true)) | .name] | join(",")' "$out")
  [ -z "$bad" ] || fail "$case: containers without limits or read-only root: $bad"
  # Pod Security Standard restricted: no added capabilities, non-root pods
  bad=$(yq ea '[select(.kind == "Deployment" or .kind == "StatefulSet") | .spec.template.spec | (.containers + (.initContainers // []))[]
    | select(((.securityContext.capabilities.add // []) | length) > 0 or .securityContext.allowPrivilegeEscalation != false) | .name] | join(",")' "$out")
  [ -z "$bad" ] || fail "$case: containers that break the restricted profile: $bad"
  bad=$(yq ea '[select(.kind == "Deployment" or .kind == "StatefulSet") | select(.spec.template.spec.securityContext.runAsNonRoot != true) | .metadata.name] | join(",")' "$out")
  [ -z "$bad" ] || fail "$case: pods without runAsNonRoot: $bad"
  bad=$(yq ea '[select(.kind == "Deployment" or .kind == "StatefulSet") | .spec.template.spec | (.containers + (.initContainers // []))[]
    | select(.image | test("^registry.example.test/hinata-platform/[a-z-]+@sha256:[0-9a-f]{64}$") | not) | .image] | join(",")' "$out")
  [ -z "$bad" ] || fail "$case: unexpected images: $bad"
  echo "ok   $case"
}

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

render gitops-server > "$tmp/server.yaml" || fail "gitops-server does not render"
check_common gitops-server "$tmp/server.yaml"
[ "$(yq ea '[select(.kind == "IngressRoute")] | length' "$tmp/server.yaml")" = 2 ] || fail "gitops-server: expected two IngressRoutes"
[ "$(yq ea '[select(.kind == "IngressRoute") | select(.spec.tls.certResolver == "le")] | length' "$tmp/server.yaml")" = 2 ] || fail "gitops-server: IngressRoute without certResolver le"
[ "$(yq ea 'select(.kind == "Deployment" and .metadata.name == "hinata-server") | .spec.template.spec.containers[0].env[] | select(.name == "SPRING_PROFILES_ACTIVE") | .value' "$tmp/server.yaml")" = "prod,demo" ] || fail "gitops-server: profiles not applied"
[ "$(yq ea 'select(.kind == "Deployment" and .metadata.name == "hinata-server") | .spec.template.spec.containers[0].envFrom[0].secretRef.name' "$tmp/server.yaml")" = hinata-extra ] || fail "gitops-server: envFrom missing"
[ "$(yq ea 'select(.kind == "Deployment" and .metadata.name == "hinata-app") | .spec.template.spec.containers[0].ports[0].containerPort' "$tmp/server.yaml")" = 8080 ] || fail "gitops-server: app port"
[ "$(yq ea 'select(.kind == "Deployment" and .metadata.name == "hinata-app") | .spec.template.spec.hostAliases[0].ip' "$tmp/server.yaml")" = 10.43.0.10 ] || fail "gitops-server: app hostAliases"

render gitops-data > "$tmp/data.yaml" || fail "gitops-data does not render"
check_common gitops-data "$tmp/data.yaml"
[ "$(yq ea '[select(.kind == "Deployment")] | length' "$tmp/data.yaml")" = 0 ] || fail "gitops-data: rendered a Deployment"
[ "$(yq ea '[select(.kind == "StatefulSet")] | length' "$tmp/data.yaml")" = 2 ] || fail "gitops-data: expected MongoDB and SeaweedFS"
[ "$(yq ea 'select(.kind == "StatefulSet" and .metadata.name == "hinata-mongodb") | .spec.template.spec.containers[0].env[] | select(.name == "HINATA_APP_SUBJECT") | .value' "$tmp/data.yaml")" = "CN=hinata-server" ] || fail "gitops-data: client subject"

render gitops-keystore > "$tmp/keystore.yaml" || fail "gitops-keystore does not render"
check_common gitops-keystore "$tmp/keystore.yaml"
[ "$(yq ea '[select(.kind == "ServiceAccount")] | length' "$tmp/keystore.yaml")" = 0 ] || fail "gitops-keystore: rendered a ServiceAccount"
[ "$(yq ea 'select(.kind == "Deployment") | .spec.template.spec.serviceAccountName' "$tmp/keystore.yaml")" = server ] || fail "gitops-keystore: serviceAccountName"
[ "$(yq ea 'select(.kind == "Deployment") | .spec.template.spec.initContainers // [] | length' "$tmp/keystore.yaml")" = 0 ] || fail "gitops-keystore: init container despite keystoreSecret"
[ "$(yq ea 'select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.name == "x509") | .secret.secretName' "$tmp/keystore.yaml")" = server-x509 ] || fail "gitops-keystore: x509 volume"
[ "$(yq ea '[select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "HINATA_MONGO_TLS_KEYSTORE_PASSWORD")] | length' "$tmp/keystore.yaml")" = 0 ] || fail "gitops-keystore: password env would hide envFrom"

expect_error() {
  local case=$1 message=$2; shift 2
  if helm template hinata "$chart" -n hinata "$@" >/dev/null 2>"$tmp/err"; then fail "$case: rendered, expected an error"; fi
  grep -q "$message" "$tmp/err" || { cat "$tmp/err" >&2; fail "$case: wrong error"; }
  echo "ok   $case (stops: $message)"
}
expect_error no-existing-secret "secrets.existingSecret is required" -f tests/render/gitops-server.yaml --set secrets.existingSecret=
expect_error no-mongodb-tls "mongodb.tls.existingSecret is required" -f tests/render/gitops-data.yaml --set mongodb.tls.existingSecret=
expect_error ingress-and-route "either ingress.enabled or ingressRoute.enabled" -f tests/render/gitops-server.yaml --set ingress.enabled=true
expect_error no-server-url "serverUrl is required" -f tests/render/gitops-server.yaml --set serverUrl=
echo "all render checks passed"
