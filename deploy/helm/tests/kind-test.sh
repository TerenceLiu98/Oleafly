#!/bin/sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)
image=${1:?usage: kind-test.sh <image>}
name=oleafly-helm-$$
context=kind-$name
cluster_created=false

cleanup() {
	if [ "$cluster_created" = true ]; then
		kind delete cluster --name "$name" >/dev/null 2>&1 || true
	fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

command -v docker >/dev/null 2>&1 || { echo "kind test requires Docker" >&2; exit 1; }
if kind get clusters | grep -qx "$name"; then
	echo "kind cluster $name already exists" >&2
	exit 1
fi

docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
kind create cluster --name "$name"
cluster_created=true
kind load docker-image "$image" --name "$name"
KUBE_CONTEXT=$context sh "$here/cluster-test.sh" "$image" oleafly-helm-test
