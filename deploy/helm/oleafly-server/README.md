# Oleafly Server Helm chart

This chart runs Oleafly Server as one Kubernetes workload with persistent storage. It reuses the published multi-architecture server image and does not require Node, a compiler toolchain, PostgreSQL, Redis, or a separate web server in the cluster.

## Important operating model

Oleafly Server currently uses SQLite and keeps live collaboration rooms in its process. The chart therefore deliberately:

- fixes the replica count at **1**;
- uses `Recreate` so an upgrade never starts a second writer alongside the old one;
- does not provide an HPA or high-availability semantics;
- mounts a `ReadWriteOnce` volume at `/data`;
- retains the data PVC by default when the Helm release is uninstalled.

An upgrade or node failure can cause a short interruption. Oleafly clients reconnect automatically. Do not scale the Deployment manually.

## Prerequisites

- A Kubernetes cluster with a default StorageClass, or an existing RWO PVC.
- Helm 3.
- A public HTTPS address for the server.
- GitHub OAuth or an OpenID Connect provider. The server refuses to start without a sign-in method.
- An Ingress controller, Gateway, or other reverse proxy if you want to expose the Service externally. The chart does not require a particular implementation.

The Service is always `ClusterIP`. The chart's optional Ingress is only a standard `networking.k8s.io/v1` Ingress; you can leave it disabled and supply your own routing instead.

## Create the namespace and credentials

Create the namespace before installing:

```sh
kubectl create namespace oleafly
```

For GitHub, create an OAuth app with this callback URL:

```text
https://collab.example.org/auth/callback/github
```

Save the client secret in a local file that is not committed to Git, then create a Kubernetes Secret:

```sh
kubectl -n oleafly create secret generic oleafly-auth \
  --from-file=github-client-secret=./github-client-secret
```

The chart never creates a Secret containing your credentials. It mounts the existing Secret read-only under `/run/secrets/` and the server reads it through its `_FILE` setting. The server reads these files at startup, so after rotating credentials run `kubectl -n oleafly rollout restart deployment/oleafly-server` and wait for readiness.

## Minimal installation

Create `values.yaml`:

```yaml
config:
  publicUrl: https://collab.example.org
  serverName: Example Lab
  behindProxy: true
  # Prefer the actual proxy CIDRs in production. When set, proxyHops is omitted.
  trustedProxies: 10.0.0.0/8,192.168.0.0/16

extraEnv:
  - name: OLEAFLY_GITHUB_CLIENT_ID
    value: your-client-id
  - name: OLEAFLY_GITHUB_CLIENT_SECRET_FILE
    value: /run/secrets/auth/github-client-secret

secretMounts:
  - name: auth
    secretName: oleafly-auth

persistence:
  size: 20Gi
  # Empty uses the cluster default. Any existing StorageClass name is passed through.
  storageClassName: ""

# Leave disabled when another proxy or Gateway handles routing.
ingress:
  enabled: false

resources:
  requests:
    cpu: 250m
    memory: 512Mi
  limits:
    cpu: "1"
    memory: 1Gi
```

Install from a source checkout:

```sh
helm install oleafly-server ./deploy/helm/oleafly-server \
  --namespace oleafly \
  --values values.yaml
```

When a Server release includes the chart, the same chart is available as `oleafly-server-<version>.tgz` beside the other release artifacts:

```sh
version=<server-version>
curl -fLO "https://github.com/Oleafly/Oleafly/releases/download/server-v${version}/oleafly-server-${version}.tgz"
helm install oleafly-server "./oleafly-server-${version}.tgz" \
  --namespace oleafly \
  --values values.yaml
```

The release workflow verifies that the chart version and appVersion match the Server release. The default image tag is the chart appVersion; a digest can be used instead:

```yaml
image:
  repository: ghcr.io/oleafly/oleafly-server
  digest: sha256:<64-lowercase-hex-characters>
```

## Optional Ingress

`ingress.className`, `annotations`, `hosts`, and `tls` map directly to standard Ingress fields. There is no controller allowlist and no controller-specific annotation is enabled by default.

```yaml
ingress:
  enabled: true
  className: your-existing-ingress-class
  annotations: {}
  hosts:
    - host: collab.example.org
      paths:
        - path: /
          pathType: Prefix
  tls:
    - secretName: your-existing-tls-secret
      hosts:
        - collab.example.org
```

The reverse proxy must:

- pass WebSocket upgrades for `/ws`, and `/web/ws` when browser access is enabled;
- preserve `Authorization` and `Origin` headers;
- forward the client address with `X-Forwarded-For`;
- allow request bodies at least as large as `config.maxProjectMb` (200 MB by default);
- keep WebSockets open for at least an hour and keep long-poll requests open longer than `config.pollHoldSeconds` (25 seconds by default).

Use HTTP/1.1 for WebSocket connections. Web clients require a dedicated origin; browser access does not work under a URL subpath.

For ingress-nginx, controller-specific settings can be supplied without changing the chart, for example:

```yaml
ingress:
  annotations:
    nginx.ingress.kubernetes.io/proxy-read-timeout: "3600"
    nginx.ingress.kubernetes.io/proxy-send-timeout: "3600"
    nginx.ingress.kubernetes.io/proxy-body-size: 200m
```

Traefik handles WebSocket upgrades without the ingress-nginx annotations above. Configure its entrypoint, middleware, and timeout behavior according to your Traefik installation. Other controllers can use their own annotations or out-of-band configuration.

Set `config.behindProxy: true` only when traffic is expected through the proxy. Prefer `config.trustedProxies` with the proxy CIDRs. If the Service is accessed without a proxy, set `config.behindProxy: false`; the chart then omits both proxy-hop settings.

## Storage

Use the cluster's default StorageClass:

```yaml
persistence:
  size: 20Gi
  storageClassName: ""
```

Or name any StorageClass available in your cluster; the value is rendered without a provisioner allowlist:

```yaml
persistence:
  size: 20Gi
  storageClassName: your-existing-storage-class
```

To use an existing RWO claim and prevent the chart from creating another PVC:

```yaml
persistence:
  existingClaim: oleafly-data
```

Use a filesystem that supports SQLite reliably. Do not substitute an unverified shared NFS/RWX volume for the single-writer RWO model. The whole `/data` directory is mounted, including the SQLite WAL files and local blobs.

S3 can store project blobs and snapshots, but **does not replace the PVC**: SQLite always remains in `/data`. The current S3 implementation uses a static access key and secret. Supply those through `extraEnv` and `secretMounts` like the other credentials.

## OpenID Connect and other settings

An OIDC provider can replace or supplement GitHub. Its callback path is `/auth/callback/<provider-name-in-lowercase>`.

```yaml
extraEnv:
  - name: OLEAFLY_OIDC_UNIVERSITY_ISSUER
    value: https://sso.example.org/realms/university
  - name: OLEAFLY_OIDC_UNIVERSITY_CLIENT_ID
    value: your-client-id
  - name: OLEAFLY_OIDC_UNIVERSITY_CLIENT_SECRET_FILE
    value: /run/secrets/auth/oidc-client-secret
  - name: OLEAFLY_OIDC_UNIVERSITY_LABEL
    value: University login

secretMounts:
  - name: auth
    secretName: oleafly-auth
```

Add the corresponding `oidc-client-secret` key to the existing Secret. SMTP, S3, limits, and the remaining server settings can be supplied in the same way. Do not use `extraEnv` to override the chart-managed bind address, data directory, public URL, proxy, or probe-related values; the chart rejects those duplicates.

Frequently used values:

| Value | Default | Purpose |
| --- | --- | --- |
| `config.publicUrl` | required | Exact external HTTPS origin used by clients |
| `config.serverName` | `Oleafly Server` | Display name |
| `config.web` | `false` | Serve the embedded browser app |
| `config.maxProjectMb` | `200` | Project upload limit in MB |
| `config.snapshotMemoryMb` | unset | Override the automatic snapshot/transfer memory budget |
| `image.tag` | chart appVersion | Exact image tag |
| `image.digest` | empty | Use an image digest instead of a tag |
| `service.port` | `8080` | ClusterIP Service port |
| `persistence.size` | `10Gi` | New PVC request |
| `persistence.storageClassName` | empty | Arbitrary StorageClass name, or empty for the default |
| `persistence.existingClaim` | empty | Existing RWO claim name |
| `terminationGracePeriodSeconds` | `30` | Time for SIGTERM handling and client farewell |
| `probes.*` | see values.yaml | Probe timing only; probe paths are fixed |

Set resource limits deliberately. Snapshot construction can need substantially more memory than the stored snapshot. When `config.snapshotMemoryMb` is unset, the server derives its budget from the detected container/cgroup memory.

## First administrator

Wait for readiness:

```sh
kubectl -n oleafly rollout status deployment/oleafly-server
curl -fsS "https://collab.example.org/readyz"
```

Until an administrator exists, every server start generates a new one-time setup code. Read only the newest one:

```sh
kubectl -n oleafly logs deployment/oleafly-server | grep 'Setup code:' | tail -n 1
```

Enter that code in Oleafly and sign in with your configured provider. For repeatable automation, `OLEAFLY_SETUP_CODE_FILE` can point to a mounted Secret key; remove that setting after the first administrator is created.

## Backup, upgrade, and rollback

**Back up before every upgrade.**

- With the default filesystem blob store, back up all of `/data`, including blobs and snapshots.
- With S3 blobs, back up `/data` for the database and the S3 bucket for files and snapshots. Keep the two at a consistent point in time.
- Keep a separate copy of your Helm values and external Secret definitions.

Set an exact image tag or digest and upgrade:

```sh
helm upgrade oleafly-server ./deploy/helm/oleafly-server \
  --namespace oleafly \
  --values values.yaml
kubectl -n oleafly rollout status deployment/oleafly-server
curl -fsS "https://collab.example.org/readyz"
```

The `Recreate` strategy causes a brief interruption while the old process stops and the new one starts. Database migrations run automatically when the new Server starts.

**Helm rollback only restores Kubernetes manifests.** It does not undo SQLite migrations or change S3 objects. Before running an older image, stop the server and restore the data backup that matches it. Never roll back only the image.

## Uninstall and data retention

```sh
helm uninstall oleafly-server --namespace oleafly
```

The PVC has `helm.sh/resource-policy: keep`, so uninstalling the release does not delete it. Reinstalling with the same release name reuses the retained claim. This behavior is covered by the cluster test.

Deleting data is a separate, explicit operation. Remove the PVC only after a verified backup, and handle the PV according to your provisioner's reclaim policy:

```sh
kubectl -n oleafly delete pvc oleafly-server-data
```

## Tests

Static validation:

```sh
helm lint --strict deploy/helm/oleafly-server \
  -f deploy/helm/oleafly-server/ci/minimal-values.yaml
helm lint --strict deploy/helm/oleafly-server \
  -f deploy/helm/oleafly-server/ci/full-values.yaml
sh deploy/helm/tests/render-test.sh
sh deploy/helm/tests/cleanup-test.sh
```

Run the real cluster lifecycle test against a published image:

```sh
sh deploy/helm/tests/cluster-test.sh \
  ghcr.io/oleafly/oleafly-server:<exact-version> \
  oleafly-helm-test
```

The test creates its own namespace and refuses to use an existing one. It verifies installation, secret files, readiness, routes, Pod recreation, upgrade, PVC retention, and reinstall. Its cleanup deletes only that test namespace and its associated test PV. Supply `KUBECONFIG` or `KUBE_CONTEXT` when your Helm installation does not inherit kubectl's context automatically.

The Server release workflow's pull-request kind test uses the same lifecycle test with the image built from that pull request:

```sh
sh deploy/helm/tests/kind-test.sh oleafly-server:ci-amd64
```

The kind wrapper additionally requires Docker. Tool downloads used by CI are pinned and SHA256-verified by `install-tools.sh`.
