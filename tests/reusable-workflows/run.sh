#!/usr/bin/env bash
# Checks the workflows in .github/workflows without running them on GitHub: the rules every workflow
# keeps, and the `run:` scripts themselves, taken out of the YAML and run with stand-ins for docker,
# helm, git, npm, cargo and sbt (stubs/). Nothing leaves the machine.
#
# A script sees only what GitHub would give it: every value comes from the `env:`, `outputs:` and `if:`
# of the workflow file (expr.jq reads the expressions), nothing is set by hand here. So a mapping that
# is missing or wrong fails the test; mutations.sh shows that it does.
#
#   1. rules: no `${{ }}` in a script except the listed ones, no password as an argument, the events
#      that deploy, job permissions, pinned QEMU image;
#   2. every script of the four build-and-deploy workflows, with ordinary inputs, from build to deploy;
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
# In two steps: bash 3.2 takes `cd ""` for the current folder, and the trap would delete what is in it.
WORK="$(mktemp -d -t reusable-workflows-test-XXXX)" && [ -n "$WORK" ] && [ -d "$WORK" ] \
  || { echo "mktemp made no scratch folder" >&2; exit 1; }
WORK="$(cd "$WORK" && pwd -P)"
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

# --- 0. this test -------------------------------------------------------------------------------
echo "== 0. this test"
check "a mktemp that fails stops the test and deletes nothing" "$BASH" "$REPO/tests/failing-mktemp.sh" "$0" "$WORK"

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

# What each event of a caller does. The default branch is `main`. A pull_request_target run has the ref
# of the base branch, also for a fork, so the ref alone proves nothing.
EVENTS='deploy push refs/heads/main
skip push refs/heads/feature/x
skip push refs/heads/main2
skip push refs/tags/main
deploy workflow_dispatch refs/heads/main
deploy workflow_dispatch refs/heads/feature/x
deploy schedule refs/heads/main
skip pull_request refs/pull/7/merge
skip pull_request refs/heads/main
skip pull_request_target refs/heads/main
skip pull_request_review refs/pull/7/merge
skip pull_request_review_comment refs/pull/7/merge
skip issue_comment refs/heads/main
skip merge_group refs/heads/gh-readonly-queue/main/pr-7
skip workflow_run refs/heads/main
skip repository_dispatch refs/heads/main
skip release refs/tags/v1
skip create refs/heads/feature/x
skip an_event_of_the_future refs/heads/main'
deploys() { # <workflow file>: the lines of EVENTS with what its deploy gate really does
  get "$1" '.jobs.deploy.if // "true"' | "$JQ" -L "$HERE" -Rrs --arg events "$EVENTS" 'include "expr";
    . as $gate | $events | split("\n")[] | split(" ") as [$_, $event, $ref]
    | {github: {event_name: $event, ref: $ref, event: {repository: {default_branch: "main"}}}, inputs: {}} as $context
    | (try ($gate | condition($context) | if . then "deploy" else "skip" end) catch "error: \(.)")
    | gsub(" "; "_") + " \($event) \($ref)"'
}

for b in $BUILDS; do
  f="$b-build-and-deploy.yml"
  real="$(deploys "$f")"
  while read -r expected event ref; do
    check "$b: $event on $ref: $expected" grep -qxF "$expected $event $ref" <<< "$real"
  done <<< "$EVENTS"
  check "$b: the build job reads contents, nothing else" \
    [ "$(get "$f" '.jobs["build-and-publish"].permissions | to_json(0)')" = '{"contents":"read"}' ]
  check "$b: the deploy job gets no GITHUB_TOKEN right" [ "$(get "$f" '.jobs.deploy.permissions | to_json(0)')" = '{}' ]
done
images="$(for f in "$WF"/*.yml; do
  get "$(basename "$f")" '.jobs[].steps[] | select(.uses == "docker/setup-qemu-action@*") | .with.image // "none"'; done)"
check "the QEMU image has a version tag and a digest" \
  bash -c '[ -n "$1" ] && ! grep -vE "^docker\.io/tonistiigi/binfmt:qemu-v[0-9.-]+@sha256:[0-9a-f]{64}$" <<< "$1"' _ "$images"

# --- running one step ---------------------------------------------------------------------------
# CONTEXT_JSON holds what expressions can read: github, inputs, secrets, vars, needs, steps and env.
CONTEXT_JSON='{}'
MARKER=value-that-stays-out-of-the-log
RUNNER_ENV=()   # KEY=value that the runner itself provides, beside GitHub's own variables
eval_json() { # <filter> [jq options]; input: the workflow as JSON
  local filter="$1"; shift
  "$JQ" -L "$HERE" -c --argjson c "$CONTEXT_JSON" "$@" 'include "expr"; '"$filter" "$RUN/workflow.json"
}
set_context() { CONTEXT_JSON="$("$JQ" -c --argjson v "$2" "$1"' = $v' <<< "$CONTEXT_JSON")"; }

enter_job() { # <job>: its env, no steps yet, and in `needs` only the jobs that it names
  JOB="$1"
  set_context .steps '{}'
  set_context .needs "$("$JQ" -c --arg j "$JOB" --slurpfile w "$RUN/workflow.json" \
    '. as $done | [$w[0].jobs[$j].needs // empty] | flatten | map({key: ., value: $done[.]}) | from_entries' "$RUN/done.json")"
  set_context .env '{}'
  set_context .env "$(eval_json '(.env // {}) | map_values(fill($c))')"
  set_context .env "$(eval_json '$c.env + ((.jobs[$j].env // {}) | map_values(fill($c)))' --arg j "$JOB")"
}
leave_job() { # what the job's `outputs:` hand to the jobs that need it
  local outputs; outputs="$(eval_json '(.jobs[$j].outputs // {}) | map_values(fill($c))' --arg j "$JOB")"
  "$JQ" -c --arg j "$JOB" --argjson o "$outputs" '.[$j] = {outputs: $o}' "$RUN/done.json" > "$RUN/done.new"
  mv "$RUN/done.new" "$RUN/done.json"
}

# A step that cannot be prepared ends the test: it must not count as a step that failed as it should.
broken() { echo "FAIL  $(basename "$RUN"): cannot prepare the step '$1'" >&2; exit 1; }

run_step() { # <step name or id> of the current job; runs in $RUN/repo, output in $RUN/log and $RUN/logs
  local step rc=0 id outputs
  step="$(eval_json '[.jobs[$j].steps[] | select(.name == $s or .id == $s)][0] // error("no step " + $s)' \
    --arg j "$JOB" --arg s "$1")" || broken "$1"
  : > "$RUN/output"; : > "$RUN/log"
  {
    # A clean environment: nothing of this test or of the machine reaches the script.
    eval_json '$c.env + (($step.env // {}) | map_values(fill($c))) | to_entries[] | "export \(.key)=\(.value | @sh)"' \
      --argjson step "$step" -r || broken "$1"
    printf 'export PATH=%q\ncd %q\n' "$HERE/stubs:/usr/bin:/bin" "$RUN/repo"
    if [ "$("$JQ" -r '.shell // ""' <<< "$step")" = bash ]; then
      printf 'exec %q --noprofile --norc -eo pipefail %q\n' "$BASH" "$RUN/script.sh"
    else
      printf 'exec %q -e %q\n' "$BASH" "$RUN/script.sh"
    fi
  } > "$RUN/start.sh"
  eval_json '$step.run | fill($c)' --argjson step "$step" -r > "$RUN/script.sh" || broken "$1"
  env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" CALLS="$RUN/calls" STDIN_LOG="$RUN/stdin" GITHUB_OUTPUT="$RUN/output" \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=1 \
    ${RUNNER_ENV[@]+"${RUNNER_ENV[@]}"} "$BASH" --noprofile --norc "$RUN/start.sh" > "$RUN/log" 2>&1 || rc=$?
  cat "$RUN/log" >> "$RUN/logs"
  # Outputs of the step become values for the next ones.
  id="$("$JQ" -r '.id // ""' <<< "$step")"
  if [ -n "$id" ]; then
    outputs="$("$JQ" -Rnc '[inputs | capture("^(?<key>[^=]+)=(?<value>.*)$")] | from_entries' "$RUN/output")"
    set_context ".steps[\"$id\"]" "{\"outputs\":$outputs}"
  fi
  return "$rc"
}
step_ok() { # <label> <step>
  if run_step "$2"; then ok "$1: $2"; else fail "$1: $2"; sed 's/^/      | /' "$RUN/log"; fi
}
called() { grep -qxF -- "$1" "$RUN/calls"; }
quoted() { printf '%q' "$1"; }
absent() { ! grep -qF -- "$1" "$2"; } # <text> <file>

# The inputs of a caller, and what the run sees of them: the declared inputs with their defaults.
app_inputs() { # <image name> <context> <chart path> <custom tag> <email>
  "$JQ" -nc '{environment: "prod", base_domain: "example.com", image_name: $ARGS.positional[0], docker_context: $ARGS.positional[1],
    helm_chart_path: $ARGS.positional[2], image_tag: $ARGS.positional[3], ci_email: $ARGS.positional[4]}' --args "$@"
}
SECRETS=HARBOR+NEXUS
prepare() { # <label> <workflow file> <inputs as JSON> <password>
  local given="$3"
  RUN="$WORK/$1"; RUNNER_ENV=()
  mkdir -p "$RUN/repo"; : > "$RUN/calls"; : > "$RUN/cwd"; : > "$RUN/stdin"; : > "$RUN/logs"; echo '{}' > "$RUN/done.json"
  "$YQ" -o=json '.' "$WF/$2" > "$RUN/workflow.json"
  CONTEXT_JSON="$("$JQ" -c --argjson given "$given" --arg secrets "$SECRETS" --arg password "$4" '
    ((.on.workflow_call // .on.workflow_dispatch).inputs // {}) as $declared
    | (($given | keys) - ($declared | keys)) as $unknown
    | if $unknown != [] then error("inputs that the workflow does not declare: \($unknown)") else . end
    | {github: {event_name: "push", ref: "refs/heads/main", run_id: 4242, repository_owner: "example"}, vars: {}, needs: {}, steps: {}, env: {},
       inputs: (($declared | map_values(.default)) + $given),
       secrets: ([$secrets | split("+")[] | select(. != "")
         | {key: "\(.)_USERNAME", value: (if . == "HARBOR" then "robot$ci" else "ci" end)}, {key: "\(.)_PASSWORD", value: $password}] | from_entries)}' \
    "$RUN/workflow.json")"
}

# A calling repository with a build context and a chart, and a checkout of the GitOps repository. The
# marker stands where values.yaml may hold anything, also behind a tag that the workflow leaves alone.
app_repo() { # <image name> <context> <chart path>
  local app="$RUN/repo/gitops/envs/prod/apps/$1"
  mkdir -p "$RUN/repo/$2" "$RUN/repo/$3" "$app"
  echo '{}' > "$RUN/repo/$2/package-lock.json"
  printf 'apiVersion: v2\nname: app\nversion: 0.0.0\n' > "$RUN/repo/$3/Chart.yaml"
  printf 'image:\n  repository: x\n  tag: "latest"\napiToken: %s\nsidecar:\n  tag: v1 # %s\n' "$MARKER" "$MARKER" > "$RUN/repo/$3/values.yaml"
  printf 'version: 1.0.0\ndescription: %s\ndependencies:\n  - name: x\n    version: 0.0.1\n' "$MARKER" > "$app/Chart.yaml"
}

HELM_STEP="Helm login & push chart as OCI"
build_steps() { # <label> <build>: the steps before the chart
  local build="Build and push (docker)"
  case "$2" in fullstack|rust) build="Build and push (podman/docker)" ;; esac
  enter_job build-and-publish
  step_ok "$1" "Log in to Harbor"
  step_ok "$1" "Compute version and tags"
  [ "$2" != static ] || step_ok "$1" "Install and build (npm)"
  [ "$2" != rust ] || step_ok "$1" "Determine build platforms"
  step_ok "$1" "$build"
  step_ok "$1" "Show pushed tags"
}
build_and_deploy() { # <label> <build>
  build_steps "$1" "$2"
  step_ok "$1" "$HELM_STEP"
  leave_job
  enter_job deploy
  step_ok "$1" "Update version in GitOps repo"
}

# --- 2. ordinary inputs -------------------------------------------------------------------------
echo "== 2. ordinary inputs"
[ -z "${CALLS_OUT:-}" ] || : > "$CALLS_OUT"
VERSION=202601.02.4242+hash.01234567 IMAGE_TAG=202601.02.4242-hash.01234567
for b in $BUILDS; do
  CHART=helm/app CTX=backend/target/stage
  prepare "plain-$b" "$b-build-and-deploy.yml" "$(app_inputs app "$CTX" "$CHART" "" ci@example.com)" secret-1
  app_repo app "$CTX" "$CHART"
  build_and_deploy "$b" "$b"
  check "$b: the image is built from the context's Dockerfile" \
    grep -qE -- "^docker .*build .* -f $CTX/Dockerfile -t harbor\.example\.com/library/app:$IMAGE_TAG .*$CTX\$" "$RUN/calls"
  check "$b: the chart holds the image tag" [ "$("$YQ" -r .image.tag "$RUN/repo/$CHART/values.yaml")" = "$IMAGE_TAG" ]
  check "$b: chart packaged from the caller's path" called "helm package $CHART --version $VERSION --app-version $VERSION"
  check "$b: chart pushed under the run's version" \
    called "helm push app-$VERSION.tgz oci://harbor.example.com/library/charts"
  [ "$b" != rust ] || check "$b: cargo tests run in the build context" grep -qxF "cargo $RUN/repo/$CTX" "$RUN/cwd"
  check "$b: GitOps chart bumped, its own version untouched" \
    [ "$("$YQ" -r '.version + " " + .dependencies[0].version' "$RUN/repo/gitops/envs/prod/apps/app/Chart.yaml")" = "1.0.0 $VERSION" ]
  check "$b: the commit names version and image tag" \
    called "git commit -m $(quoted "app: set chart/app version=$VERSION; deps.app.version=$VERSION; image.tag=$IMAGE_TAG")"
  check "$b: the log names the expected tag" grep -qF "has the image tag $IMAGE_TAG" "$RUN/logs"
  check "$b: no other value of the chart is in the log" absent "$MARKER" "$RUN/logs"
  check "$b: no password is in the log" absent secret-1 "$RUN/logs"
  if [ -n "${CALLS_OUT:-}" ]; then
    { echo "## $b"; sed -E 's#src=[^ ]*#src=TMP#' "$RUN/calls"; cat "$RUN/repo/$CHART/values.yaml"; } >> "$CALLS_OUT"
  fi

  # A chart without a tag to set: the step stops, says which tag it wanted, and shows nothing of the file.
  prepare "no-tag-$b" "$b-build-and-deploy.yml" "$(app_inputs app "$CTX" "$CHART" "" ci@example.com)" secret-1
  app_repo app "$CTX" "$CHART"
  printf 'image:\n  tag: v1 # %s\napiToken: %s\n' "$MARKER" "$MARKER" > "$RUN/repo/$CHART/values.yaml"
  enter_job build-and-publish
  step_ok "$b, no tag" "Compute version and tags"
  if run_step "$HELM_STEP"; then fail "$b, no tag: the chart was accepted"; else ok "$b, no tag: the chart is refused"; fi
  check "$b, no tag: the log names the expected tag" grep -qE "^ERROR: .*$IMAGE_TAG" "$RUN/log"
  check "$b, no tag: no value of the chart is in the log" absent "$MARKER" "$RUN/log"
  check "$b, no tag: nothing is packaged or pushed" bash -c '! grep -qE "^helm (package|push)" "$1"' _ "$RUN/calls"
done

# Without Nexus credentials the docker workflow passes no secret. bash before 4.4 (macOS) cannot expand an
# empty array under `set -u`; the runners have bash 5.
if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then
  SECRETS=HARBOR
  prepare no-nexus docker-build-and-deploy.yml "$(app_inputs app ctx helm/app "" ci@example.com)" secret-1
  SECRETS=HARBOR+NEXUS
  app_repo app ctx helm/app
  enter_job build-and-publish
  step_ok "docker without Nexus" "Compute version and tags"
  step_ok "docker without Nexus" "Build and push (docker)"
  check "docker without Nexus: no build secret" absent --secret "$RUN/calls"
else
  echo "skip  docker without Nexus credentials: needs bash 5"
fi

# --- 3. hostile inputs --------------------------------------------------------------------------
echo "== 3. inputs with spaces, quotes and commands"
BAD='a b'\''c "d"; touch pwned; $(touch pwned) `touch pwned` $HOME & e'
PASS='p'\''w "x" $(touch pwned) %s \n $HOME'
for b in $BUILDS; do
  CHART="chart $BAD"
  prepare "bad-$b" "$b-build-and-deploy.yml" \
    "$(app_inputs "img $BAD" "ctx $BAD" "$CHART" "tag $BAD" "mail $BAD" | "$JQ" -c --arg b "$b" 'if $b == "rust" then .build_arm64 = true else . end')" "$PASS"
  app_repo "img $BAD" "ctx $BAD" "$CHART"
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
prepare sbt fullstack-build-and-deploy.yml "$(app_inputs app ctx helm/app "" ci@example.com | "$JQ" -c \
  '.sbt_build_command = $ARGS.positional[0] | .e2e_sbt_command = $ARGS.positional[1]' --args \
  'rm -rf /nonexistent/nexus*.example.com && sbt -Dharbor.env=prod "; test; Docker/stage" frontend Test/compile' 'sbt e2eTest')" secret-1
app_repo app ctx helm/app
enter_job build-and-publish
step_ok fullstack "Build Docker stage (sbt)"
step_ok fullstack "Run E2E tests"
check "a quoted argument stays one, the others are split" \
  called "sbt -Dharbor.env=prod $(quoted '; test; Docker/stage') frontend Test/compile"
check "the default E2E command is split" called "sbt e2eTest"

# --- 5. image workflows, validate-runner --------------------------------------------------------
echo "== 5. image workflows and validate-runner"
for f in build-runner-image.yml build-teob-base-image.yml; do
  name=github-runner; [ "$f" = build-runner-image.yml ] || name=teob-base
  for host in "" "host $BAD"; do
    label="${f%.yml}-${host%% *}"
    prepare "$label" "$f" "$("$JQ" -nc --arg h "$host" '{environment: "prod", base_domain: "example.com", harbor_registry: $h}')" secret-1
    enter_job build-and-push
    step_ok "$label" "Set Harbor registry URL"
    step_ok "$label" "Compute tags"
    step_ok "$label" "Show pushed tags"
    check "$label: the registry arrives unchanged" grep -qxF -- "Pushed to: ${host:-harbor.example.com}/library/$name" "$RUN/log"
  done
  prepare "${f%.yml}-no-domain" "$f" '{"environment":"prod","base_domain":""}' secret-1
  enter_job build-and-push
  if run_step "Set Harbor registry URL"; then fail "${f%.yml}: an empty base domain passed"; else ok "${f%.yml}: an empty base domain is refused"; fi
done
prepare nexus validate-runner.yml '{"environment":"prod"}' "$PASS"
# The runner's own environment holds these, not the workflow.
RUNNER_ENV=(NEXUS_URL=https://nexus.example.com NEXUS_USERNAME=ci "NEXUS_PASSWORD=$PASS")
enter_job validate-runner
step_ok validate-runner "Test Nexus Connectivity"
check "Nexus: the header holds user and password" \
  grep -qxF -- "Authorization: Basic $(printf 'ci:%s' "$PASS" | "$HERE/stubs/base64")" "$RUN/stdin"
check "Nexus: the password is in no argument" bash -c '! grep -qF -- "$1" "$2"' _ "$(quoted "$PASS")" "$RUN/calls"
check "nothing in an input was executed" [ -z "$(find "$WORK" -name pwned)" ]

# --- 6. shellcheck ------------------------------------------------------------------------------
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck: this test" shellcheck "$0" "$HERE/mutations.sh" "$REPO/tests/failing-mktemp.sh" "$HERE/stubs/record" "$HERE/stubs/date" "$HERE/stubs/sed" "$HERE/stubs/base64"
fi

echo
if [ "$failures" -gt 0 ]; then echo "$failures check(s) failed" >&2; exit 1; fi
echo "All checks passed"
