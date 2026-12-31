#!/usr/bin/env bash
# Shows that run.sh notices a broken workflow: takes one thing out of a copy of the workflows, runs
# run.sh on the copy, and expects the named check to fail for each workflow that was changed.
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

IMAGES="build-runner-image build-teob-base-image"

mutate() { # <name> <section of run.sh that must notice it> <workflows> <yq expression> <text of the check that must fail>
  local dir="$WORK/$1" b f
  mkdir -p "$dir/workflows"; cp "$WF"/*.yml "$dir/workflows/"
  for b in $3; do
    f="$dir/workflows/$b.yml"; [ -f "$f" ] || f="$dir/workflows/$b-build-and-deploy.yml"
    yq -o=json '.' "$f" > "$dir/before"
    yq -i "$4" "$f" 2> "$dir/yq" || true
    # The change must be there, or the run below would prove nothing.
    if yq -o=json '.' "$f" | cmp -s - "$dir/before"; then echo "no change in $b" > "$dir/unchanged"; fi
  done
  echo "$3" > "$dir/changed"
  echo "$5" > "$dir/expected"
  STOP_AFTER="$2" WORKFLOWS="$dir/workflows" "$BASH" "$HERE/run.sh" > "$dir/log" 2>&1 && echo passed > "$dir/passed" || true
}

# Two lanes that run at the same time.
{
  mutate no-dockerfile-mapping 2 "$BUILDS" 'del(.env.DOCKERFILE)' "Build and push"
  mutate no-version-output 2 "$BUILDS" 'del(.jobs["build-and-publish"].outputs.version)' "GitOps chart bumped"
  mutate no-image-tag-output 2 "$BUILDS" 'del(.jobs["build-and-publish"].outputs.image_tag)' "the commit names version and image tag"
  mutate no-image-tag-in-deploy 2 "$BUILDS" 'del(.jobs.deploy.env.IMAGE_TAG)' "Update version in GitOps repo"
  mutate no-image-tag-in-chart-step 2 "$BUILDS" "del($HELM.env.IMAGE_TAG)" "Helm login"
  mutate no-needs 2 "$BUILDS" 'del(.jobs.deploy.needs)' "GitOps chart bumped"
  mutate wrong-dockerfile 2 "$BUILDS" '.env.DOCKERFILE = "${{ inputs.docker_context }}"' "the image is built from the context's Dockerfile"
  mutate old-gate 1 "$BUILDS" ".jobs.deploy.if = \"github.event_name != 'pull_request'\"" "pull_request_target on refs/heads/main, default branch main: skip"
  mutate main-in-the-gate 1 "$BUILDS" '.jobs.deploy.if |= sub("format[(][^)]*[)]", "'"'refs/heads/main'"'")' \
    "push on refs/heads/trunk, default branch trunk: deploy"
} &
{
  mutate no-exact-comparison 1 "$BUILDS" 'del(.jobs.deploy.steps[0])' "the exact comparison is the first step"
  mutate comparison-ignores-case 1 "$BUILDS" '.jobs.deploy.steps[0].run |= sub("pipefail", "pipefail; REF=${REF/MAIN/main}")' \
    "push on refs/heads/MAIN, default branch main"
  mutate chart-step-off 2 "$BUILDS" "$HELM.if = false" "Helm login & push chart as OCI: skipped"
  mutate loud-lint 2 "docker fullstack static" "$HELM.run |= sub(\"quiet_helm lint\", \"helm lint\")" "no value of the chart is in the log"
  mutate loud-package-and-push 2 "$BUILDS" "$HELM.run |= sub(\"quiet_helm p\", \"helm p\")" "no value of the chart is in the log"
  mutate arm64-off 2 rust '(.jobs[].steps[] | select(.id == "platforms")).run |= sub("linux/amd64,linux/arm64", "linux/amd64")' \
    "build_arm64 'true': built for linux/amd64,linux/arm64"
  mutate line-breaks-accepted 3 "$BUILDS $IMAGES" '(.jobs[].steps[] | select(.run == "*a line break*")).run |= sub("exit 1 ;;[ \n]+esac\n", ":;; esac\n")' \
    "nothing is written"
  mutate image-job-gates-off "" "$IMAGES" 'del(.jobs["build-and-push"].if)' "no inputs, no RUNNER_ENVIRONMENT: skipped"
  mutate rust-version-hard-coded "" build-runner-image '(.jobs[].steps[] | select(.name == "Build and verify*")).run |= sub("RUST_VERSION=[$][(][^)]*[)]", "RUST_VERSION=1.0.0")' \
    "the expected versions are those of the Dockerfile"
} &
wait

failures=0
for dir in "$WORK"/*/; do
  name="$(basename "$dir")" expected="$(cat "$dir/expected")"
  if [ -f "$dir/unchanged" ]; then echo "FAIL  $name: $(cat "$dir/unchanged")"; failures=$((failures + 1)); continue; fi
  if [ -f "$dir/passed" ]; then echo "FAIL  $name: run.sh passed"; failures=$((failures + 1)); continue; fi
  read -ra changed < "$dir/changed"
  for b in "${changed[@]}"; do
    failed="$(grep -E "^FAIL  ${b}[^a-z-]" "$dir/log" || true)"
    if grep -qF -- "$expected" <<< "$failed"; then echo "ok    $name: $b fails at '$expected'"
    else echo "FAIL  $name: $b did not fail at '$expected'"; failures=$((failures + 1)); fi
  done
done
echo "$(find "$WORK" -name expected | wc -l | tr -d ' ') mutations"
if [ "$failures" -gt 0 ]; then echo "$failures check(s) failed" >&2; exit 1; fi
echo "All mutations were noticed"
