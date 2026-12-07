#!/bin/sh
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
chart=$repo/deploy/helm/oleafly-server
values=$chart/ci/minimal-values.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/oleafly-helm-render.XXXXXX")
passed=0
failed=0

cleanup() {
	rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

pass() {
	passed=$((passed + 1))
	printf 'ok   %s\n' "$1"
}

fail() {
	failed=$((failed + 1))
	printf 'FAIL %s\n' "$1" >&2
}

scenario() {
	name=$1
	shift
	if "$@"; then
		pass "$name"
	else
		fail "$name"
	fi
}

test_public_url_required() {
	if helm template oleafly-server "$chart" >"$work/missing-url.out" 2>"$work/missing-url.err"; then
		echo "chart rendered without config.publicUrl" >&2
		return 1
	fi
	grep -q 'config.publicUrl is required' "$work/missing-url.err"
}

render_minimal() {
	helm template oleafly-server "$chart" -f "$values" >"$work/minimal.yaml" 2>"$work/minimal.err" || {
		cat "$work/minimal.err" >&2
		return 1
	}
}

test_minimal_resources() {
	python3 - "$work/minimal.yaml" "$chart/Chart.yaml" <<'PY'
import sys
import yaml

manifest_path, chart_path = sys.argv[1:]
docs = [doc for doc in yaml.safe_load_all(open(manifest_path)) if doc]
chart = yaml.safe_load(open(chart_path))
by_kind = {}
for doc in docs:
    by_kind.setdefault(doc["kind"], []).append(doc)

assert set(by_kind) == {"Deployment", "PersistentVolumeClaim", "Service"}, by_kind.keys()
deployment = by_kind["Deployment"][0]
service = by_kind["Service"][0]
pvc = by_kind["PersistentVolumeClaim"][0]

assert deployment["spec"]["replicas"] == 1
assert deployment["spec"]["strategy"]["type"] == "Recreate"
assert deployment["spec"]["template"]["spec"]["automountServiceAccountToken"] is False
assert deployment["spec"]["template"]["spec"]["enableServiceLinks"] is False

pod = deployment["spec"]["template"]
pod_security = pod["spec"]["securityContext"]
assert pod_security["runAsNonRoot"] is True
assert pod_security["runAsUser"] == 10001
assert pod_security["runAsGroup"] == 10001
assert pod_security["fsGroup"] == 10001
assert pod_security["fsGroupChangePolicy"] == "OnRootMismatch"
assert pod_security["seccompProfile"]["type"] == "RuntimeDefault"

container = pod["spec"]["containers"][0]
assert container["image"] == f"ghcr.io/oleafly/oleafly-server:{chart['appVersion']}"
assert "latest" not in container["image"]
assert container["imagePullPolicy"] == "IfNotPresent"
assert container["ports"] == [{"name": "http", "containerPort": 8080}]
security = container["securityContext"]
assert security["allowPrivilegeEscalation"] is False
assert security["readOnlyRootFilesystem"] is True
assert security["capabilities"]["drop"] == ["ALL"]
assert container["volumeMounts"] == [{"name": "data", "mountPath": "/data"}]
assert pod["spec"]["terminationGracePeriodSeconds"] == 30

probes = {name: container[name] for name in ("startupProbe", "livenessProbe", "readinessProbe")}
assert probes["startupProbe"]["httpGet"]["path"] == "/healthz"
assert probes["livenessProbe"]["httpGet"]["path"] == "/healthz"
assert probes["readinessProbe"]["httpGet"]["path"] == "/readyz"
assert probes["readinessProbe"]["timeoutSeconds"] >= 10
assert probes["startupProbe"]["failureThreshold"] == 150
for probe in probes.values():
    assert probe["httpGet"]["port"] == "http"

env = {item["name"]: item for item in container["env"]}
assert env["OLEAFLY_PUBLIC_URL"]["value"] == "https://collab.example.test"
assert env["OLEAFLY_BIND"]["value"] == "0.0.0.0:8080"
assert env["OLEAFLY_DATA_DIR"]["value"] == "/data"
assert env["OLEAFLY_SERVER_NAME"]["value"] == "Render Test Lab"
assert env["OLEAFLY_BEHIND_PROXY"]["value"] == "true"
assert env["OLEAFLY_PROXY_HOPS"]["value"] == "1"
assert env["OLEAFLY_POLL_HOLD_SECONDS"]["value"] == "25"
assert env["OLEAFLY_MAX_PROJECT_MB"]["value"] == "200"
assert env["OLEAFLY_WEB"]["value"] == "false"
assert "OLEAFLY_TRUSTED_PROXIES" not in env
assert "OLEAFLY_SNAPSHOT_MEMORY_MB" not in env

assert service["spec"]["type"] == "ClusterIP"
assert service["spec"]["ports"] == [{"name": "http", "port": 8080, "targetPort": 8080}]
assert pvc["spec"]["accessModes"] == ["ReadWriteOnce"]
assert pvc["spec"]["resources"]["requests"]["storage"] == "10Gi"
assert pvc["metadata"]["annotations"]["helm.sh/resource-policy"] == "keep"
assert "storageClassName" not in pvc["spec"]
assert pod["spec"]["volumes"] == [{"name": "data", "persistentVolumeClaim": {"claimName": pvc["metadata"]["name"]}}]
assert deployment["spec"]["selector"]["matchLabels"] == pod["metadata"]["labels"]
PY
}

test_image_digest() {
	cat >"$work/digest-values.yaml" <<'EOF'
image:
  digest: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
EOF
	helm template oleafly-server "$chart" -f "$values" -f "$work/digest-values.yaml" >"$work/digest.yaml" || return 1
	python3 - "$work/digest.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
deployment = next(doc for doc in docs if doc["kind"] == "Deployment")
image = deployment["spec"]["template"]["spec"]["containers"][0]["image"]
assert image == "ghcr.io/oleafly/oleafly-server@sha256:" + "a" * 64, image
PY
}

test_invalid_digest() {
	if helm template oleafly-server "$chart" -f "$values" --set image.digest=sha256:invalid >"$work/invalid-digest.out" 2>"$work/invalid-digest.err"; then
		return 1
	fi
	grep -Eiq 'image\.digest|image/digest' "$work/invalid-digest.err"
}

test_existing_claim() {
	helm template oleafly-server "$chart" -f "$values" --set persistence.existingClaim=existing-team-data >"$work/existing-claim.yaml" || return 1
	python3 - "$work/existing-claim.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
assert all(doc["kind"] != "PersistentVolumeClaim" for doc in docs)
deployment = next(doc for doc in docs if doc["kind"] == "Deployment")
volume = deployment["spec"]["template"]["spec"]["volumes"][0]
assert volume == {"name": "data", "persistentVolumeClaim": {"claimName": "existing-team-data"}}
PY
}

test_arbitrary_storage_class() {
	helm template oleafly-server "$chart" -f "$values" --set persistence.storageClassName=custom.csi.example/storage >"$work/storage-class.yaml" || return 1
	python3 - "$work/storage-class.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
pvc = next(doc for doc in docs if doc["kind"] == "PersistentVolumeClaim")
assert pvc["spec"]["storageClassName"] == "custom.csi.example/storage"
PY
}

test_secret_mounts_and_image_pull_secrets() {
	cat >"$work/secrets-values.yaml" <<'EOF'
imagePullSecrets:
  - name: private-registry
secretMounts:
  - name: auth
    secretName: fake-auth
extraEnv:
  - name: OLEAFLY_GITHUB_CLIENT_ID
    value: smoke-client-id
  - name: OLEAFLY_GITHUB_CLIENT_SECRET_FILE
    value: /run/secrets/auth/github-client-secret
EOF
	helm template oleafly-server "$chart" -f "$values" -f "$work/secrets-values.yaml" >"$work/secrets.yaml" || return 1
	python3 - "$work/secrets.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
assert all(doc["kind"] != "Secret" for doc in docs)
deployment = next(doc for doc in docs if doc["kind"] == "Deployment")
pod = deployment["spec"]["template"]["spec"]
assert pod["imagePullSecrets"] == [{"name": "private-registry"}]
secret_volume = next(volume for volume in pod["volumes"] if volume["name"] == "auth")
assert secret_volume["secret"]["secretName"] == "fake-auth"
assert secret_volume["secret"]["defaultMode"] == 0o440
container = pod["containers"][0]
secret_mount = next(mount for mount in container["volumeMounts"] if mount["name"] == "auth")
assert secret_mount == {"name": "auth", "mountPath": "/run/secrets/auth", "readOnly": True}
env = {item["name"]: item for item in container["env"]}
assert env["OLEAFLY_GITHUB_CLIENT_SECRET_FILE"]["value"] == "/run/secrets/auth/github-client-secret"
PY
}

test_duplicate_secret_mount() {
	cat >"$work/duplicate-secret-values.yaml" <<'EOF'
secretMounts:
  - name: auth
    secretName: first
  - name: auth
    secretName: second
EOF
	if helm template oleafly-server "$chart" -f "$values" -f "$work/duplicate-secret-values.yaml" >"$work/duplicate-secret.out" 2>"$work/duplicate-secret.err"; then
		return 1
	fi
	grep -q 'secretMounts names must be unique' "$work/duplicate-secret.err"
}

test_reserved_secret_mount_name() {
	if helm template oleafly-server "$chart" -f "$values" --set secretMounts[0].name=data --set secretMounts[0].secretName=auth >"$work/reserved-secret.out" 2>"$work/reserved-secret.err"; then
		return 1
	fi
	grep -q 'secretMounts may not use reserved volume name data' "$work/reserved-secret.err"
}

test_reserved_pod_labels() {
	for label in app.kubernetes.io/name app.kubernetes.io/instance; do
		cat >"$work/reserved-label-values.yaml" <<EOF
podLabels:
  $label: conflict
EOF
		if helm template oleafly-server "$chart" -f "$values" -f "$work/reserved-label-values.yaml" >"$work/reserved-label.out" 2>"$work/reserved-label.err"; then
			return 1
		fi
		grep -q 'podLabels may not override selector label' "$work/reserved-label.err" || return 1
	done
}

test_reserved_pvc_annotation() {
	if helm template oleafly-server "$chart" -f "$values" --set 'persistence.annotations.helm\.sh/resource-policy=delete' >"$work/reserved-annotation.out" 2>"$work/reserved-annotation.err"; then
		return 1
	fi
	grep -q 'persistence.annotations may not override helm.sh/resource-policy' "$work/reserved-annotation.err"
}

test_numeric_storage_quantity() {
	helm template oleafly-server "$chart" -f "$values" --set-string persistence.size=100 >"$work/numeric-storage.yaml" || return 1
	python3 - "$work/numeric-storage.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
pvc = next(doc for doc in docs if doc["kind"] == "PersistentVolumeClaim")
storage = pvc["spec"]["resources"]["requests"]["storage"]
assert storage == "100", (storage, type(storage))
PY
}

test_scalar_resource_names() {
	helm template oleafly-server "$chart" -f "$values" \
		--set-string persistence.existingClaim=123 \
		--set-string secretMounts[0].name=auth \
		--set-string secretMounts[0].secretName=null >"$work/scalar-names.yaml" || return 1
	python3 - "$work/scalar-names.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
deployment = next(doc for doc in docs if doc["kind"] == "Deployment")
pod = deployment["spec"]["template"]["spec"]
claim = pod["volumes"][0]["persistentVolumeClaim"]["claimName"]
secret = pod["volumes"][1]["secret"]["secretName"]
assert claim == "123", (claim, type(claim))
assert secret == "null", (secret, type(secret))
PY
}

test_proxy_hops_limit() {
	if helm template oleafly-server "$chart" -f "$values" --set config.proxyHops=9 >"$work/proxy-hops.out" 2>"$work/proxy-hops.err"; then
		return 1
	fi
	grep -q 'config.proxyHops' "$work/proxy-hops.err"
}

test_server_name_limit() {
	long_name=$(printf '%081d' 0)
	if helm template oleafly-server "$chart" -f "$values" --set-string config.serverName="$long_name" >"$work/server-name.out" 2>"$work/server-name.err"; then
		return 1
	fi
	grep -q 'config.serverName' "$work/server-name.err"
}

test_reserved_env() {
	for env_name in OLEAFLY_BIND OLEAFLY_DATA_DIR OLEAFLY_PUBLIC_URL; do
		if helm template oleafly-server "$chart" -f "$values" --set "extraEnv[0].name=$env_name" --set "extraEnv[0].value=invalid" >"$work/reserved-$env_name.out" 2>"$work/reserved-$env_name.err"; then
			echo "overriding $env_name was accepted" >&2
			return 1
		fi
		grep -q "extraEnv may not override $env_name" "$work/reserved-$env_name.err" || return 1
	done
}

test_proxy_and_memory_overrides() {
	helm template oleafly-server "$chart" -f "$values" \
		--set config.trustedProxies='10.0.0.0/8\,192.168.0.0/16' \
		--set config.snapshotMemoryMb=768 \
		--set config.web=true >"$work/proxy-memory.yaml" || return 1
	python3 - "$work/proxy-memory.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
deployment = next(doc for doc in docs if doc["kind"] == "Deployment")
env = {item["name"]: item for item in deployment["spec"]["template"]["spec"]["containers"][0]["env"]}
assert "OLEAFLY_PROXY_HOPS" not in env
assert env["OLEAFLY_TRUSTED_PROXIES"]["value"] == "10.0.0.0/8,192.168.0.0/16"
assert env["OLEAFLY_SNAPSHOT_MEMORY_MB"]["value"] == "768"
assert env["OLEAFLY_WEB"]["value"] == "true"
PY
}

test_proxy_disabled() {
	helm template oleafly-server "$chart" -f "$values" --set config.behindProxy=false >"$work/proxy-disabled.yaml" || return 1
	python3 - "$work/proxy-disabled.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
deployment = next(doc for doc in docs if doc["kind"] == "Deployment")
env = {item["name"]: item for item in deployment["spec"]["template"]["spec"]["containers"][0]["env"]}
assert env["OLEAFLY_BEHIND_PROXY"]["value"] == "false"
assert "OLEAFLY_PROXY_HOPS" not in env
assert "OLEAFLY_TRUSTED_PROXIES" not in env
PY
}

test_generic_ingress() {
	cat >"$work/ingress-values.yaml" <<'EOF'
ingress:
  enabled: true
  className: arbitrary-controller
  annotations:
    example.com/transport: websocket
    example.com/custom: preserved
  hosts:
    - host: collab.example.test
      paths:
        - path: /
          pathType: Prefix
        - path: /web
          pathType: ImplementationSpecific
        - path: "*"
          pathType: ImplementationSpecific
  tls:
    - secretName: arbitrary-tls
      hosts:
        - collab.example.test
        - www.collab.example.test
EOF
	helm template oleafly-server "$chart" -f "$values" -f "$work/ingress-values.yaml" >"$work/ingress.yaml" || return 1
	python3 - "$work/ingress.yaml" <<'PY'
import sys
import yaml

docs = [doc for doc in yaml.safe_load_all(open(sys.argv[1])) if doc]
ingress = next(doc for doc in docs if doc["kind"] == "Ingress")
spec = ingress["spec"]
assert spec["ingressClassName"] == "arbitrary-controller"
assert ingress["metadata"]["annotations"] == {"example.com/transport": "websocket", "example.com/custom": "preserved"}
assert spec["tls"] == [{"secretName": "arbitrary-tls", "hosts": ["collab.example.test", "www.collab.example.test"]}]
paths = spec["rules"][0]["http"]["paths"]
assert [path["path"] for path in paths] == ["/", "/web", "*"]
assert [path["pathType"] for path in paths] == ["Prefix", "ImplementationSpecific", "ImplementationSpecific"]
assert all(path["backend"]["service"]["name"] == "oleafly-server" for path in paths)
assert all(path["backend"]["service"]["port"]["number"] == 8080 for path in paths)
PY
}

scenario "public URL is required" test_public_url_required
scenario "minimal values render" render_minimal
if [ "$failed" -eq 0 ] || [ -s "$work/minimal.yaml" ]; then
	scenario "single-instance workload, storage, security and probes" test_minimal_resources
else
	fail "single-instance workload, storage, security and probes (no manifest)"
fi

scenario "image digest replaces tag" test_image_digest
scenario "invalid image digest is rejected" test_invalid_digest
scenario "existing PVC is used without creating another" test_existing_claim
scenario "arbitrary storage class is preserved" test_arbitrary_storage_class
scenario "existing secrets and image pull secrets are mounted" test_secret_mounts_and_image_pull_secrets
scenario "duplicate secret mount names are rejected" test_duplicate_secret_mount
scenario "data volume name cannot be overridden by a secret mount" test_reserved_secret_mount_name
scenario "selector labels cannot be overridden" test_reserved_pod_labels
scenario "PVC retention annotation cannot be overridden" test_reserved_pvc_annotation
scenario "numeric storage quantities remain strings" test_numeric_storage_quantity
scenario "scalar Secret and PVC names remain strings" test_scalar_resource_names
scenario "proxy hops beyond the server limit are rejected" test_proxy_hops_limit
scenario "server names beyond the server limit are rejected" test_server_name_limit
scenario "reserved environment variables cannot be overridden" test_reserved_env
scenario "trusted proxies and memory overrides are coherent" test_proxy_and_memory_overrides
scenario "proxy settings are omitted when proxy mode is disabled" test_proxy_disabled
scenario "generic ingress fields are preserved" test_generic_ingress

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
