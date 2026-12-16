#!/usr/bin/env bash
# Checks the workflows in .github/workflows without running them on GitHub: the rules every workflow
# keeps, and the `run:` scripts themselves, taken out of the YAML and run with stand-ins for docker,
# helm, git, npm, cargo and sbt (stubs/). Nothing leaves the machine.
#
#   1. rules: no `${{ }}` in a script except the listed ones, no password as an argument, the deploy
#      job never runs for a pull request, job permissions, pinned QEMU image;
#   2. every script of the four build-and-deploy workflows, with ordinary inputs;
#   3. the same with inputs that hold spaces, quotes, backticks and $(...): each must arrive as one
#      argument and nothing in it may be executed;
#   4. the inputs that are commands (sbt): quotes, `&&` and several arguments still work;
#   5. the image workflows and the Nexus check of validate-runner.
#
# Usage: tests/reusable-workflows/run.sh        (needs bash, jq, mikefarah yq)
# WORKFLOWS=<dir> checks another copy of the workflows; CALLS_OUT=<file> keeps the recorded commands of
# part 2, to compare two versions.
# Literal ${...} in single quotes below are data, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
WF="${WORKFLOWS:-$REPO/.github/workflows}"
for tool in jq yq; do command -v "$tool" >/dev/null 2>&1 || { echo "Missing: $tool" >&2; exit 1; }; done
JQ="$(command -v jq)"; YQ="$(command -v yq)"
WORK="$(cd "$(mktemp -d -t reusable-workflows-test-XXXX)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

failures=0
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; failures=$((failures + 1)); }
check() { # <description> <command...>
  local d="$1"; shift
  if "$@"; then ok "$d"; else fail "$d"; fi
}
get() { "$YQ" -r "$2" "$WF/$1"; }

BUILDS="docker fullstack rust static"

# --- 1. rules -----------------------------------------------------------------------------------
echo "== 1. rules"
# sbt_build_command and e2e_sbt_command are commands by contract; the namespace is made of the run id.
found="$(for f in "$WF"/*.yml; do
  "$YQ" -o=json '.' "$f" | "$JQ" -r --arg f "$(basename "$f")" '.jobs[].steps[]? | select(.run) | .run
    | scan("\\$\\{\\{ *(.*?) *\\}\\}")[0] | $f + " " + .'
done | sort -u)"
allowed='fullstack-build-and-deploy.yml inputs.e2e_sbt_command
fullstack-build-and-deploy.yml inputs.sbt_build_command
validate-runner.yml steps.ns.outputs.namespace'
check 'only the listed ${{ }} stand in a script' [ "$found" = "$allowed" ]
[ "$found" = "$allowed" ] || diff <(echo "$allowed") <(echo "$found") || true

scripts="$(for f in "$WF"/*.yml; do get "$(basename "$f")" '.jobs[].steps[] | select(.run) | .run'; done)"
check "no login takes its password as an argument" \
  bash -c '! grep -nE "login.*( -p |--password[ =])|curl.* -u |^ *-u .*PASSWORD" <<< "$1"' _ "$scripts"

for b in $BUILDS; do
  f="$b-build-and-deploy.yml"
  check "$b: no deploy for a pull request" [ "$(get "$f" '.jobs.deploy.if')" = "github.event_name != 'pull_request'" ]
  check "$b: the build job reads contents, nothing else" \
    [ "$(get "$f" '.jobs["build-and-publish"].permissions | to_json(0)')" = '{"contents":"read"}' ]
  check "$b: the deploy job gets no GITHUB_TOKEN right" [ "$(get "$f" '.jobs.deploy.permissions | to_json(0)')" = '{}' ]
done
images="$(for f in "$WF"/*.yml; do
  get "$(basename "$f")" '.jobs[].steps[] | select(.uses == "docker/setup-qemu-action@*") | .with.image // "none"'; done)"
check "the QEMU image has a version tag and a digest" \
  bash -c '[ -n "$1" ] && ! grep -vE "^docker\.io/tonistiigi/binfmt:qemu-v[0-9.-]+@sha256:[0-9a-f]{64}$" <<< "$1"' _ "$images"

# --- running one step ---------------------------------------------------------------------------
# VALUES is a JSON object: expression text -> value. Every ${{ }} of the step's env and script is
# replaced by its value, as GitHub does it; an unknown expression is an error.
VALUES='{}'
set_value() { VALUES="$("$JQ" -c --arg k "$1" --arg v "$2" '.[$k] = $v' <<< "$VALUES")"; }
FILL='def fill: tostring | gsub("\\$\\{\\{ *(?<e>.*?) *\\}\\}"; .e as $e | if $v | has($e) then $v[$e] else error("no value for " + $e) end);'

run_step() { # <workflow file> <job> <step name or id>; runs in $RUN, output in $RUN/log
  local f="$1" step out rc=0
  step="$("$YQ" -o=json '.' "$WF/$f" | "$JQ" -c --arg j "$2" --arg s "$3" \
    '[.jobs[$j].steps[] | select(.name == $s or .id == $s)][0] // error("no step " + $s)')"
  "$JQ" -r --argjson v "$VALUES" "$FILL"' (.env // {}) | to_entries[] | "export \(.key)=\(.value | fill | @sh)"' <<< "$step" > "$WORK/env.sh"
  "$JQ" -r --argjson v "$VALUES" "$FILL"' .run | fill' <<< "$step" > "$WORK/script.sh"
  out="$WORK/output"; : > "$out"
  (
    # shellcheck disable=SC1091
    source "$WORK/env.sh"
    export GITHUB_OUTPUT="$out" CALLS="$RUN/calls" STDIN_LOG="$RUN/stdin" PATH="$HERE/stubs:/usr/bin:/bin"
    cd "$RUN/repo"
    if [ "$("$JQ" -r '.shell // ""' <<< "$step")" = bash ]; then
      bash --noprofile --norc -eo pipefail "$WORK/script.sh"
    else
      bash -e "$WORK/script.sh"
    fi
  ) > "$RUN/log" 2>&1 || rc=$?
  # Outputs of the step become values for the next ones.
  local id line; id="$("$JQ" -r '.id // ""' <<< "$step")"
  while IFS= read -r line; do
    case "$line" in *=*) set_value "steps.$id.outputs.${line%%=*}" "${line#*=}" ;; esac
  done < "$out"
  return "$rc"
}
step_ok() { # <label> <workflow file> <job> <step>
  if run_step "$2" "$3" "$4"; then ok "$1: $4"; else fail "$1: $4"; sed 's/^/      | /' "$RUN/log"; fi
}
called() { grep -qxF -- "$1" "$RUN/calls"; }
quoted() { printf '%q' "$1"; }

# What the workflow's own `env:` block holds, and a repository with a chart and a GitOps checkout.
prepare() { # <label> <image name> <context> <chart path> <custom tag> <email> <password>
  RUN="$WORK/$1"; VALUES='{}'
  mkdir -p "$RUN/repo/$3" "$RUN/repo/$4" "$RUN/repo/gitops/envs/prod/apps/$2"
  : > "$RUN/calls"; : > "$RUN/stdin"
  echo '{}' > "$RUN/repo/$3/package-lock.json"
  printf 'image:\n  repository: x\n  tag: "latest"\n' > "$RUN/repo/$4/values.yaml"
  printf 'version: 1.0.0\ndependencies:\n  - name: x\n    version: 0.0.1\n' > "$RUN/repo/gitops/envs/prod/apps/$2/Chart.yaml"
  export IMAGE_NAME="$2" CONTEXT="$3" DOCKERFILE="$3/Dockerfile" ENV_NAME=prod HARBOR_PROJECT=library
  export HARBOR_REGISTRY=harbor.example.com HARBOR_USERNAME='robot$ci' HARBOR_PASSWORD="$7"
  export NEXUS_REGISTRY=nexus.example.com NEXUS_USERNAME=ci NEXUS_PASSWORD="$7" NEXUS_URL=https://nexus.example.com
  export GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=1
  local k
  for k in IMAGE_NAME CONTEXT DOCKERFILE ENV_NAME HARBOR_PROJECT HARBOR_REGISTRY HARBOR_USERNAME HARBOR_PASSWORD; do
    set_value "env.$k" "${!k}"
  done
  set_value github.run_id 4242
  set_value inputs.image_tag "$5"
  set_value inputs.helm_chart_path "$4"
  set_value inputs.ci_email "$6"
  set_value inputs.build_arm64 true
  # The deploy job's own env block.
  export VERSION=202601.02.4242+hash.01234567
}

build_and_deploy() { # <label> <workflow>
  local f="$2-build-and-deploy.yml" build="Build and push (docker)"
  case "$2" in fullstack|rust) build="Build and push (podman/docker)" ;; esac
  step_ok "$1" "$f" build-and-publish "Log in to Harbor"
  step_ok "$1" "$f" build-and-publish "Compute version and tags"
  [ "$2" != static ] || step_ok "$1" "$f" build-and-publish "Install and build (npm)"
  [ "$2" != rust ] || step_ok "$1" "$f" build-and-publish "Determine build platforms"
  step_ok "$1" "$f" build-and-publish "$build"
  step_ok "$1" "$f" build-and-publish "Show pushed tags"
  if [ "$2" = rust ]; then
    # This script enters the build context before it packages the chart, so the chart path counts from there.
    mkdir -p "$RUN/repo/$CONTEXT/$CHART"
  fi
  step_ok "$1" "$f" build-and-publish "Helm login & push chart as OCI"
  export IMAGE_TAG=202601.02.4242-hash.01234567
  step_ok "$1" "$f" deploy "Update version in GitOps repo"
  unset IMAGE_TAG
}

# --- 2. ordinary inputs -------------------------------------------------------------------------
echo "== 2. ordinary inputs"
[ -z "${CALLS_OUT:-}" ] || : > "$CALLS_OUT"
for b in $BUILDS; do
  CHART=helm/app
  prepare "plain-$b" app backend/target/stage "$CHART" "" ci@example.com secret-1
  build_and_deploy "$b" "$b"
  check "$b: chart pushed under the run's version" \
    called "helm push app-202601.02.4242+hash.01234567.tgz oci://harbor.example.com/library/charts"
  check "$b: GitOps chart bumped, its own version untouched" \
    [ "$(get_versions="$RUN/repo/gitops/envs/prod/apps/app/Chart.yaml"; "$YQ" -r '.version + " " + .dependencies[0].version' "$get_versions")" = "1.0.0 $VERSION" ]
  if [ -n "${CALLS_OUT:-}" ]; then
    { echo "## $b"; sed -E 's#src=[^ ]*#src=TMP#' "$RUN/calls"; cat "$RUN/repo/$CHART/values.yaml"; } >> "$CALLS_OUT"
  fi
done

# Without Nexus credentials the docker workflow passes no secret. bash before 4.4 (macOS) cannot expand an
# empty array under `set -u`; the runners have bash 5.
if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then
  prepare no-nexus app ctx helm/app "" ci@example.com secret-1
  export NEXUS_USERNAME="" NEXUS_PASSWORD=""
  step_ok "docker without Nexus" docker-build-and-deploy.yml build-and-publish "Compute version and tags"
  step_ok "docker without Nexus" docker-build-and-deploy.yml build-and-publish "Build and push (docker)"
  check "docker without Nexus: no build secret" bash -c '! grep -qF -- --secret "$1"' _ "$RUN/calls"
else
  echo "skip  docker without Nexus credentials: needs bash 5"
fi

# --- 3. hostile inputs --------------------------------------------------------------------------
echo "== 3. inputs with spaces, quotes and commands"
BAD='a b'\''c "d"; touch pwned; $(touch pwned) `touch pwned` $HOME & e'
PASS='p'\''w "x" $(touch pwned) %s \n $HOME'
for b in $BUILDS; do
  CHART="chart $BAD"
  prepare "bad-$b" "img $BAD" "ctx $BAD" "$CHART" "tag $BAD" "mail $BAD" "$PASS"
  build_and_deploy "$b" "$b"
  check "$b: nothing in an input was executed" [ -z "$(find "$WORK" -name pwned)" ]
  image="harbor.example.com/library/img $BAD"
  case "$b" in
    rust) check "$b: the custom tag is one argument" grep -qF -- " -t $(quoted "$image:tag $BAD") --push $(quoted "ctx $BAD")" "$RUN/calls" ;;
    *) check "$b: the custom tag is one argument" called "docker push $(quoted "$image:tag $BAD")" ;;
  esac
  check "$b: the chart path is one argument" grep -qF -- "helm package $(quoted "$CHART") --version" "$RUN/calls"
  check "$b: the commit email is one argument" called "git config user.email $(quoted "mail $BAD")"
  check "$b: the password is in no argument" bash -c '! grep -qF -- "$1" "$2"' _ "$(quoted "$PASS")" "$RUN/calls"
  check "$b: helm reads the exact password from stdin" [ "$(grep -A1 -xF -- "-- helm" "$RUN/stdin" | tail -n1)" = "$PASS" ]
  check "$b: the user name keeps its dollar sign" \
    called "helm registry login harbor.example.com -u $(quoted 'robot$ci') --password-stdin"
done

# --- 4. inputs that are commands ----------------------------------------------------------------
echo "== 4. sbt commands"
prepare sbt app ctx helm/app "" ci@example.com secret-1
set_value inputs.sbt_build_command 'rm -rf /nonexistent/nexus*.example.com && sbt -Dharbor.env=prod "; test; Docker/stage" frontend Test/compile'
set_value inputs.e2e_sbt_command 'sbt e2eTest'
step_ok fullstack fullstack-build-and-deploy.yml build-and-publish "Build Docker stage (sbt)"
step_ok fullstack fullstack-build-and-deploy.yml build-and-publish "Run E2E tests"
check "a quoted argument stays one, the others are split" \
  called "sbt -Dharbor.env=prod $(quoted '; test; Docker/stage') frontend Test/compile"
check "the default E2E command is split" called "sbt e2eTest"

# --- 5. image workflows, validate-runner --------------------------------------------------------
echo "== 5. image workflows and validate-runner"
REGISTRY_EXPR="inputs.harbor_registry || format('harbor.{0}', inputs.base_domain || vars.BASE_DOMAIN)"
for f in build-runner-image.yml build-teob-base-image.yml; do
  for host in harbor.example.com "host $BAD"; do
    label="${f%.yml}-${host%% *}"
    prepare "$label" app ctx helm/app "" ci@example.com secret-1
    unset HARBOR_REGISTRY
    set_value "$REGISTRY_EXPR" "$host"
    set_value 'inputs.publish_latest != false' true
    step_ok "$label" "$f" build-and-push "Set Harbor registry URL"
    step_ok "$label" "$f" build-and-push "Compute tags"
    step_ok "$label" "$f" build-and-push "Show pushed tags"
    check "$label: the registry arrives unchanged" grep -qxF -- "Pushed to: $host/library/app" "$RUN/log"
  done
  set_value "$REGISTRY_EXPR" harbor.
  if run_step "$f" build-and-push "Set Harbor registry URL"; then fail "${f%.yml}: an empty base domain passed"; else ok "${f%.yml}: an empty base domain is refused"; fi
done
prepare nexus app ctx helm/app "" ci@example.com "$PASS"
step_ok validate-runner validate-runner.yml validate-runner "Test Nexus Connectivity"
check "Nexus: the header holds user and password" \
  grep -qxF -- "Authorization: Basic $(printf 'ci:%s' "$PASS" | "$HERE/stubs/base64")" "$RUN/stdin"
check "Nexus: the password is in no argument" bash -c '! grep -qF -- "$1" "$2"' _ "$(quoted "$PASS")" "$RUN/calls"
check "nothing in an input was executed" [ -z "$(find "$WORK" -name pwned)" ]

# --- 6. shellcheck ------------------------------------------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck: this test" shellcheck "$0" "$HERE/stubs/record" "$HERE/stubs/date" "$HERE/stubs/sed" "$HERE/stubs/base64"
fi

echo
if [ "$failures" -gt 0 ]; then echo "$failures check(s) failed" >&2; exit 1; fi
echo "All checks passed"
