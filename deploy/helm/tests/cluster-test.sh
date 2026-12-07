#!/bin/sh
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
chart=$repo/deploy/helm/oleafly-server
image=${1:?usage: cluster-test.sh <image> [namespace]}
namespace=${2:-oleafly-helm-test-$$}
context=${KUBE_CONTEXT:-}
work=$(mktemp -d "${TMPDIR:-/tmp}/oleafly-helm-cluster.XXXXXX")
port=${OLEAFLY_TEST_PORT:-18080}
port_forward_pid=
pv_name=
namespace_created=false

run_kubectl() {
	if [ -n "$context" ]; then
		command kubectl --context "$context" "$@"
	else
		command kubectl "$@"
	fi
}

run_helm() {
	if [ -n "$context" ]; then
		command helm --kube-context "$context" "$@"
	else
		command helm "$@"
	fi
}

stop_port_forward() {
	if [ -n "$port_forward_pid" ]; then
		kill "$port_forward_pid" >/dev/null 2>&1 || true
		wait "$port_forward_pid" >/dev/null 2>&1 || true
		port_forward_pid=
	fi
}

cleanup() {
	status=$?
	trap - EXIT
	stop_port_forward
	if [ "$namespace_created" = true ]; then
		if [ "$status" -ne 0 ]; then
			run_kubectl -n "$namespace" get pods,pvc,ingress 2>&1 || true
			run_kubectl -n "$namespace" logs deployment/oleafly-server --tail=100 2>&1 || true
		fi
		run_kubectl delete namespace "$namespace" --wait=true --timeout=120s >/dev/null 2>&1 || true
	fi
	if [ -n "$pv_name" ]; then
		claim=$(run_kubectl get pv "$pv_name" -o jsonpath='{.spec.claimRef.namespace}/{.spec.claimRef.name}' 2>/dev/null || true)
		if [ "$claim" = "$namespace/oleafly-server-data" ]; then
			run_kubectl delete pv "$pv_name" --wait=true --timeout=120s >/dev/null 2>&1 || true
		fi
	fi
	rm -rf "$work"
	exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

if run_kubectl get namespace "$namespace" >/dev/null 2>&1; then
	fail "namespace $namespace already exists; refusing to touch it"
fi
run_kubectl create namespace "$namespace" || fail "could not create namespace"
namespace_created=true

case "$image" in
	*@sha256:*)
		repository=${image%@*}
		digest=${image#*@}
		tag=
		;;
	*:*)
		repository=${image%:*}
		tag=${image##*:}
		digest=
		;;
	*)
		repository=$image
		tag=$(awk '$1 == "appVersion:" {print $2; exit}' "$chart/Chart.yaml")
		digest=
		;;
esac

cat >"$work/values.yaml" <<EOF
config:
  publicUrl: https://collab.example.test
  serverName: Cluster Test Lab
  web: true
  behindProxy: false
extraEnv:
  - name: OLEAFLY_GITHUB_CLIENT_ID
    value: smoke-client-id
  - name: OLEAFLY_GITHUB_CLIENT_SECRET_FILE
    value: /run/secrets/auth/github-client-secret
secretMounts:
  - name: auth
    secretName: fake-auth
persistence:
  size: 1Gi
resources:
  requests:
    cpu: 50m
    memory: 256Mi
  limits:
    cpu: "1"
    memory: 1Gi
ingress:
  enabled: false
EOF

run_kubectl -n "$namespace" create secret generic fake-auth \
	--from-literal=github-client-secret=smoke-secret || fail "could not create fake auth Secret"

install_chart() {
	run_helm "$1" oleafly-server "$chart" --namespace "$namespace" \
		-f "$work/values.yaml" \
		--set "image.repository=$repository" \
		--set "image.tag=$tag" \
		--set "image.digest=$digest" \
		--wait --timeout=6m || fail "helm $1 failed"
	run_kubectl -n "$namespace" wait --for=condition=Available deployment/oleafly-server --timeout=6m || fail "deployment is unavailable"
	pv_name=$(run_kubectl -n "$namespace" get pvc oleafly-server-data -o jsonpath='{.spec.volumeName}') || fail "data PVC is missing"
}

start_port_forward() {
	stop_port_forward
	run_kubectl -n "$namespace" port-forward service/oleafly-server "$port:8080" >"$work/port-forward.log" 2>&1 &
	port_forward_pid=$!
	attempt=0
	until curl -fsS --max-time 2 "http://127.0.0.1:$port/readyz" >/dev/null 2>&1; do
		attempt=$((attempt + 1))
		[ "$attempt" -lt 45 ] || {
			cat "$work/port-forward.log" >&2
			fail "server did not become ready"
		}
		sleep 2
	done
}

manifest() {
	expected_name=$1
	curl -fsS --max-time 10 "http://127.0.0.1:$port/.well-known/oleafly-server" >"$work/manifest.json" || fail "could not read manifest"
	python3 - "$work/manifest.json" "$expected_name" <<'PY'
import json
import sys

body = json.load(open(sys.argv[1]))
assert body["name"] == sys.argv[2], body["name"]
assert body["needs_setup"] is True
assert body["server_id"]
assert body["features"]["web"] is True
print(body["server_id"])
PY
}

check_routes() {
	code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$port/web/") || fail "web route failed"
	[ "$code" = 200 ] || fail "web route returned $code"
	code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
		-H 'Connection: Upgrade' \
		-H 'Upgrade: websocket' \
		-H 'Sec-WebSocket-Version: 13' \
		-H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
		"http://127.0.0.1:$port/ws") || fail "websocket route failed"
	[ "$code" = 401 ] || fail "unauthenticated websocket upgrade returned $code instead of 401"
	run_kubectl -n "$namespace" logs deployment/oleafly-server >"$work/server.log"
	grep -q 'Setup code:' "$work/server.log" || fail "latest log has no Setup Code"
	if grep -q 'is not a setting' "$work/server.log"; then
		fail "Kubernetes service links injected unknown OLEAFLY_ settings"
	fi
}

install_chart install
start_port_forward
first_id=$(manifest "Cluster Test Lab") || fail "could not read initial server id"
check_routes
printf 'ok   initial install is ready with server_id %s\n' "$first_id"

run_kubectl -n "$namespace" delete pod -l app.kubernetes.io/instance=oleafly-server --wait=true --timeout=120s || fail "could not delete server Pod"
run_kubectl -n "$namespace" wait --for=condition=Available deployment/oleafly-server --timeout=6m || fail "deployment did not recover"
start_port_forward
second_id=$(manifest "Cluster Test Lab") || fail "could not read server id after Pod restart"
[ "$second_id" = "$first_id" ] || fail "server id changed after Pod restart"
printf 'ok   Pod recreation preserved server_id\n'

run_helm upgrade oleafly-server "$chart" --namespace "$namespace" \
	-f "$work/values.yaml" \
	--set "image.repository=$repository" \
	--set "image.tag=$tag" \
	--set "image.digest=$digest" \
	--set 'config.serverName=Upgraded Cluster Test Lab' \
	--wait --timeout=6m || fail "helm upgrade failed"
start_port_forward
third_id=$(manifest "Upgraded Cluster Test Lab") || fail "could not read server id after upgrade"
[ "$third_id" = "$first_id" ] || fail "server id changed after upgrade"
printf 'ok   Helm upgrade preserved server_id\n'

run_helm uninstall oleafly-server --namespace "$namespace" || fail "helm uninstall failed"
run_kubectl -n "$namespace" get pvc oleafly-server-data >/dev/null || fail "uninstall removed the data PVC"
printf 'ok   Helm uninstall retained the data PVC\n'

install_chart install
start_port_forward
fourth_id=$(manifest "Cluster Test Lab") || fail "could not read server id after reinstall"
[ "$fourth_id" = "$first_id" ] || fail "server id changed after reinstall"
check_routes
printf 'ok   Helm reinstall reused the retained data\n'
printf 'PASS: %s in namespace %s\n' "$image" "$namespace"
