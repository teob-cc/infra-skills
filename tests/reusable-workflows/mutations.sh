#!/usr/bin/env bash
# Shows that run.sh notices a broken workflow: takes one thing out of a copy of the workflows, runs
# run.sh on the copy, and expects the named check to fail for each of the four builds.
#
# Usage: tests/reusable-workflows/mutations.sh        (needs what run.sh needs)
# The ${{ }} below are data.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$(cd "$HERE/../../.github/workflows" && pwd)"
WORK="$(mktemp -d -t reusable-workflows-mutations-XXXX)"
[ -d "$WORK" ] || exit 1
trap 'rm -rf "$WORK"' EXIT
BUILDS="docker fullstack rust static"
HELM='(.jobs["build-and-publish"].steps[] | select(.name == "Helm login*"))'

mutate() { # <name> <yq expression> <text of the check that must fail>
  local dir="$WORK/$1" b f
  mkdir -p "$dir/workflows"; cp "$WF"/*.yml "$dir/workflows/"
  for b in $BUILDS; do
    f="$dir/workflows/$b-build-and-deploy.yml"
    yq -o=json '.' "$f" > "$dir/before"
    yq -i "$2" "$f"
    # The change must be there, or the run below would prove nothing.
    if yq -o=json '.' "$f" | cmp -s - "$dir/before"; then echo "no change in $b" > "$dir/unchanged"; fi
  done
  echo "$3" > "$dir/expected"
  WORKFLOWS="$dir/workflows" "$BASH" "$HERE/run.sh" > "$dir/log" 2>&1 && echo passed > "$dir/passed" || true
}

mutate no-dockerfile-mapping 'del(.env.DOCKERFILE)' "Build and push" &
mutate no-version-output 'del(.jobs["build-and-publish"].outputs.version)' "GitOps chart bumped" &
mutate no-image-tag-output 'del(.jobs["build-and-publish"].outputs.image_tag)' "the commit names version and image tag" &
mutate no-image-tag-in-deploy 'del(.jobs.deploy.env.IMAGE_TAG)' "Update version in GitOps repo" &
wait
mutate no-image-tag-in-chart-step "del($HELM.env.IMAGE_TAG)" "Helm login" &
mutate no-needs 'del(.jobs.deploy.needs)' "GitOps chart bumped" &
mutate wrong-dockerfile '.env.DOCKERFILE = "${{ inputs.docker_context }}"' "the image is built from the context's Dockerfile" &
mutate old-gate ".jobs.deploy.if = \"github.event_name != 'pull_request'\"" "pull_request_target on refs/heads/main: skip" &
wait

failures=0
for dir in "$WORK"/*/; do
  name="$(basename "$dir")" expected="$(cat "$dir/expected")"
  if [ -f "$dir/unchanged" ]; then echo "FAIL  $name: $(cat "$dir/unchanged")"; failures=$((failures + 1)); continue; fi
  if [ -f "$dir/passed" ]; then echo "FAIL  $name: run.sh passed"; failures=$((failures + 1)); continue; fi
  for b in $BUILDS; do
    failed="$(grep -F "FAIL  $b: " "$dir/log" || true)"
    if grep -qF -- "$expected" <<< "$failed"; then echo "ok    $name: $b fails at '$expected'"
    else echo "FAIL  $name: $b did not fail at '$expected'"; failures=$((failures + 1)); fi
  done
done
if [ "$failures" -gt 0 ]; then echo "$failures check(s) failed" >&2; exit 1; fi
echo "All mutations were noticed"
