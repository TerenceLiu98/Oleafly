#!/bin/sh
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/oleafly-helm-cleanup.XXXXXX")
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

make_kubectl_stub() {
	dir=$1
	cat >"$dir/kubectl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$STUB_LOG"
if [ "$1" = "get" ] && [ "$2" = "namespace" ]; then
	[ "$NAMESPACE_EXISTS" = "true" ]
	exit
fi
if [ "$1" = "create" ] && [ "$2" = "namespace" ]; then
	[ "$NAMESPACE_CREATE" = "true" ]
	exit
fi
if [ "$1" = "-n" ] && [ "$3" = "create" ]; then
	exit 1
fi
exit 1
EOF
	chmod 0755 "$dir/kubectl"
}

make_kind_stubs() {
	dir=$1
	cat >"$dir/docker" <<'EOF'
#!/bin/sh
exit 0
EOF
	cat >"$dir/kind" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$STUB_LOG"
if [ "$1" = "get" ] && [ "$2" = "clusters" ]; then
	if [ "$KIND_EXISTS" = "true" ]; then
		printf 'oleafly-helm-%s\n' "$PPID"
	fi
	exit 0
fi
if [ "$1" = "create" ] && [ "$2" = "cluster" ]; then
	[ "$KIND_CREATE" = "true" ]
	exit
fi
if [ "$1" = "load" ]; then
	exit 1
fi
if [ "$1" = "delete" ] && [ "$2" = "cluster" ]; then
	exit 0
fi
exit 1
EOF
	chmod 0755 "$dir/docker" "$dir/kind"
}

cluster_case() {
	name=$1
	exists=$2
	create=$3
	expect_delete=$4
	dir=$work/$name
	mkdir -p "$dir"
	: >"$dir/commands.log"
	make_kubectl_stub "$dir"
	PATH="$dir:$PATH" STUB_LOG="$dir/commands.log" NAMESPACE_EXISTS=$exists NAMESPACE_CREATE=$create \
		sh "$repo/deploy/helm/tests/cluster-test.sh" ghcr.io/oleafly/oleafly-server:test "$name" >"$dir/output.log" 2>&1
	status=$?
	if [ "$status" -eq 0 ]; then
		fail "$name (unexpected success)"
		return
	fi
	if [ "$expect_delete" = "true" ]; then
		if grep -qx "delete namespace $name --wait=true --timeout=120s" "$dir/commands.log"; then
			pass "$name"
		else
			fail "$name (owned namespace was not cleaned up)"
		fi
	elif grep -q '^delete namespace ' "$dir/commands.log"; then
		fail "$name (unowned namespace was deleted)"
	else
		pass "$name"
	fi
}

kind_case() {
	name=$1
	exists=$2
	create=$3
	expect_delete=$4
	dir=$work/$name
	mkdir -p "$dir"
	: >"$dir/commands.log"
	make_kind_stubs "$dir"
	PATH="$dir:$PATH" STUB_LOG="$dir/commands.log" KIND_EXISTS=$exists KIND_CREATE=$create \
		sh "$repo/deploy/helm/tests/kind-test.sh" oleafly-server:test >"$dir/output.log" 2>&1
	status=$?
	if [ "$status" -eq 0 ]; then
		fail "$name (unexpected success)"
		return
	fi
	if [ "$expect_delete" = "true" ]; then
		if grep -q '^delete cluster ' "$dir/commands.log"; then
			pass "$name"
		else
			fail "$name (owned kind cluster was not cleaned up)"
		fi
	elif grep -q '^delete cluster ' "$dir/commands.log"; then
		fail "$name (unowned kind cluster was deleted)"
	else
		pass "$name"
	fi
}

cluster_case existing-namespace true false false
cluster_case namespace-create-failure false false false
cluster_case created-namespace-cleanup false true true
kind_case existing-kind true false false
kind_case kind-create-failure false false false
kind_case created-kind-cleanup false true true

printf '\n%s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ]
