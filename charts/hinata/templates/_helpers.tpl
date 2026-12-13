{{/* Chart name, cut to 63 characters. */}}
{{- define "hinata.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Release-wide name prefix for all objects. */}}
{{- define "hinata.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "hinata.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "hinata.labels" -}}
helm.sh/chart: {{ include "hinata.chart" . }}
app.kubernetes.io/name: {{ include "hinata.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: hinata
{{- with .Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/* Selector labels of one component. Call with (dict "ctx" $ "component" "server"). */}}
{{- define "hinata.selectorLabels" -}}
app.kubernetes.io/name: {{ include "hinata.name" .ctx }}
app.kubernetes.io/instance: {{ .ctx.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{- define "hinata.componentLabels" -}}
{{ include "hinata.labels" .ctx }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/* Image reference. Call with an image block from the values. */}}
{{- define "hinata.image" -}}
{{- if .digest }}
{{- printf "%s@%s" .repository .digest }}
{{- else }}
{{- printf "%s:%s" .repository (toString .tag) }}
{{- end }}
{{- end }}

{{- define "hinata.imagePullSecrets" -}}
{{- with .Values.imagePullSecrets }}
imagePullSecrets:
{{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/* Object names. */}}
{{- define "hinata.server.fullname" -}}{{ include "hinata.fullname" . }}-server{{- end }}
{{- define "hinata.app.fullname" -}}{{ include "hinata.fullname" . }}-app{{- end }}
{{- define "hinata.mongodb.fullname" -}}{{ include "hinata.fullname" . }}-mongodb{{- end }}
{{- define "hinata.seaweedfs.fullname" -}}{{ include "hinata.fullname" . }}-seaweedfs{{- end }}
{{- define "hinata.openbao.fullname" -}}{{ include "hinata.fullname" . }}-openbao{{- end }}

{{/* Address of the key service: the bundled OpenBao or kms.external.address. Empty without one. */}}
{{- define "hinata.kms.address" -}}
{{- if .Values.kms.openbao.enabled }}
{{- $svc := include "hinata.openbao.fullname" . }}
{{- printf "https://%s.%s.svc.%s:8200" $svc .Release.Namespace .Values.clusterDomain }}
{{- else }}
{{- .Values.kms.external.address }}
{{- end }}
{{- end }}

{{/* Where new data keys are wrapped: kms.provider, or openbao whenever a key service is configured. */}}
{{- define "hinata.kms.provider" -}}
{{- if .Values.kms.provider }}
{{- .Values.kms.provider }}
{{- else if include "hinata.kms.address" . }}
{{- "openbao" }}
{{- else }}
{{- "local" }}
{{- end }}
{{- end }}

{{/* Secret with ca.crt for the key service, or empty when the JDK's CAs are enough. */}}
{{- define "hinata.kms.caSecretName" -}}
{{- if .Values.kms.openbao.enabled }}
{{- default (printf "%s-tls" (include "hinata.openbao.fullname" .)) .Values.kms.openbao.tls.existingSecret }}
{{- else }}
{{- .Values.kms.external.caCertSecret }}
{{- end }}
{{- end }}

{{/* Whether the server signs in to the key service with its ServiceAccount. */}}
{{- define "hinata.kms.kubernetesAuth" -}}
{{- if and (include "hinata.kms.address" .) (or .Values.kms.openbao.enabled (eq .Values.kms.external.auth "kubernetes")) }}true{{- end }}
{{- end }}

{{/* The Secret with passwords and keys: the user's own or the generated one. */}}
{{- define "hinata.secretName" -}}
{{- default (include "hinata.fullname" .) .Values.secrets.existingSecret }}
{{- end }}

{{/* The Secret with the MongoDB certificates the server needs. */}}
{{- define "hinata.mongodb.tlsSecretName" -}}
{{- if .Values.mongodb.enabled }}
{{- default (printf "%s-tls" (include "hinata.mongodb.fullname" .)) .Values.mongodb.tls.existingSecret }}
{{- else }}
{{- .Values.mongodb.external.tls.existingSecret }}
{{- end }}
{{- end }}

{{/* Whether the server signs in to MongoDB with a client certificate. */}}
{{- define "hinata.mongodb.x509" -}}
{{- if or .Values.mongodb.enabled .Values.mongodb.external.tls.enabled }}true{{- end }}
{{- end }}

{{/* DNS name of the first (and only) MongoDB member. */}}
{{- define "hinata.mongodb.host" -}}
{{- $svc := include "hinata.mongodb.fullname" . }}
{{- printf "%s-0.%s.%s.svc.%s" $svc $svc .Release.Namespace .Values.clusterDomain }}
{{- end }}

{{- define "hinata.mongodb.uri" -}}
{{- if .Values.mongodb.enabled }}
{{- printf "mongodb://%s:27017/hinata?replicaSet=%s&tls=true&authMechanism=MONGODB-X509&authSource=$external" (include "hinata.mongodb.host" .) .Values.mongodb.replicaSetName }}
{{- else }}
{{- required "mongodb.external.uri is required when mongodb.enabled is false" .Values.mongodb.external.uri }}
{{- end }}
{{- end }}

{{- define "hinata.s3.endpoint" -}}
{{- if .Values.storage.s3.endpoint }}
{{- .Values.storage.s3.endpoint }}
{{- else if .Values.seaweedfs.enabled }}
{{- printf "http://%s.%s.svc.%s:8333" (include "hinata.seaweedfs.fullname" .) .Release.Namespace .Values.clusterDomain }}
{{- end }}
{{- end }}

{{/* Host part of a URL, for the Ingress rules. */}}
{{- define "hinata.host" -}}
{{- (urlParse .).host | splitList ":" | first }}
{{- end }}

{{/*
Value for one key of the generated Secret: the value from values.yaml, else the
value already stored in the cluster, else a freshly generated one. Call with
(dict "given" <value> "old" <secret data> "key" <key> "generate" <value>).
*/}}
{{- define "hinata.secretValue" -}}
{{- if .given }}
{{- .given | b64enc }}
{{- else if hasKey .old .key }}
{{- index .old .key }}
{{- else }}
{{- .generate | b64enc }}
{{- end }}
{{- end }}

{{/* Stops with a clear message when required values are missing. */}}
{{- define "hinata.validate" -}}
{{- if not .Values.serverUrl }}
{{- fail "serverUrl is required, for example --set serverUrl=https://api.example.com" }}
{{- end }}
{{- if not (regexMatch "^https?://[^/]+$" (trimSuffix "/" .Values.serverUrl)) }}
{{- fail "serverUrl must be an address like https://api.example.com, without a path" }}
{{- end }}
{{- if and .Values.appUrl (not (regexMatch "^https?://[^/]+$" (trimSuffix "/" .Values.appUrl))) }}
{{- fail "appUrl must be an address like https://hinata.example.com, without a path" }}
{{- end }}
{{- if and .Values.ingress.enabled .Values.app.enabled (not .Values.appUrl) }}
{{- fail "appUrl is required for the web app Ingress, or set app.enabled=false" }}
{{- end }}
{{- if not (has .Values.storage.provider (list "s3" "azure")) }}
{{- fail "storage.provider must be s3 or azure" }}
{{- end }}
{{- if and (eq .Values.storage.provider "s3") (not .Values.seaweedfs.enabled) (not .Values.storage.s3.endpoint) }}
{{- fail "storage.s3.endpoint is required when seaweedfs.enabled is false" }}
{{- end }}
{{- if not (has .Values.kms.provider (list "" "local" "openbao")) }}
{{- fail "kms.provider must be local or openbao" }}
{{- end }}
{{- if and .Values.kms.openbao.enabled .Values.kms.external.address }}
{{- fail "set either kms.openbao.enabled or kms.external.address, not both" }}
{{- end }}
{{- if and (eq .Values.kms.provider "openbao") (not (include "hinata.kms.address" .)) }}
{{- fail "kms.provider=openbao needs kms.openbao.enabled=true or kms.external.address" }}
{{- end }}
{{- if and .Values.kms.external.address (not (regexMatch "^https://" .Values.kms.external.address)) }}
{{- fail "kms.external.address must start with https://" }}
{{- end }}
{{- if and .Values.kms.external.address (not (has .Values.kms.external.auth (list "kubernetes" "token"))) }}
{{- fail "kms.external.auth must be kubernetes or token" }}
{{- end }}
{{- if and .Values.kms.external.address (eq .Values.kms.external.auth "token") (not .Values.kms.external.tokenSecret) }}
{{- fail "kms.external.tokenSecret is required with kms.external.auth=token" }}
{{- end }}
{{- if and (not .Values.mongodb.enabled) .Values.mongodb.external.tls.enabled (not .Values.mongodb.external.tls.existingSecret) }}
{{- fail "mongodb.external.tls.existingSecret is required for an external MongoDB with X.509 sign-in" }}
{{- end }}
{{- end }}

{{/* OpenBao's configuration: raft storage, TLS, audit log on stdout, static seal. */}}
{{- define "hinata.openbao.config" -}}
{{- $name := include "hinata.openbao.fullname" . -}}
{{- $svc := printf "%s.%s.svc.%s" $name .Release.Namespace .Values.clusterDomain -}}
ui            = false
disable_mlock = true
api_addr      = "https://{{ $svc }}:8200"
cluster_addr  = "https://{{ $name }}-0.{{ $svc }}:8201"

storage "raft" {
  path    = "/openbao/file"
  node_id = "{{ $name }}-0"
}

listener "tcp" {
  address       = "0.0.0.0:8200"
  tls_cert_file = "/openbao/tls/tls.crt"
  tls_key_file  = "/openbao/tls/tls.key"
}

# Every request, with secrets hashed, in the pod log.
audit "file" "stdout" {
  options {
    file_path = "/dev/stdout"
  }
}

# Unseals itself after every restart with this key. Rotate with previous_key.
seal "static" {
  current_key_id = "unseal-1"
  current_key    = "file:///openbao/seal/unseal.key"
}
{{- end }}

{{/* Volume mounts both OpenBao containers share. */}}
{{- define "hinata.openbao.mounts" -}}
- name: tmp
  mountPath: /tmp
- name: config
  mountPath: /openbao/config
  readOnly: true
- name: tls
  mountPath: /openbao/tls
  readOnly: true
{{- end }}
