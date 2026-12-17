# Hinata Helm chart

Installs [Hinata](https://hinata.ahmadre.com), the self-hosted project management, on Kubernetes:

- the API server (`ghcr.io/hinata-platform/hinata-server`)
- the web app (`ghcr.io/hinata-platform/hinata-app`), optional
- MongoDB 8 as a replica set that only accepts TLS and signs the server in with an X.509 client certificate, optional
- SeaweedFS as S3 file storage with encryption at rest, optional

The chart sets up everything the Docker Compose guide does by hand. It creates the secrets, the
MongoDB certificate authority and certificates, the replica set, the X.509 user of the server and
the storage bucket. It keeps all of them across upgrades.

## Install

```sh
helm repo add hinata https://hinata.ahmadre.com/helm-charts
helm repo update

helm install hinata hinata/hinata \
  --namespace hinata --create-namespace \
  --set serverUrl=https://api.example.com \
  --set appUrl=https://hinata.example.com \
  --set ingress.enabled=true \
  --set ingress.className=nginx \
  --set-string ingress.annotations."cert-manager\.io/cluster-issuer"=letsencrypt
```

The chart is also published as an OCI artifact:

```sh
helm install hinata oci://ghcr.io/hinata-platform/charts/hinata --version 0.1.0 \
  --namespace hinata --create-namespace -f my-values.yaml
```

The first start takes a few minutes. Check the installation with `helm test hinata -n hinata`. Then
open the web app or one of the Hinata apps, connect to your `serverUrl` and finish the setup
wizard. It creates your organization and the first administrator.

Requirements: Kubernetes 1.27 or newer, Helm 3.8 or newer, a default storage class (or set
`mongodb.persistence.storageClass` and `seaweedfs.persistence.storageClass`) and an ingress
controller if you use `ingress.enabled`.

## A typical values file

```yaml
serverUrl: https://api.example.com
appUrl: https://hinata.example.com

ingress:
  enabled: true
  className: nginx
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt

server:
  # Pod network of your cluster, so rate limits see the real client address.
  trustedProxies: 10.42.0.0/16
  mail:
    host: smtp.example.com
    port: 587
    username: hinata@example.com
    from: Hinata <hinata@example.com>

secrets:
  smtpPassword: "..."
```

Pass secret values with `--set` or a separate values file that you keep out of version control.

## What gets created

| Object | Purpose |
| --- | --- |
| Deployment `<release>-server` | The API server, one replica. An init container turns the PEM certificates into the PKCS#12 stores the JVM reads and waits until MongoDB answers. |
| Deployment `<release>-app` | The web app (nginx). It reads `serverUrl` at start. |
| StatefulSet `<release>-mongodb` | One MongoDB member, started as replica set `rs0`. At every start it makes sure the replica set, the administrator `root` and the X.509 user of the server exist. |
| StatefulSet `<release>-seaweedfs` | S3 store with an identity limited to Hinata's bucket. At every start it makes sure the bucket exists with SSE-S3 as its default. |
| Secret `<release>` | Sign-in key, calendar key, data and Git keys, S3 and SeaweedFS keys. |
| Secret `<release>-mongodb-tls` | CA, MongoDB server certificate, client certificate of the server, replica set key and the password of `root`. |
| Ingress `<release>-server`, `<release>-app` | Only with `ingress.enabled`. |
| NetworkPolicy | Only with `networkPolicy.enabled`. Lets nothing but the server reach MongoDB and SeaweedFS. |

## Back up the secrets

Both Secrets carry `helm.sh/resource-policy: keep`, so `helm uninstall` leaves them and the
volumes in place, and a new install picks them up again. Still keep a copy outside the cluster:

```sh
kubectl -n hinata get secret hinata hinata-mongodb-tls -o yaml > hinata-secrets.yaml
```

Without `seaweedfs-sse-kek` no file stored in SeaweedFS can be read again, and without
`data-secret` (or the key in your key service) the server can't read the secrets it stored in MongoDB. Back up the volumes as
well, for example with Velero, or with `mongodump` and an S3 copy of the bucket.

## Encryption

| What | How |
| --- | --- |
| Server to MongoDB | TLS with certificates from a CA the chart creates (RSA 2048, valid for `mongodb.tls.validityDays`, 3650 days by default). The server signs in with its client certificate (X.509), MongoDB accepts nothing without TLS. To replace the certificates, delete the Secret `<release>-mongodb-tls` and run `helm upgrade`, or bring your own with `mongodb.tls.existingSecret`. |
| Secrets in MongoDB | 2FA secrets, SMTP, IMAP, SSO, LDAP and Git provider passwords, Git tokens and webhook secrets, mailbox passwords and the push gateway secret are stored with AES-256-GCM under data keys, and the data keys under a master key: `data-secret`, or a key in OpenBao (see Key service). |
| Passwords | Argon2id (RFC 9106: 64 MiB, 3 passes, 4 lanes). Older BCrypt hashes are replaced at the next sign-in. |
| Files | SeaweedFS stores every object with SSE-S3 under `seaweedfs-sse-kek`. For an external S3 store set `storage.s3.sse`. |
| Traffic from outside | TLS ends at your ingress, which the chart doesn't configure. We recommend TLS 1.3 only, with the hybrid post-quantum key exchange `X25519MLKEM768` first where your ingress supports it. |

The TLS connection between the server and MongoDB uses a classical key exchange: the `mongo:8.0`
image ships OpenSSL 3.0, which has no ML-KEM. On a single node this traffic stays on the machine.
With several nodes it crosses the network; a CNI that encrypts traffic between nodes (for example
Cilium or Calico with WireGuard) adds a second layer.

`data-secret` can't be changed once data is stored with it. Keep a copy, see Back up the secrets.
With a key service you can move away from it, see below.

## Key service (OpenBao)

We recommend keeping the master key in a key service. Hinata then only asks it to wrap and
unwrap data keys, and the master key never leaves it. You have three ways:

| Way | Values |
| --- | --- |
| `data-secret` in the chart Secret | Nothing to set. The default without a key service. |
| OpenBao in the cluster | `kms.openbao.enabled=true` |
| Your own OpenBao or Vault-compatible Transit | `kms.external.address`, `kms.external.auth` and the values below it |

With `kms.openbao.enabled` the chart runs OpenBao as a StatefulSet with raft storage, TLS from
a CA it creates, and an audit log in the pod log. OpenBao unseals itself after a restart with a
static key from the Secret `<release>-openbao-seal`. An init container sets OpenBao up once:
Transit with the key `hinata`, a policy that only allows wrapping, unwrapping and reading the key
version, and Kubernetes sign-in for the server's ServiceAccount (token audience `openbao`). It
then revokes the root token and prints a recovery key once:

```sh
kubectl -n hinata logs hinata-openbao-0 -c init
```

Keep the recovery key offline; you need it only to change OpenBao's setup later
(`bao operator generate-root`). Whoever can read the seal Secret and the OpenBao volume can
read the master key, so keep copies of the two apart and prefer your own Secret
(`kms.openbao.seal.existingSecret`, key `unseal.key`, 32 random bytes) in production.

A new install with a key service gets no `data-secret`. An installation that already has one
keeps it; the server then moves every data key to OpenBao at the next start, and you can
remove `data-secret` afterwards. To go back, set `kms.provider=local` while both are there.

For your own OpenBao, enable Transit with a key, a policy with `update` on
`transit/encrypt/<key>` and `transit/decrypt/<key>` and `read` on `transit/keys/<key>`, and a
Kubernetes role bound to the ServiceAccount `<release>-server` with the audience `openbao`.

## Verify the chart

From version 0.2.0 on, every chart on ghcr.io is signed with cosign, without a key of our own
(GitHub's OIDC token of the release workflow):

```sh
cosign verify ghcr.io/hinata-platform/charts/hinata:<version> \
  --certificate-identity-regexp '^https://github.com/hinata-platform/helm-charts/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## GitOps (Argo CD, Flux)

The chart keeps generated values by reading the existing Secret from the cluster during an
install or upgrade. Tools that render the chart without cluster access, like Argo CD, can't do
that and would make new keys on every sync. With them, turn generating off, create the Secrets
yourself (for example with Sealed Secrets, External Secrets or a script) and point the chart at
them:

```yaml
secrets:
  generate: false
  existingSecret: hinata-secrets
mongodb:
  tls:
    existingSecret: hinata-mongodb-tls
```

With `secrets.generate: false` the chart never creates a Secret and stops with a clear message
when one it needs is missing, so a forgotten value can't turn into fresh random keys.

With `kms.openbao.enabled` do the same for OpenBao's certificate and unseal key
(`kms.openbao.tls.existingSecret`, `kms.openbao.seal.existingSecret`).

`hinata-secrets` needs these keys:

| Key | Content |
| --- | --- |
| `jwt-secret` | Random string, at least 64 characters |
| `mongo-tls-password` | Random string, password of the in-pod keystores |
| `ics-secret` | Optional. Base64 of 32 random bytes, turns on calendar subscriptions |
| `data-secret` | Base64 of 32 random bytes (`openssl rand -base64 32`), master key for the secrets the server stores in MongoDB. Not needed with a key service (kms) |
| `s3-access-key`, `s3-secret-key` | Keys of Hinata's S3 identity |
| `seaweedfs-admin-access-key`, `seaweedfs-admin-secret-key` | Only with SeaweedFS. Admin identity |
| `seaweedfs-sse-kek` | Only with SeaweedFS. 64 hex characters (`openssl rand -hex 32`) |
| `seaweedfs-jwt-volume-write`, `seaweedfs-jwt-volume-read`, `seaweedfs-jwt-filer-write`, `seaweedfs-jwt-filer-read` | Only with SeaweedFS. 64 hex characters each |
| `smtp-password`, `setup-admin-password`, `azure-connection-string` | Optional, as needed |

`hinata-mongodb-tls` needs `ca.crt`, `tls.crt` and `tls.key` (MongoDB server, with the DNS name
`<release>-mongodb-0.<release>-mongodb.<namespace>.svc.cluster.local` and `localhost`),
`client.crt` and `client.key` (client certificate of the server), `keyfile` (6 to 1024 base64
characters) and `root-password`. If the subject of your client certificate isn't
`CN=hinata-app`, set `mongodb.tls.clientSubject` to it in RFC 2253 form.

### Data services in a release of their own

To keep MongoDB and SeaweedFS apart from the server, for example in a namespace with stricter
network rules or in an Argo CD Application that never prunes, install the chart twice:

```yaml
# Release "hinata-data" in the namespace hinata-data: only the data services
server:
  enabled: false
app:
  enabled: false
secrets:
  generate: false
  existingSecret: hinata-data
mongodb:
  tls:
    existingSecret: hinata-mongodb-tls
    clientSubject: "CN=hinata-server"
```

```yaml
# Release "hinata" in the namespace hinata: server and web app
serverUrl: https://api.example.com
appUrl: https://hinata.example.com
secrets:
  generate: false
  existingSecret: hinata-server
mongodb:
  enabled: false
  external:
    uri: mongodb://hinata-mongodb-0.hinata-mongodb.hinata-data.svc.cluster.local:27017/hinata?replicaSet=rs0&tls=true&authMechanism=MONGODB-X509&authSource=$external
    tls:
      existingSecret: hinata-mongodb-client   # ca.crt, client.crt, client.key
seaweedfs:
  enabled: false
storage:
  s3:
    endpoint: http://hinata-seaweedfs.hinata-data.svc.cluster.local:8333
    sse: AES256
```

Set `fullnameOverride` in both so the object names don't depend on the release names. The
server's `s3-access-key` and `s3-secret-key` must match the ones in the data release's Secret.

### Traefik IngressRoute

If your Traefik only reads its own CRDs, use IngressRoute objects instead of Ingress objects:

```yaml
ingressRoute:
  enabled: true
  entryPoints: [websecure]
  tls:
    certResolver: le
```

### Unprivileged web app image

An unprivileged nginx build of the web app (port 8080, user 101, read-only root filesystem)
runs under the Pod Security Standard `restricted` with these values:

```yaml
app:
  containerPort: 8080
  podSecurityContext:
    runAsNonRoot: true
    runAsUser: 101
    runAsGroup: 101
    seccompProfile:
      type: RuntimeDefault
  securityContext:
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: ["ALL"]
      add: null   # removes the default capabilities of the root image
```

The chart always mounts `/tmp` as an `emptyDir`, where that image writes its runtime config.

## Your own MongoDB or object storage

```yaml
mongodb:
  enabled: false
  external:
    uri: mongodb://db1:27017,db2:27017/hinata?replicaSet=rs0&tls=true&authMechanism=MONGODB-X509&authSource=$external
    tls:
      existingSecret: my-mongodb-client   # ca.crt, client.crt, client.key

seaweedfs:
  enabled: false
storage:
  provider: s3
  s3:
    endpoint: https://s3.eu-central-1.amazonaws.com
    bucket: my-hinata-bucket
    region: eu-central-1
    addressingStyle: virtual
    sse: AES256
secrets:
  s3AccessKey: "..."
  s3SecretKey: "..."
```

Hinata needs a replica set, because it uses transactions. For Azure Blob Storage set
`storage.provider=azure` and `secrets.azureConnectionString`.

## Images and updates

The images follow `latest` by default and are pulled on every pod start. To pin a build, set the
digest:

```yaml
server:
  image:
    digest: sha256:...
app:
  image:
    digest: sha256:...
```

`helm upgrade` with a new chart version or `kubectl rollout restart deployment/hinata-server`
brings the newest images.

Every image also takes one string, which suits tools that update an `image:` line in place:

```yaml
server:
  image: registry.example.com/hinata-platform/hinata-server@sha256:...
```

A string image is pulled `IfNotPresent`. Helm logs a notice that it can't merge a string into
the default map; that is expected.

## Values

| Value | Default | Description |
| --- | --- | --- |
| `serverUrl` | `""` | Public address of the API server. Required. |
| `appUrl` | `""` | Public address of the web app. |
| `secrets.generate` | `true` | `false` for GitOps: no Secret from the chart, see GitOps. |
| `secrets.existingSecret` | `""` | Use your own Secret, see GitOps. |
| `secrets.smtpPassword` | `""` | Password of the SMTP account. |
| `secrets.setupAdminPassword` | `""` | Password of the first administrator with `server.setup.autoComplete`. |
| `secrets.dataSecret` | generated without kms | Master key for secrets stored in MongoDB, see Encryption. |
| `server.enabled` | `true` | Run the API server. |
| `server.image` | `latest` | Server image, as map (`repository`, `tag`, `digest`, `pullPolicy`) or one string. |
| `server.profiles` | `prod` | Spring profiles. |
| `server.trustedProxies` | `""` | CIDR list of your ingress or load balancer. |
| `server.corsAllowedOrigins` | `appUrl` | Allowed browser origins. |
| `server.webBaseUrl` | `appUrl` | Address of the web app in mail links. |
| `server.gatewayBaseUrl` | `https://connect.hinata.ahmadre.com` | Hinata Connect gateway for push and app links. |
| `server.mail.*` | | SMTP settings. Without `host` no mail is sent. |
| `server.setup.*` | | Create the organization and first administrator at the first start. |
| `server.env` | `{}` | More settings from the configuration reference, as `NAME: value`. |
| `server.extraEnv` | `[]` | More environment variables in Kubernetes form. |
| `server.envFrom` | `[]` | Environment variables from whole Secrets or ConfigMaps. |
| `server.hostAliases` / `app.hostAliases` | `[]` | Extra `/etc/hosts` entries. |
| `server.serviceAccount.create` / `.name` | `true` / `<fullname>-server` | ServiceAccount for the key service sign-in. |
| `server.resources` | 768Mi request, 2 CPU and 2Gi limit | |
| `server.initResources` | 500m CPU and 256Mi limit | Init containers of the server. |
| `app.enabled` | `true` | Serve the web app. |
| `app.defaultServer` | `serverUrl` | Server the web app connects to. |
| `app.containerPort` | `80` | `8080` for an unprivileged build. |
| `ingress.enabled` | `false` | Create Ingress objects for `serverUrl` and `appUrl`. |
| `ingress.className` | `""` | Ingress class. |
| `ingress.annotations` | `{}` | For example a cert-manager issuer. |
| `ingress.tls.enabled` | `true` | TLS section per host. |
| `ingress.tls.serverSecretName` / `appSecretName` | `<release>-server-tls` / `<release>-app-tls` | Certificate Secrets. |
| `ingressRoute.enabled` | `false` | Create Traefik IngressRoute objects instead of Ingress objects. |
| `ingressRoute.entryPoints` | `[websecure]` | |
| `ingressRoute.middlewares` | `[]` | Traefik middlewares for both routes. |
| `ingressRoute.tls.certResolver` / `.secretName` | `""` | Certificate resolver or Secret. |
| `mongodb.enabled` | `true` | Run MongoDB in the cluster. |
| `mongodb.persistence.size` | `20Gi` | |
| `mongodb.persistence.storageClass` | `""` | |
| `mongodb.wiredTigerCacheSizeGB` | `1` | |
| `mongodb.tls.existingSecret` | `""` | Your own certificates, see GitOps. |
| `mongodb.external.uri` | `""` | Connection string when `mongodb.enabled=false`. |
| `mongodb.external.tls.enabled` | `true` | X.509 sign-in at your own MongoDB. |
| `mongodb.external.tls.existingSecret` | `""` | `ca.crt`, `client.crt`, `client.key`. |
| `mongodb.external.tls.keystoreSecret` | `""` | Or `hinata-app.p12` and `truststore.p12`; passwords from `server.envFrom`. |
| `storage.provider` | `s3` | `s3` or `azure`. |
| `storage.s3.*` | | Endpoint, bucket, region, addressing style and SSE of an external S3 store. |
| `seaweedfs.enabled` | `true` | Run SeaweedFS in the cluster. |
| `seaweedfs.persistence.size` | `50Gi` | |
| `seaweedfs.backupIdentity` | `false` | Add a read-only S3 identity for backups. |
| `kms.provider` | `""` | `local` or `openbao`; empty picks `openbao` when a key service is set. |
| `kms.openbao.enabled` | `false` | Run OpenBao in the cluster as key service. |
| `kms.openbao.keyName` | `hinata` | Name of the Transit key. |
| `kms.openbao.seal.existingSecret` | `""` | Your own unseal key (`unseal.key`). |
| `kms.openbao.tls.existingSecret` | `""` | Your own `ca.crt`, `tls.crt`, `tls.key`, see GitOps. |
| `kms.openbao.persistence.size` | `1Gi` | |
| `kms.external.address` | `""` | Your own OpenBao, `https://` only. |
| `kms.external.caCertSecret` | `""` | Secret with `ca.crt` for it. |
| `kms.external.transitMount` / `keyName` | `transit` / `hinata` | |
| `kms.external.auth` | `kubernetes` | `kubernetes` or `token`. |
| `kms.external.role` / `authMount` | `hinata-server` / `kubernetes` | Kubernetes sign-in. |
| `kms.external.tokenSecret` | `""` | Secret with `token`, for `auth=token`. |
| `networkPolicy.enabled` | `false` | Restrict access to MongoDB, SeaweedFS and OpenBao. |
| `tests.enabled` | `true` | Add the `helm test` pod. |
| `imagePullSecrets` | `[]` | For a registry mirror. |
| `clusterDomain` | `cluster.local` | |

Every component also takes `resources`, `nodeSelector`, `tolerations`, `affinity`,
`priorityClassName`, `podAnnotations`, `podLabels`, `podSecurityContext` and `securityContext`.
See [values.yaml](values.yaml) for all of them.

## License

MIT. Hinata itself is licensed under GPL-3.0.
