#!/usr/bin/env bash
# Checks the workflows in .github/workflows without running them on GitHub: the rules every workflow
# keeps, and the `run:` scripts themselves, taken out of the YAML and run with stand-ins for docker,
# helm, git, npm, cargo and sbt (stubs/). Nothing leaves the machine.
#
# A script sees only what GitHub would give it: every value comes from the `env:`, `outputs:` and `if:`
# of the workflow file (expr.jq reads the expressions), nothing is set by hand here. So a mapping that
# is missing or wrong fails the test, and so does a job or a step that its `if:` skips; mutations.sh
# shows that it does.
#
#   0. this test: a mktemp that fails, and the lines of GITHUB_OUTPUT that GitHub would refuse;
#   1. rules: no `${{ }}` in a script except the listed ones, no password as an argument, the events
#      and the refs that deploy, job permissions, pinned QEMU image;
#   2. every script of the four build-and-deploy workflows, with ordinary inputs, from build to deploy;
#      helm's own messages, which can quote the chart's values, stay out of the log (with the real
#      helm too, where it is installed);
#   3. the same with inputs that hold spaces, quotes, backticks and $(...): each must arrive as one
#      argument and nothing in it may be executed; an input with a line break is refused;
#   4. the inputs that are commands (sbt): quotes, `&&` and several arguments still work;
#   5. the image workflows and the Nexus check of validate-runner.
#
# Usage: tests/reusable-workflows/run.sh        (needs bash, jq, mikefarah yq)
# WORKFLOWS=<dir> checks another copy of the workflows; STOP_AFTER=<1|2|3> ends after that part;
# CALLS_OUT=<file> keeps the recorded commands of part 2, to compare two versions.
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

# The outputs that a step wrote, as JSON. GitHub refuses a line that is no `name=value`; a name that
# comes twice is what a line break in a value leaves. The scripts tested here do not use `name<<END`.
read_outputs() { # <file>
  "$JQ" -Rnce '[inputs | capture("^(?<key>[A-Za-z_][A-Za-z0-9_-]*)=(?<value>.*)$") // error("not a record: \(.)")]
    | if (map(.key) | unique | length) != length then error("a name comes twice") else from_entries end' "$1"
}
printf 'a=1\nb-c=x=y z\nd=\n' > "$WORK/outputs"
check "outputs: ordinary records are read" [ "$(read_outputs "$WORK/outputs")" = '{"a":"1","b-c":"x=y z","d":""}' ]
: > "$WORK/outputs"
check "outputs: none is no error" [ "$(read_outputs "$WORK/outputs")" = '{}' ]
for bad in 'a=1\nrest of a value\n' 'a=1\n\nb=2\n' '=1\n' 'a=1\na=2\n' 'a<<END\n1\nEND\n'; do
  # shellcheck disable=SC2059
  printf "$bad" > "$WORK/outputs"
  if read_outputs "$WORK/outputs" > /dev/null 2>&1; then fail "outputs: accepted $bad"; else ok "outputs: refused $bad"; fi
done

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

# What each event of a caller does, by the `if:` of the deploy job. DEFAULT is the default branch; the
# table is tried with two names for it. A pull_request_target run has the ref of the base branch, also
# for a fork, so the ref alone proves nothing.
EVENTS='deploy push refs/heads/DEFAULT
skip push refs/heads/feature/x
skip push refs/heads/DEFAULT2
skip push refs/heads/OTHER
skip push refs/tags/DEFAULT
deploy workflow_dispatch refs/heads/DEFAULT
deploy workflow_dispatch refs/heads/feature/x
deploy schedule refs/heads/DEFAULT
skip pull_request refs/pull/7/merge
skip pull_request refs/heads/DEFAULT
skip pull_request_target refs/heads/DEFAULT
skip pull_request_review refs/pull/7/merge
skip pull_request_review_comment refs/pull/7/merge
skip issue_comment refs/heads/DEFAULT
skip merge_group refs/heads/gh-readonly-queue/DEFAULT/pr-7
skip workflow_run refs/heads/DEFAULT
skip repository_dispatch refs/heads/DEFAULT
skip release refs/tags/v1
skip create refs/heads/feature/x
skip an_event_of_the_future refs/heads/DEFAULT'
events_for() { # <default branch> <another branch>
  sed -e "s#DEFAULT#$1#" -e "s#OTHER#$2#" <<< "$EVENTS"
}
deploys() { # <workflow file> <default branch> <events>: the events with what the `if:` really does
  "$YQ" -o=json '.jobs.deploy' "$WF/$1" | "$JQ" -L "$HERE" -r --arg default "$2" --arg events "$3" 'include "expr";
    . as $job | $events | split("\n")[] | split(" ") as [$_, $event, $ref]
    | {github: {event_name: $event, ref: $ref, event: {repository: {default_branch: $default}}}, inputs: {}} as $context
    | (try ($job | runs($context) | if . then "deploy" else "skip" end) catch "error: \(.)")
    | gsub(" "; "_") + " \($event) \($ref)"'
}
# GitHub's == ignores case, so the first step of the deploy job compares once more. This is what that
# step does by itself: <passes|refuses> <event> <ref> <default branch, `-` for none>.
GUARD_STEP="Check the ref that deploys"
GUARDED='passes push refs/heads/main main
passes push refs/heads/trunk trunk
refuses push refs/heads/MAIN main
refuses push refs/heads/main Main
refuses push refs/heads/feature/x main
refuses push refs/heads/main trunk
refuses push refs/tags/main main
refuses push refs/heads/main -
refuses push refs/heads/ -
passes workflow_dispatch refs/heads/feature/x main
passes workflow_dispatch refs/heads/MAIN main
passes schedule refs/heads/main main
passes schedule refs/heads/main -
refuses pull_request_target refs/heads/main main'

for b in $BUILDS; do
  f="$b-build-and-deploy.yml"
  for branches in "main trunk" "trunk main"; do
    default="${branches% *}"; events="$(events_for "$default" "${branches#* }")"
    real="$(deploys "$f" "$default" "$events")"
    while read -r expected event ref; do
      check "$b: $event on $ref, default branch $default: $expected" grep -qxF "$expected $event $ref" <<< "$real"
    done <<< "$events"
  done
  check "$b: the exact comparison is the first step of the deploy job, and always runs" [ "$(get "$f" \
    '.jobs.deploy.steps[0] | .name + " " + (keys | sort | join(","))')" = "$GUARD_STEP env,name,run,shell" ]
  check "$b: the build job reads contents, nothing else" \
    [ "$(get "$f" '.jobs["build-and-publish"].permissions | to_json(0)')" = '{"contents":"read"}' ]
  check "$b: the deploy job gets no GITHUB_TOKEN right" [ "$(get "$f" '.jobs.deploy.permissions | to_json(0)')" = '{}' ]
done
check "the exact comparison is the same text in the four workflows" [ "$(for b in $BUILDS; do
  get "$b-build-and-deploy.yml" '.jobs.deploy.steps[0] | to_json(0)'; done | sort -u | wc -l | tr -d ' ')" = 1 ]
images="$(for f in "$WF"/*.yml; do
  get "$(basename "$f")" '.jobs[].steps[] | select(.uses == "docker/setup-qemu-action@*") | .with.image // "none"'; done)"
check "the QEMU image has a version tag and a digest" \
  bash -c '[ -n "$1" ] && ! grep -vE "^docker\.io/tonistiigi/binfmt:qemu-v[0-9.-]+@sha256:[0-9a-f]{64}$" <<< "$1"' _ "$images"

# --- running one step ---------------------------------------------------------------------------
# CONTEXT_JSON holds what expressions can read: github, inputs, secrets, vars, needs, steps and env.
CONTEXT_JSON='{}'
MARKER="value-that-stays-out-of-the-log"
RUNNER_ENV=()   # KEY=value that the runner itself provides, beside GitHub's own variables
eval_json() { # <filter> [jq options]; input: the workflow as JSON
  local filter="$1"; shift
  "$JQ" -L "$HERE" -c --argjson c "$CONTEXT_JSON" "$@" 'include "expr"; '"$filter" "$RUN/workflow.json"
}
set_context() { CONTEXT_JSON="$("$JQ" -c --argjson v "$2" "$1"' = $v' <<< "$CONTEXT_JSON")"; }

# Whether the `if:` of a job lets it run in this context.
job_runs() { [ "$(eval_json '.jobs[$j] | runs($c)' --arg j "$1")" = true ]; }
job_skipped() { [ "$(eval_json '.jobs[$j] | runs($c)' --arg j "$1")" = false ]; }
skipped_steps() { eval_json '[.jobs[$j].steps[] | select(runs($c) | not) | .name // .id // .uses]' --arg j "$JOB"; }
enter_job() { # <label> <job>
  load_job "$2"
  check "$1: the job $2 runs" job_runs "$2"
}
load_job() { # <job>: its env, no steps yet, and in `needs` only the jobs that it names
  JOB="$1"
  CONTEXT_JSON="$(eval_json '. as $w | .jobs[$j] as $job
    | ($c | .steps = {} | .env = {}
       | .needs = ([$job.needs // empty] | flatten | map({key: ., value: $earlier[0][.]}) | from_entries)) as $c
    | ($c | .env = (($w.env // {}) | map_values(fill($c)))) as $c
    | $c | .env += (($job.env // {}) | map_values(fill($c)))' --arg j "$JOB" --slurpfile earlier "$RUN/done.json")"
}
leave_job() { # what the job's `outputs:` hand to the jobs that need it
  local outputs; outputs="$(eval_json '(.jobs[$j].outputs // {}) | map_values(fill($c))' --arg j "$JOB")"
  "$JQ" -c --arg j "$JOB" --argjson o "$outputs" '.[$j] = {outputs: $o}' "$RUN/done.json" > "$RUN/done.new"
  mv "$RUN/done.new" "$RUN/done.json"
}

# A step that cannot be prepared ends the test: it must not count as a step that failed as it should.
broken() { echo "FAIL  $(basename "$RUN"): cannot prepare the step '$1'" >&2; exit 1; }

# STEP_RESULT is `ok`, `failed` (with STEP_RC), `skipped` by the `if:`, or `bad outputs`; all but the first return 1.
run_step() { # <step name or id> of the current job; runs in $RUN/repo, output in $RUN/log and $RUN/logs
  local plan rc=0 outputs STEP_RUNS STEP_ID STEP_SHELL STEP_ENV STEP_SCRIPT
  : > "$RUN/output"; : > "$RUN/log"
  plan="$(eval_json '([.jobs[$j].steps[] | select(.name == $s or .id == $s)][0] // error("no step " + $s)) as $step
    | ($step | runs($c)) as $runs
    | {STEP_RUNS: $runs, STEP_ID: ($step.id // ""), STEP_SHELL: ($step.shell // "")}
      + if $runs then
          {STEP_ENV: ($c.env + (($step.env // {}) | map_values(fill($c))) | to_entries
             | map("export \(.key)=\(.value | @sh)") | join("\n")),
           STEP_SCRIPT: ($step.run | fill($c))}
        else {} end
    | to_entries[] | "\(.key)=\(.value | tostring | @sh)"' --arg j "$JOB" --arg s "$1" -r)" || broken "$1"
  eval "$plan"
  if [ "$STEP_RUNS" != true ]; then STEP_RESULT=skipped; echo "skipped by its if:" > "$RUN/log"; return 1; fi
  printf '%s\n' "$STEP_SCRIPT" > "$RUN/script.sh"
  {
    # A clean environment: nothing of this test or of the machine reaches the script.
    printf '%s\n' "$STEP_ENV"
    printf 'export PATH=%q\ncd %q\n' "$HERE/stubs:/usr/bin:/bin" "$RUN/repo"
    if [ "$STEP_SHELL" = bash ]; then
      printf 'exec %q --noprofile --norc -eo pipefail %q\n' "$BASH" "$RUN/script.sh"
    else
      printf 'exec %q -e %q\n' "$BASH" "$RUN/script.sh"
    fi
  } > "$RUN/start.sh"
  env -i HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" CALLS="$RUN/calls" STDIN_LOG="$RUN/stdin" GITHUB_OUTPUT="$RUN/output" \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_RUN_ID=4242 GITHUB_RUN_ATTEMPT=1 \
    ${RUNNER_ENV[@]+"${RUNNER_ENV[@]}"} "$BASH" --noprofile --norc "$RUN/start.sh" > "$RUN/log" 2>&1 || rc=$?
  cat "$RUN/log" >> "$RUN/logs"
  STEP_RC="$rc"
  if ! outputs="$(read_outputs "$RUN/output" 2>> "$RUN/log")"; then STEP_RESULT="bad outputs"; return 1; fi
  # Outputs of the step become values for the next ones.
  if [ -n "$STEP_ID" ]; then
    set_context ".steps[\"$STEP_ID\"]" "{\"outputs\":$outputs}"
  fi
  if [ "$rc" -ne 0 ]; then STEP_RESULT=failed; return 1; fi
  STEP_RESULT=ok
}
step_refused() { # <label> <step>: it ran and failed; a step that is skipped or cannot run proves nothing
  if run_step "$2"; then fail "$1: '$2' passed"
  elif [ "$STEP_RESULT" = failed ]; then ok "$1: refused"
  else fail "$1: '$2': $STEP_RESULT"; fi
}
step_ok() { # <label> <step>
  if run_step "$2"; then ok "$1: $2"; else fail "$1: $2: $STEP_RESULT"; sed 's/^/      | /' "$RUN/log"; fi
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
DEFAULT_BRANCH=main   # of the calling repository; the run is a push to it
prepare() { # <label> <workflow file> <inputs as JSON> <password>
  local given="$3"
  RUN="$WORK/$1"; RUNNER_ENV=()
  mkdir -p "$RUN/repo"; : > "$RUN/calls"; : > "$RUN/cwd"; : > "$RUN/stdin"; : > "$RUN/logs"; echo '{}' > "$RUN/done.json"
  [ -f "$WORK/$2.json" ] || "$YQ" -o=json '.' "$WF/$2" > "$WORK/$2.json"
  cp "$WORK/$2.json" "$RUN/workflow.json"
  CONTEXT_JSON="$("$JQ" -c --argjson given "$given" --arg secrets "$SECRETS" --arg password "$4" --arg default "$DEFAULT_BRANCH" '
    ((.on.workflow_call // .on.workflow_dispatch).inputs // {}) as $declared
    | (($given | keys) - ($declared | keys)) as $unknown
    | if $unknown != [] then error("inputs that the workflow does not declare: \($unknown)") else . end
    | {github: {event_name: "push", ref: "refs/heads/\($default)", event: {repository: {default_branch: $default}}, run_id: 4242, repository_owner: "example"}, vars: {}, needs: {}, steps: {}, env: {},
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
  enter_job "$1" build-and-publish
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
  enter_job "$1" deploy
  step_ok "$1" "$GUARD_STEP"
  step_ok "$1" "Update version in GitOps repo"
}

stop_after() { # <section>
  [ "${STOP_AFTER:-}" = "$1" ] || return 0
  echo "stopped after section $1: $failures check(s) failed"
  exit "$((failures > 0))"
}
echo "== 1b. the ref that deploys, compared exactly"
for b in $BUILDS; do
  prepare "guard-$b" "$b-build-and-deploy.yml" "$(app_inputs app ctx helm/app "" ci@example.com)" secret-1
  load_job deploy
  while read -r expected event ref default; do
    set_context .github "$("$JQ" -nc --arg e "$event" --arg r "$ref" --arg d "${default#-}" \
      '{event_name: $e, ref: $r, event: {repository: {default_branch: $d}}}')"
    label="$b: $event on $ref, default branch $default"
    if [ "$expected" = passes ]; then step_ok "$label" "$GUARD_STEP"
    else step_refused "$label" "$GUARD_STEP"; check "$label: the log says why" grep -q '^ERROR: ' "$RUN/log"; fi
  done <<< "$GUARDED"
done

stop_after 1

# --- 2. ordinary inputs -------------------------------------------------------------------------
echo "== 2. ordinary inputs"
[ -z "${CALLS_OUT:-}" ] || : > "$CALLS_OUT"
DEFAULT_BRANCH=trunk
VERSION=202601.02.4242+hash.01234567 IMAGE_TAG=202601.02.4242-hash.01234567
for b in $BUILDS; do
  CHART=helm/app CTX=backend/target/stage
  prepare "plain-$b" "$b-build-and-deploy.yml" "$(app_inputs app "$CTX" "$CHART" "" ci@example.com)" secret-1
  app_repo app "$CTX" "$CHART"
  build_and_deploy "$b" "$b"
  # The steps that are not run here, such as the checkouts, must not be skipped either.
  for JOB in build-and-publish deploy; do
    expected='[]'; [ "$b $JOB" != "fullstack build-and-publish" ] || expected='["Run E2E tests"]'
    check "$b: no other step of $JOB is skipped" [ "$(skipped_steps)" = "$expected" ]
  done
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
  load_job build-and-publish
  step_ok "$b, no tag" "Compute version and tags"
  step_refused "$b, no tag" "$HELM_STEP"
  check "$b, no tag: the log names the expected tag" grep -qE "^ERROR: .*$IMAGE_TAG" "$RUN/log"
  check "$b, no tag: no value of the chart is in the log" absent "$MARKER" "$RUN/log"
  check "$b, no tag: nothing is packaged or pushed" bash -c '! grep -qE "^helm (package|push)" "$1"' _ "$RUN/calls"

  # A helm command that fails, with values of the chart in its messages.
  for command in lint package push; do
    [ "$b $command" != "rust lint" ] || continue
    label="$b, helm $command fails"
    prepare "$command-fails-$b" "$b-build-and-deploy.yml" "$(app_inputs app "$CTX" "$CHART" "" ci@example.com)" secret-1
    RUNNER_ENV=("STUB_HELM_FAIL=$command")
    app_repo app "$CTX" "$CHART"
    load_job build-and-publish
    step_ok "$label" "Compute version and tags"
    step_refused "$label" "$HELM_STEP"
    check "$label: with helm's exit code" [ "$STEP_RC" = 7 ]
    check "$label: the log names command and exit code" grep -qE "^ERROR: helm $command failed with exit code 7" "$RUN/log"
    check "$label: the log says what to run locally" grep -qF "helm lint $CHART; helm package $CHART" "$RUN/log"
    check "$label: no value of the chart is in the log" absent "$MARKER" "$RUN/log"
    check "$label: it is the last helm command" [ "$(grep '^helm ' "$RUN/calls" | tail -n1 | cut -d' ' -f2)" = "$command" ]
  done
done

# ARM64 is off by default, on with the input.
for arm64 in "" false true; do
  prepare "arm64-$arm64" rust-build-and-deploy.yml "$(app_inputs app ctx helm/app "" ci@example.com \
    | "$JQ" -c --arg on "$arm64" 'if $on == "" then . else .build_arm64 = ($on == "true") end')" secret-1
  app_repo app ctx helm/app
  load_job build-and-publish
  for step in "Compute version and tags" "Determine build platforms" "Build and push (podman/docker)"; do
    step_ok "rust, build_arm64 '$arm64'" "$step"
  done
  platforms=linux/amd64; [ "$arm64" != true ] || platforms=linux/amd64,linux/arm64
  check "rust, build_arm64 '$arm64': built for $platforms" grep -qF -- "--platform $(quoted "$platforms") " "$RUN/calls"
done

# The real helm: a warning of `helm lint` quotes an object name that comes from a value, and exits with 0;
# an error of `helm package` quotes the name of a YAML anchor, as in an unquoted password with a leading *.
if real_helm="$(command -v helm)"; then
  for b in $BUILDS; do
    for value in "Name_$MARKER" "*$MARKER"; do
      label="$b, real helm, value ${value%"$MARKER"}..."
      prepare "real-helm-$b-${value%%[_v]*}" "$b-build-and-deploy.yml" "$(app_inputs app ctx helm/app "" ci@example.com)" secret-1
      RUNNER_ENV=("REAL_HELM=$real_helm")
      app_repo app ctx helm/app
      mkdir "$RUN/repo/helm/app/templates"
      printf 'image:\n  tag: "latest"\nname: %s\n' "$value" > "$RUN/repo/helm/app/values.yaml"
      printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: {{ .Values.name }}\n' > "$RUN/repo/helm/app/templates/cm.yaml"
      command=lint; [ "$value" = "Name_$MARKER" ] || command=package
      # Without this the check below would prove nothing.
      (cd "$RUN" && "$real_helm" "$command" repo/helm/app) > "$RUN/shown" 2>&1 || true
      check "$label: helm $command itself shows it" grep -qF -- "$MARKER" "$RUN/shown"
      load_job build-and-publish
      step_ok "$label" "Compute version and tags"
      if [ "$command" = lint ]; then step_ok "$label" "$HELM_STEP"; else step_refused "$label" "$HELM_STEP"; fi
      check "$label: no value of the chart is in the log" absent "$MARKER" "$RUN/log"
    done
  done
else
  echo "skip  the real helm: not installed"
fi
DEFAULT_BRANCH=main

# Without Nexus credentials the docker workflow passes no secret. bash before 4.4 (macOS) cannot expand an
# empty array under `set -u`; the runners have bash 5.
if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then
  SECRETS=HARBOR
  prepare no-nexus docker-build-and-deploy.yml "$(app_inputs app ctx helm/app "" ci@example.com)" secret-1
  SECRETS=HARBOR+NEXUS
  app_repo app ctx helm/app
  load_job build-and-publish
  step_ok "docker without Nexus" "Compute version and tags"
  step_ok "docker without Nexus" "Build and push (docker)"
  check "docker without Nexus: no build secret" absent --secret "$RUN/calls"
else
  echo "skip  docker without Nexus credentials: needs bash 5"
fi

stop_after 2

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

# A line break in a value that goes to GITHUB_OUTPUT: refused, and nothing is written.
line_breaks() { # <label> <workflow file> <job> <step> <inputs as JSON> <input>...
  local label="$1" file="$2" job="$3" step="$4" given="$5" input value what
  shift 5
  for input in "$@"; do
    for what in 'x\nversion=1' 'x\n' 'x\ry'; do
      printf -v value '%b.' "$what"; value="${value%.}"
      prepare "line-break" "$file" "$("$JQ" -c --arg i "$input" --arg v "$value" '.[$i] = $v' <<< "$given")" secret-1
      load_job "$job"
      step_refused "$label: $input $(quoted "$value")" "$step"
      check "$label: $input $(quoted "$value"): the log names the input" grep -qE "^ERROR: a line break in .*$input" "$RUN/log"
      check "$label: $input $(quoted "$value"): nothing is written" [ ! -s "$RUN/output" ]
    done
  done
}
for b in $BUILDS; do
  line_breaks "$b" "$b-build-and-deploy.yml" build-and-publish "Compute version and tags" \
    "$(app_inputs app ctx helm/app "" ci@example.com)" image_name image_tag harbor_registry base_domain
done
for f in build-runner-image build-teob-base-image; do
  line_breaks "$f" "$f.yml" build-and-push "Set Harbor registry URL" '{"environment":"prod","base_domain":"example.com"}' \
    harbor_registry base_domain
done

stop_after 3

# --- 4. inputs that are commands ----------------------------------------------------------------
echo "== 4. sbt commands"
prepare sbt fullstack-build-and-deploy.yml "$(app_inputs app ctx helm/app "" ci@example.com | "$JQ" -c \
  '.e2e_enabled = true | .sbt_build_command = $ARGS.positional[0] | .e2e_sbt_command = $ARGS.positional[1]' --args \
  'rm -rf /nonexistent/nexus*.example.com && sbt -Dharbor.env=prod "; test; Docker/stage" frontend Test/compile' 'sbt e2eTest')" secret-1
app_repo app ctx helm/app
enter_job fullstack build-and-publish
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
    enter_job "$label" build-and-push
    check "$label: no step is skipped" [ "$(skipped_steps)" = '[]' ]
    step_ok "$label" "Set Harbor registry URL"
    step_ok "$label" "Compute tags"
    step_ok "$label" "Show pushed tags"
    check "$label: the registry arrives unchanged" grep -qxF -- "Pushed to: ${host:-harbor.example.com}/library/$name" "$RUN/log"
  done
  prepare "${f%.yml}-no-domain" "$f" '{"environment":"prod","base_domain":""}' secret-1
  load_job build-and-push
  step_refused "${f%.yml}: an empty base domain" "Set Harbor registry URL"
done
# A run without inputs (a push, a schedule) goes on only where the variable names a runner.
for job in build-runner-image/build-and-push build-teob-base-image/build-and-push validate-runner/validate-runner \
  validate-runner/cleanup-stale-namespaces; do
  prepare "gate-${job//\//-}" "${job%/*}.yml" '{}' secret-1
  set_context .inputs "$("$JQ" -c '.inputs | map_values(null)' <<< "$CONTEXT_JSON")"
  check "$job: no inputs, no RUNNER_ENVIRONMENT: skipped" job_skipped "${job#*/}"
  set_context .vars '{"RUNNER_ENVIRONMENT":"prod"}'
  check "$job: no inputs, RUNNER_ENVIRONMENT set: runs" job_runs "${job#*/}"
  set_context .vars '{}'; set_context .inputs.environment '"prod"'
  check "$job: started with an environment: runs" job_runs "${job#*/}"
done

# The versions that the runner image must carry come from its Dockerfile. The script that runs in the
# container is taken from the recorded call and run here, with stand-ins that report versions.
prepare verify build-runner-image.yml '{"environment":"prod","base_domain":"example.com"}' secret-1
mkdir -p "$RUN/repo/images/github-runner" "$RUN/bin" "$RUN/tmp"
printf 'ARG ACTIONS_RUNNER_VERSION=9.1.2\nENV RUST_VERSION=9.8.7\n' > "$RUN/repo/images/github-runner/Dockerfile"
enter_job build-runner-image build-and-push
step_ok build-runner-image "Build and verify candidate"
check "build-runner-image: the expected versions are those of the Dockerfile" \
  grep -qF -- " -e RUNNER_VERSION=9.1.2 -e RUST_VERSION=9.8.7 " "$RUN/calls"
for tool in cargo protoc docker helm yq; do printf '#!/bin/sh\n' > "$RUN/bin/$tool"; done
printf '#!/bin/sh\necho "$IMAGE_RUNNER"\n' > "$RUN/bin/Runner.Listener"
printf '#!/bin/sh\ncase "$1" in --version) echo "rustc $IMAGE_RUST (x)" ;; *) printf "#!/bin/sh\\n" > "$3"; chmod +x "$3" ;; esac\n' > "$RUN/bin/rustc"
chmod +x "$RUN"/bin/*
image_accepted() ( # <runner version> <Rust version> of the image
  eval "set -- $1 $2 $(grep '^docker run ' "$RUN/calls")"   # quoted by the stand-in
  script="${!#}"; script="${script//\/tmp\//$RUN/tmp/}"; script="${script//\/runnertmp\/bin\//$RUN/bin/}"
  env -i PATH="$RUN/bin:/usr/bin:/bin" IMAGE_RUNNER="$1" IMAGE_RUST="$2" RUNNER_VERSION=9.1.2 RUST_VERSION=9.8.7 \
    "$BASH" -ec "$script" > "$RUN/log" 2>&1
)
image_refused() { ! image_accepted "$@"; }
check "build-runner-image: an image with these versions is accepted" image_accepted 9.1.2 9.8.7
check "build-runner-image: another Rust version is refused" image_refused 9.1.2 9.8.6
check "build-runner-image: another runner version is refused" image_refused 9.1.1 9.8.7
prepare nexus validate-runner.yml '{"environment":"prod"}' "$PASS"
# The runner's own environment holds these, not the workflow.
RUNNER_ENV=(NEXUS_URL=https://nexus.example.com NEXUS_USERNAME=ci "NEXUS_PASSWORD=$PASS")
enter_job validate-runner validate-runner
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
