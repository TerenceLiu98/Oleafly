#!/bin/sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
workflow=$repo/.github/workflows/server-helm.yml
release_workflow=$repo/.github/workflows/release-server.yml

python3 - "$workflow" "$release_workflow" <<'PY'
import re
import sys
import yaml

path, release_path = sys.argv[1:]
try:
    workflow = yaml.safe_load(open(path))
    release = yaml.safe_load(open(release_path))
except FileNotFoundError as error:
    raise SystemExit(f"workflow is missing: {error.filename}")

assert workflow["permissions"] == {"contents": "read"}
triggers = workflow.get("on", workflow.get(True))
expected_paths = ["deploy/helm/**", ".github/workflows/server-helm.yml"]
for event in ("push", "pull_request"):
    assert triggers[event]["paths"] == expected_paths, (event, triggers[event])

assert set(workflow["jobs"]) == {"render"}
for job_name, job in workflow["jobs"].items():
    permissions = job.get("permissions", {})
    assert all(level == "read" for level in permissions.values()), (job_name, permissions)
    for step in job["steps"]:
        uses = step.get("uses")
        if uses and not uses.startswith("./"):
            assert re.fullmatch(r"[^@]+@[0-9a-f]{40}", uses), (job_name, uses)
        if uses and uses.startswith("actions/checkout@"):
            assert step["with"]["persist-credentials"] is False

render_steps = "\n".join(step.get("run", "") for step in workflow["jobs"]["render"]["steps"])
assert "python3-yaml" in render_steps
assert "helm lint" in render_steps
assert "render-test.sh" in render_steps
assert "cleanup-test.sh" in render_steps
assert "kubeconform" in render_steps
release_triggers = release.get("on", release.get(True))
assert "deploy/helm/**" in release_triggers["pull_request"]["paths"]
build_steps = "\n".join(step.get("run", "") for step in release["jobs"]["build"]["steps"])
assert "sh deploy/helm/tests/kind-test.sh oleafly-server:ci-amd64" in build_steps
print("workflow permissions, paths, pinning and test jobs are valid")
PY
