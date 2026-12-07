#!/bin/sh
set -eu

HELM_VERSION=${HELM_VERSION:-v3.22.1}
KUBECTL_VERSION=${KUBECTL_VERSION:-v1.36.0}
KIND_VERSION=${KIND_VERSION:-v0.33.0}
KUBECONFORM_VERSION=${KUBECONFORM_VERSION:-v0.8.0}
destination=${1:?usage: install-tools.sh <destination directory>}
work=$(mktemp -d "${TMPDIR:-/tmp}/oleafly-helm-tools.XXXXXX")

cleanup() {
	rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case $(uname -m) in
	x86_64 | amd64) arch=amd64 ;;
	aarch64 | arm64) arch=arm64 ;;
	*) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

mkdir -p "$destination"

fetch() {
	curl -fsSL --retry 3 --retry-delay 2 "$1" -o "$2"
}

verify() {
	file=$1
	expected=$2
	if ! printf '%s\n' "$expected" | grep -Eq '^[0-9a-f]{64}$'; then
		echo "invalid SHA256 for $file" >&2
		exit 1
	fi
	if command -v sha256sum >/dev/null 2>&1; then
		actual=$(sha256sum "$file" | awk '{print $1}')
	else
		actual=$(shasum -a 256 "$file" | awk '{print $1}')
	fi
	[ "$actual" = "$expected" ] || {
		echo "SHA256 mismatch for $file: expected $expected, got $actual" >&2
		exit 1
	}
}

helm_archive=helm-$HELM_VERSION-$os-$arch.tar.gz
fetch "https://get.helm.sh/$helm_archive" "$work/$helm_archive"
fetch "https://get.helm.sh/$helm_archive.sha256sum" "$work/$helm_archive.sha256sum"
verify "$work/$helm_archive" "$(awk '{print $1}' "$work/$helm_archive.sha256sum")"
tar -xzf "$work/$helm_archive" -C "$work"
cp "$work/$os-$arch/helm" "$destination/helm"

fetch "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/$os/$arch/kubectl" "$work/kubectl"
fetch "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/$os/$arch/kubectl.sha256" "$work/kubectl.sha256"
verify "$work/kubectl" "$(cat "$work/kubectl.sha256")"
cp "$work/kubectl" "$destination/kubectl"

kind_binary=kind-$os-$arch
fetch "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/$kind_binary" "$work/kind"
fetch "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/$kind_binary.sha256sum" "$work/kind.sha256sum"
verify "$work/kind" "$(awk '{print $1}' "$work/kind.sha256sum")"
cp "$work/kind" "$destination/kind"

kubeconform_archive=kubeconform-$os-$arch.tar.gz
fetch "https://github.com/yannh/kubeconform/releases/download/$KUBECONFORM_VERSION/$kubeconform_archive" "$work/$kubeconform_archive"
fetch "https://github.com/yannh/kubeconform/releases/download/$KUBECONFORM_VERSION/CHECKSUMS" "$work/CHECKSUMS"
expected=$(awk -v file="$kubeconform_archive" '$2 == file || $2 == "*" file {print $1}' "$work/CHECKSUMS")
verify "$work/$kubeconform_archive" "$expected"
tar -xzf "$work/$kubeconform_archive" -C "$work" kubeconform
cp "$work/kubeconform" "$destination/kubeconform"

chmod 0755 "$destination/helm" "$destination/kubectl" "$destination/kind" "$destination/kubeconform"
printf 'Installed Helm %s, kubectl %s, kind %s and kubeconform %s in %s\n' \
	"$HELM_VERSION" "$KUBECTL_VERSION" "$KIND_VERSION" "$KUBECONFORM_VERSION" "$destination"
