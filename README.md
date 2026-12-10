# Hinata Helm charts

Helm charts for running [Hinata](https://hinata.ahmadre.com) on Kubernetes.

| Chart | Description |
| --- | --- |
| [hinata](charts/hinata) | API server, web app, MongoDB with TLS and X.509 sign-in, SeaweedFS |

```sh
helm repo add hinata https://hinata.ahmadre.com/helm-charts
helm install hinata hinata/hinata --namespace hinata --create-namespace \
  --set serverUrl=https://api.example.com --set appUrl=https://hinata.example.com
```

Or from the OCI registry:

```sh
helm install hinata oci://ghcr.io/hinata-platform/charts/hinata \
  --namespace hinata --create-namespace -f my-values.yaml
```

The [chart README](charts/hinata/README.md) explains the values, backups, GitOps and how to use
your own MongoDB or object storage. The documentation has a step-by-step guide:
[Kubernetes and Helm](https://hinata.ahmadre.com/en/kubernetes.html).

Every pull request installs the chart in a kind cluster and runs `helm test`. A new chart version
on `main` is published to the Helm repository and to `ghcr.io/hinata-platform/charts`.

## License

MIT
