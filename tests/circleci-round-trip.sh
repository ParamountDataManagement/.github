#!/usr/bin/env bash
# Focused executable tests for the shared CircleCI round-trip action.
set -euo pipefail

root_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
action_script="$root_dir/.github/actions/circleci-round-trip/round_trip.sh"
workflow_file="$root_dir/.github/workflows/circleci-round-trip.yml"
real_path=${PATH}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local haystack=$1
  local needle=$2
  [[ "$haystack" == *"$needle"* ]] || fail "expected output to contain: $needle"
}

# Composite-action input ids are hyphenated. A snake_case key here silently
# leaves the action input empty/defaulted even though actionlint accepts it.
for input in format triggered-by upstream-sha timeout-seconds poll-seconds empty-grace-seconds max-transient-failures; do
  grep -Fq "          ${input}:" "$workflow_file" || fail "workflow does not pass action input ${input}"
done
# The loop above only proves the KEY exists under `with:`. Hard-coding
# `format: excel` there satisfies it while every caller silently gets an Excel
# round-trip whatever it asked for -- the one hop no other assertion covers.
# shellcheck disable=SC2016  # ${{ }} is GitHub Actions syntax to match literally
grep -Fq 'format: ${{ inputs.format }}' "$workflow_file" \
  || fail "workflow does not forward its format input to the action"
grep -Fq "CIRCLECI_API_TOKEN: \${{ secrets.CIRCLECI_API_TOKEN }}" "$workflow_file" \
  || fail "workflow does not use the canonical CIRCLECI_API_TOKEN secret"
action_ref=$(sed -nE 's/^        uses: ParamountDataManagement\/\.github\/\.github\/actions\/circleci-round-trip@(.+)$/\1/p' "$workflow_file")
[[ "$action_ref" =~ ^[0-9a-f]{40}$ ]] \
  || fail "central workflow must use an immutable reachable commit SHA: $action_ref"
if ! git -C "$root_dir" cat-file -e "$action_ref^{commit}" 2>/dev/null; then
  fail "central workflow action pin is not a reachable commit: $action_ref"
fi
for action_file in .github/actions/circleci-round-trip/action.yml .github/actions/circleci-round-trip/round_trip.sh; do
  git -C "$root_dir" cat-file -e "$action_ref:$action_file" 2>/dev/null \
    || fail "pinned commit $action_ref does not contain $action_file"
  # A release-pin PR intentionally changes the workflow/action contract while
  # still pointing at the previous reachable release. Enforce byte equality on
  # the post-merge push to main, where the pin must match the shipped files.
  if [[ "${GITHUB_EVENT_NAME:-}" == "push" && "${GITHUB_REF:-}" == "refs/heads/main" ]]; then
    git -C "$root_dir" show "$action_ref:$action_file" | diff -u - "$root_dir/$action_file" \
      || fail "working tree $action_file differs from pinned commit $action_ref"
  fi
done
# Reachable and containing the files is not enough: the PREVIOUS release is both,
# and pinning it would leave every caller's `format` input unread by an action
# that does not declare it. Bind the pin to the capability the workflow requires.
# Here-strings, never `git show | grep -q`: under pipefail grep -q exiting at its
# first match SIGPIPEs the writer and reports the match as absent (CU-86bc9nnzd).
pinned_action_yaml=$(git -C "$root_dir" show "$action_ref:.github/actions/circleci-round-trip/action.yml")
pinned_round_trip=$(git -C "$root_dir" show "$action_ref:.github/actions/circleci-round-trip/round_trip.sh")
grep -Eq '^  format:' <<<"$pinned_action_yaml" \
  || fail "the pinned action release does not declare the format input: $action_ref"
grep -Fq 'CIRCLECI_ROUND_TRIP_FORMAT' <<<"$pinned_round_trip" \
  || fail "the pinned action release does not read CIRCLECI_ROUND_TRIP_FORMAT: $action_ref"
# The same binding for the outputs release (#11). Without it, reverting the pin
# to the `format` release leaves every assertion below green while the action
# declares none of the outputs the workflow maps -- the caller then reads an
# empty job-number on every run and cannot tell that from "nothing to fetch",
# which is the exact failure this release exists to end (PR #12 review).
for pinned_output in job-number workflow-id pipeline-id exit-code failure-code; do
  grep -Eq "^  ${pinned_output}:" <<<"$pinned_action_yaml" \
    || fail "the pinned action release does not declare the ${pinned_output} output: $action_ref"
  # Declared but unmapped is the same outage with a friendlier diff.
  grep -Fq "value: \${{ steps.round-trip.outputs.${pinned_output} }}" <<<"$pinned_action_yaml" \
    || fail "the pinned action release does not map ${pinned_output} from its step: $action_ref"
  # ...and the script has to be the release that WRITES them, not merely one
  # whose action.yml mentions them.
  grep -Fq "emit_output ${pinned_output} " <<<"$pinned_round_trip" \
    || fail "the pinned action release never writes ${pinned_output}: $action_ref"
done

# The same binding for the runner-unavailable release (#21): reverting the pin
# to #11 leaves every case below green against the working tree while callers
# go back to reading a dead runner as "timed out".
grep -Fq 'CircleCI runner unavailable' <<<"$pinned_round_trip" \
  || fail "the pinned action release does not report a never-started job as runner unavailable: $action_ref"

grep -Fq "post-merge commit on" "$root_dir/.github/CIRCLECI-ROUND-TRIP-RELEASE.md" \
  || fail "release contract does not require callers to use the post-merge main commit"

# The composite action is the only path a real caller takes, and every case
# below invokes round_trip.sh directly with env vars -- so deleting an `env:`
# mapping in action.yml would leave all of them green while the action silently
# stopped forwarding that input. Bind the two together: every variable the
# script REQUIRES must be mapped from an action input, and `format` by name,
# because it is the one that selects which round-trip runs.
action_yaml="$root_dir/.github/actions/circleci-round-trip/action.yml"
required_vars=$(sed -nE 's/^: "\$\{(CIRCLECI_[A-Z_]+):\?.*$/\1/p' "$action_script")
[[ -n "$required_vars" ]] || fail "round_trip.sh declares no required CIRCLECI_* variables"
while read -r required_var; do
  [[ -n "$required_var" ]] || continue
  # CIRCLECI_API_TOKEN comes from the reusable workflow's secrets block, not an input.
  [[ "$required_var" == CIRCLECI_API_TOKEN ]] && continue
  grep -Eq "^ +${required_var}: \\\$\{\{ inputs" "$action_yaml" \
    || fail "action.yml does not map ${required_var} from an action input"
done <<<"$required_vars"
# shellcheck disable=SC2016  # ${{ }} is GitHub Actions syntax to match literally, not shell expansion
grep -Fq 'CIRCLECI_ROUND_TRIP_FORMAT: ${{ inputs.format }}' "$action_yaml" \
  || fail "action.yml does not forward the format input to CIRCLECI_ROUND_TRIP_FORMAT"
grep -Eq '^  format:' "$action_yaml" \
  || fail "action.yml declares no format input"
grep -Eq '^    required: true' <<<"$(sed -n '/^  format:/,/^  [a-z]/p' "$action_yaml")" \
  || fail "the format input must be required: a default would silently pick a round-trip"

# The same contract one level up. Callers reach the action through the reusable
# workflow, so a `default:` there would let a caller omit `format` and silently
# get someone else's round-trip -- and the action.yml check above cannot see it.
# awk, not a sed range: the range's end address only matched another 6-space key,
# so if `format` ever became the LAST input the block ran to EOF and swallowed
# the secrets section -- whose CIRCLECI_API_TOKEN carries `required: true` at the
# same indent, satisfying the assertion below by accident. This stops at the
# first line indented six spaces or less, which `    secrets:` and `  round-trip:`
# both are.
workflow_format_block=$(awk '
  /^      format:/ { inblock = 1; print; next }
  inblock && /^ {0,6}[^ ]/ { exit }
  inblock { print }
' "$workflow_file")
[[ -n "$workflow_format_block" ]] || fail "the reusable workflow declares no format input"
grep -Eq '^        required: true' <<<"$workflow_format_block" \
  || fail "the reusable workflow's format input must be required: true"
if grep -Eq '^        default:' <<<"$workflow_format_block"; then
  fail "the reusable workflow's format input must have no default: one would pick a round-trip for a caller that did not say"
fi

make_curl_stub() {
  local dir=$1
  cat >"$dir/curl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

post=false
for arg in "$@"; do
  if [[ "$arg" == "POST" ]]; then
    post=true
  fi
done

if [[ "$post" == true ]]; then
  printf '%s\n' "$*" >>"$CURL_ARGS"
  cat "$CURL_POST_RESPONSE"
  exit "${CURL_POST_STATUS:-0}"
fi

# The job lookup is a GET like the polls are, but it must not consume a poll
# slot: doing so would shift every poll-N fixture by one as soon as a case gave
# its workflow an id, and the shift would look like a polling bug.
# The job DETAIL (project/<slug>/job/<n>) answers the runner-unavailable
# message's resource class. Like the job list, it must not consume a poll slot.
for arg in "$@"; do
  if [[ "$arg" == */project/*/job/[0-9]* ]]; then
    printf '%s\n' "$*" >>"$CURL_ARGS"
    if [[ -f "${CURL_JOB_DETAIL_RESPONSE:-/nonexistent}" ]]; then
      cat "${CURL_JOB_DETAIL_RESPONSE}"
    fi
    exit 0
  fi
done

for arg in "$@"; do
  if [[ "$arg" == */job ]]; then
    printf '%s\n' "$*" >>"$CURL_ARGS"
    # An explicit existence check rather than a suppressed `cat` failure: a
    # swallowed exit status is the thing this repo's own review rejects, and a
    # missing fixture here should be visible rather than absorbed.
    if [[ -f "${CURL_JOB_RESPONSE:-/nonexistent}" ]]; then
      cat "${CURL_JOB_RESPONSE}"
    fi
    if [[ -s "${CURL_JOB_STATUS:-/nonexistent}" ]]; then
      exit "$(<"$CURL_JOB_STATUS")"
    fi
    exit 0
  fi
done

count_file="$CURL_POLL_DIR/count"
count=0
if [[ -f "$count_file" ]]; then
  count=$(<"$count_file")
fi
count=$((count + 1))
printf '%s\n' "$count" >"$count_file"
printf '%s\n' "$*" >>"$CURL_ARGS"

response="$CURL_POLL_DIR/poll-${count}.json"
if [[ ! -f "$response" ]]; then
  response="$CURL_POLL_DIR/poll-last.json"
fi
if [[ -f "$response" ]]; then
  cat "$response"
fi
status_file="$CURL_POLL_DIR/poll-${count}.status"
if [[ -f "$status_file" ]]; then
  exit "$(<"$status_file")"
fi
exit "${CURL_POLL_STATUS:-0}"
STUB
  chmod +x "$dir/curl"
}

new_case() {
  case_dir=$(mktemp -d)
  mkdir -p "$case_dir/polls"
  : >"$case_dir/args"
  make_curl_stub "$case_dir"
  export CURL_ARGS="$case_dir/args"
  export CURL_POST_RESPONSE="$case_dir/post.json"
  export CURL_POLL_DIR="$case_dir/polls"
  export CURL_JOB_RESPONSE="$case_dir/job.json"
  export CURL_JOB_STATUS="$case_dir/job.status"
  export CURL_JOB_DETAIL_RESPONSE="$case_dir/job-detail.json"
  # Every case gets one, so a case that forgets to look at it still proves the
  # writes are harmless where GITHUB_OUTPUT exists.
  export GITHUB_OUTPUT="$case_dir/github_output"
  : >"$GITHUB_OUTPUT"
  export PATH="$case_dir:$real_path"
}

# The last value wins, matching how GitHub Actions reads the file.
output_value() {
  sed -nE "s/^$1=(.*)$/\\1/p" "$case_dir/github_output" | tail -1
}

run_action_values() {
  local timeout=$1 poll=$2 grace=$3 transient_limit=$4 format=${5:-excel}
  local output status
  set +e
  output=$(
    CIRCLECI_API_BASE=https://circle.example/api/v2 \
      CIRCLECI_API_TOKEN=stub-token \
      CIRCLECI_PROJECT=gh/ParamountDataManagement/import-pipeline-tests \
      CIRCLECI_BRANCH=main \
      CIRCLECI_TRIGGERED_BY=pdmgolambda \
      CIRCLECI_ROUND_TRIP_FORMAT="$format" \
      CIRCLECI_UPSTREAM_SHA=deadbeef \
      CIRCLECI_TIMEOUT_SECONDS="$timeout" \
      CIRCLECI_POLL_SECONDS="$poll" \
      CIRCLECI_EMPTY_GRACE_SECONDS="$grace" \
      CIRCLECI_MAX_TRANSIENT_FAILURES="$transient_limit" \
      GITHUB_OUTPUT="$GITHUB_OUTPUT" \
      "$action_script" 2>&1
  )
  status=$?
  set -e
  printf '%s\n' "$status" >"$case_dir/status"
  printf '%s\n' "$output" >"$case_dir/output"
}

run_action() {
  run_action_values 5 0 0 2
}

# A passing run must send the canonical selector and attribution fields, then
# poll the pipeline returned by the POST until excel-round-trip succeeds.
new_case
printf '%s\n' '{"id":"pipeline-123"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success"}]}' >"$CURL_POLL_DIR/poll-1.json"
run_action
[[ $(<"$case_dir/status") == 0 ]] || fail "success case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "excel-round-trip: success"
request=$(head -1 "$CURL_ARGS")
assert_contains "$request" "/project/gh/ParamountDataManagement/import-pipeline-tests/pipeline"
assert_contains "$request" '"run-excel-round-trip":true'
assert_contains "$request" '"triggered_by":"pdmgolambda"'
assert_contains "$request" '"upstream_sha":"deadbeef"'
assert_contains "$(tail -1 "$CURL_ARGS")" "/pipeline/pipeline-123/workflow"

# A failed POST is reported as a trigger failure and never starts polling.
new_case
printf '%s\n' '{"message":"denied"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '1' >"$case_dir/post.status"
# The curl stub reads this status through CURL_POST_STATUS.
export CURL_POST_STATUS=1
run_action
unset CURL_POST_STATUS
[[ $(<"$case_dir/status") == 1 ]] || fail "POST failure exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "CircleCI round-trip not triggered"
[[ ! -f "$CURL_POLL_DIR/count" ]] || fail "POST failure unexpectedly polled workflows"

# A successful POST without a usable pipeline id is not verifiable.
new_case
printf '%s\n' '{}' >"$CURL_POST_RESPONSE"
run_action
[[ $(<"$case_dir/status") == 2 ]] || fail "missing pipeline id exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "returned no pipeline id"

# An unreadable workflow response is transient. The action must retry it and
# still report the target workflow result once CircleCI returns valid JSON.
new_case
printf '%s\n' '{"id":"pipeline-unreadable"}' >"$CURL_POST_RESPONSE"
printf '%s\n' 'not-json' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success"}]}' >"$CURL_POLL_DIR/poll-2.json"
run_action
[[ $(<"$case_dir/status") == 0 ]] || fail "unreadable response case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "CircleCI returned invalid JSON"
assert_contains "$(<"$case_dir/output")" "excel-round-trip: success"
[[ $(<"$CURL_POLL_DIR/count") == 2 ]] || fail "unreadable response was not retried"

# Consecutive curl failures must reach the explicit unverified failure path,
# rather than being mistaken for a failed CircleCI workflow.
new_case
printf '%s\n' '{"id":"pipeline-transient-failures"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '1' >"$CURL_POLL_DIR/poll-1.status"
printf '%s\n' '1' >"$CURL_POLL_DIR/poll-2.status"
run_action
[[ $(<"$case_dir/status") == 5 ]] || fail "consecutive curl failures exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "CircleCI round-trip unverified"
assert_contains "$(<"$case_dir/output")" "Too many consecutive CircleCI API failures"
[[ $(<"$CURL_POLL_DIR/count") == 2 ]] || fail "consecutive curl failures did not reach the configured limit"

# A failed target workflow must fail the calling job, rather than treating a
# successful POST as a sufficient result.
new_case
printf '%s\n' '{"id":"pipeline-failed"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"failed"}]}' >"$CURL_POLL_DIR/poll-1.json"
run_action
[[ $(<"$case_dir/status") == 1 ]] || fail "failed workflow exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "CircleCI round-trip failed"

# queued and failing are pending states. Dynamic-config setup work may be
# visible before the selected workflow, so neither state may fail the job.
new_case
printf '%s\n' '{"id":"pipeline-pending"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"setup","status":"failing"},{"name":"excel-round-trip","status":"failing"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"setup","status":"success"},{"name":"excel-round-trip","status":"queued"}]}' >"$CURL_POLL_DIR/poll-2.json"
printf '%s\n' '{"items":[{"name":"setup","status":"success"},{"name":"excel-round-trip","status":"success"}]}' >"$CURL_POLL_DIR/poll-3.json"
run_action
[[ $(<"$case_dir/status") == 0 ]] || fail "pending workflow states exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "excel-round-trip: success"

# All workflow pages must be read before making a target/mis-selection
# decision. The target is intentionally only on the second page.
new_case
printf '%s\n' '{"id":"pipeline-paginated"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"setup","status":"success"}],"next_page_token":"page-two"}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success"}]}' >"$CURL_POLL_DIR/poll-2.json"
run_action
[[ $(<"$case_dir/status") == 0 ]] || fail "paginated workflow exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "excel-round-trip: success"
assert_contains "$(tail -1 "$CURL_ARGS")" "page-token=page-two"

# A pipeline containing only other completed workflows is a mis-selection, not
# a pass and not a timeout.
new_case
printf '%s\n' '{"id":"pipeline-absent"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"lint","status":"success"}]}' >"$CURL_POLL_DIR/poll-1.json"
run_action
[[ $(<"$case_dir/status") == 3 ]] || fail "absent workflow exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "round-trip did not run"

# No workflows at all must fail only after the configured empty grace period.
new_case
printf '%s\n' '{"id":"pipeline-empty-timeout"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[]}' >"$CURL_POLL_DIR/poll-1.json"
run_action
[[ $(<"$case_dir/status") == 3 ]] || fail "empty grace timeout exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "No CircleCI workflows were created"

# A dynamic-config response with no workflows gets its configured grace
# period. The target appears on the next poll instead of being misclassified.
# The grace is 5s, not 1s: with a 1s grace the case failed whenever the first
# poll happened to cross a wall-clock second boundary.
new_case
printf '%s\n' '{"id":"pipeline-grace"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success"}]}' >"$CURL_POLL_DIR/poll-2.json"
run_action_values 5 0 5 2
[[ $(<"$case_dir/status") == 0 ]] || fail "empty grace case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "excel-round-trip: success"

# A running target must hit the explicit timeout path rather than being
# mistaken for a CircleCI failure.
new_case
printf '%s\n' '{"id":"pipeline-timeout"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"running"}]}' >"$CURL_POLL_DIR/poll-last.json"
run_action_values 0 0 120 2
[[ $(<"$case_dir/status") == 4 ]] || fail "timeout case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "round-trip timed out"

# A job no runner ever started (no started_at) is not a slow test: it exits 6
# and names the resource class, so a hung self-hosted runner is never read as
# a red suite (2026-11-29/30, pdm/qa-test-accounts hung ~31h).
new_case
printf '%s\n' '{"id":"pipeline-queued"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"id":"wf-queued","name":"excel-round-trip","status":"running"}]}' >"$CURL_POLL_DIR/poll-last.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","job_number":385,"status":"queued","started_at":null}]}' >"$CURL_JOB_RESPONSE"
printf '%s\n' '{"executor":{"resource_class":"pdm/qa-test-accounts","type":"runner"}}' >"$CURL_JOB_DETAIL_RESPONSE"
run_action_values 0 0 120 2
[[ $(<"$case_dir/status") == 6 ]] || fail "never-started case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "CircleCI runner unavailable"
assert_contains "$(<"$case_dir/output")" "job 385 was still queued"
assert_contains "$(<"$case_dir/output")" "resource class pdm/qa-test-accounts"
[[ $(output_value failure-code) == 6 ]] || fail "never-started case did not re-raise 6"
[[ $(output_value job-number) == 385 ]] || fail "never-started case lost its job number"

# A job that STARTED and is still running at the deadline keeps the ordinary
# timeout verdict: only a job no runner touched is a runner problem.
new_case
printf '%s\n' '{"id":"pipeline-started"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"id":"wf-started","name":"excel-round-trip","status":"running"}]}' >"$CURL_POLL_DIR/poll-last.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","job_number":386,"status":"running","started_at":"2026-11-30T19:29:13Z"}]}' >"$CURL_JOB_RESPONSE"
run_action_values 0 0 120 2
[[ $(<"$case_dir/status") == 4 ]] || fail "started-but-slow case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "round-trip timed out"

# A job lookup that FAILS at the deadline must not invent a runner verdict.
new_case
printf '%s\n' '{"id":"pipeline-lookup-fail"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"id":"wf-lookup","name":"excel-round-trip","status":"running"}]}' >"$CURL_POLL_DIR/poll-last.json"
printf '%s\n' '22' >"$CURL_JOB_STATUS"
run_action_values 0 0 120 2
[[ $(<"$case_dir/status") == 4 ]] || fail "failed-lookup case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "round-trip timed out"
assert_contains "$(<"$case_dir/output")" "could not be read to tell whether a runner ever started it"

# A job list that ARRIVES but is not JSON is just as unknown as one that never
# arrived: the same exit 4 and the same "could not be read" message.
new_case
printf '%s\n' '{"id":"pipeline-bad-json"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"id":"wf-bad-json","name":"excel-round-trip","status":"running"}]}' >"$CURL_POLL_DIR/poll-last.json"
printf '%s\n' 'not json' >"$CURL_JOB_RESPONSE"
run_action_values 0 0 120 2
[[ $(<"$case_dir/status") == 4 ]] || fail "unreadable-job-list case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "could not be read to tell whether a runner ever started it"

# Both deadline probes stay inside the reusable workflow's 60s teardown margin
# together with the EXIT trap's 30s lookup.
grep -Fq 'deadline_probe_max_time=10' "$action_script" \
  || fail "the deadline probes must share a 20s budget so the 60s teardown margin holds"
# shellcheck disable=SC2016  # the literal variable reference is what is matched
[[ $(grep -c -- '--max-time "$deadline_probe_max_time"' "$action_script") == 2 ]] \
  || fail "both deadline probes must use the shared deadline_probe_max_time"

# A never-started job whose DETAIL lookup yields no resource class still exits
# 6; the message only loses its "(resource class ...)" suffix.
new_case
printf '%s\n' '{"id":"pipeline-no-class"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"id":"wf-no-class","name":"excel-round-trip","status":"running"}]}' >"$CURL_POLL_DIR/poll-last.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","job_number":387,"status":"queued","started_at":null}]}' >"$CURL_JOB_RESPONSE"
run_action_values 0 0 120 2
[[ $(<"$case_dir/status") == 6 ]] || fail "no-resource-class case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "job 387 was still queued after 0s and no runner ever started it. This is not a test result"
if [[ "$(<"$case_dir/output")" == *"(resource class"* ]]; then
  fail "no-resource-class case invented a resource class"
fi

# The reusable workflow's documented cap is enforced before triggering
# CircleCI, so the GitHub job timeout cannot silently truncate the input.
new_case
printf '%s\n' '{"id":"pipeline-over-cap"}' >"$CURL_POST_RESPONSE"
set +e
cap_output=$(
  CIRCLECI_API_TOKEN=stub-token \
    CIRCLECI_PROJECT=project \
    CIRCLECI_BRANCH=main \
    CIRCLECI_TRIGGERED_BY=test \
    CIRCLECI_ROUND_TRIP_FORMAT=excel \
    CIRCLECI_TIMEOUT_SECONDS=1141 \
    CIRCLECI_MAX_TIMEOUT_SECONDS=1140 \
    CIRCLECI_POLL_SECONDS=0 \
    CIRCLECI_EMPTY_GRACE_SECONDS=0 \
    CIRCLECI_MAX_TRANSIENT_FAILURES=2 \
    "$action_script" 2>&1
)
cap_status=$?
set -e
[[ "$cap_status" == 2 ]] || fail "timeout cap exited $cap_status: $cap_output"
assert_contains "$cap_output" "exceeds the reusable workflow timeout cap"
[[ ! -f "$CURL_POLL_DIR/count" ]] || fail "timeout cap reached curl"

# Numeric inputs are validated before POST or arithmetic; shell expressions
# must be rejected as input, not evaluated.
for numeric_var in timeout poll grace transient; do
  new_case
  printf '%s\n' '{"id":"pipeline-numeric"}' >"$CURL_POST_RESPONSE"
  set +e
  numeric_output=$(
    CIRCLECI_API_TOKEN=stub-token \
      CIRCLECI_PROJECT=project \
      CIRCLECI_BRANCH=main \
      CIRCLECI_TRIGGERED_BY=test \
      CIRCLECI_ROUND_TRIP_FORMAT=excel \
      CIRCLECI_TIMEOUT_SECONDS=$([[ "$numeric_var" == timeout ]] && printf '1+1' || printf '5') \
      CIRCLECI_POLL_SECONDS=$([[ "$numeric_var" == poll ]] && printf '1+1' || printf '0') \
      CIRCLECI_EMPTY_GRACE_SECONDS=$([[ "$numeric_var" == grace ]] && printf '1+1' || printf '0') \
      CIRCLECI_MAX_TRANSIENT_FAILURES=$([[ "$numeric_var" == transient ]] && printf '1+1' || printf '2') \
      "$action_script" 2>&1
  )
  numeric_status=$?
  set -e
  [[ "$numeric_status" == 2 ]] || fail "$numeric_var numeric input exited $numeric_status: $numeric_output"
  assert_contains "$numeric_output" "Invalid CircleCI input"
  [[ ! -f "$CURL_POLL_DIR/count" ]] || fail "$numeric_var numeric input reached curl"
done

# A scheduled caller may omit the upstream SHA. The payload remains valid and
# does not include a misleading empty attribution value.
new_case
printf '%s\n' '{"id":"pipeline-nightly"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success"}]}' >"$CURL_POLL_DIR/poll-1.json"
set +e
missing_sha_output=$(
  CIRCLECI_API_TOKEN=stub-token \
    CIRCLECI_PROJECT=project \
    CIRCLECI_BRANCH=development \
    CIRCLECI_TRIGGERED_BY=scheduled-nightly \
    CIRCLECI_ROUND_TRIP_FORMAT=excel \
    CIRCLECI_TIMEOUT_SECONDS=5 \
    CIRCLECI_POLL_SECONDS=0 \
    CIRCLECI_EMPTY_GRACE_SECONDS=0 \
    CIRCLECI_MAX_TRANSIENT_FAILURES=2 \
    PATH="$PATH" \
    "$action_script" 2>&1
)
missing_sha_status=$?
set -e
[[ $missing_sha_status == 0 ]] || fail "scheduled caller without upstream SHA exited $missing_sha_status: $missing_sha_output"
request=$(head -1 "$CURL_ARGS")
if [[ "$request" == *'"upstream_sha"'* ]]; then
  fail "scheduled caller sent an empty upstream_sha attribution"
fi

# The format selects BOTH the pipeline parameter and the awaited workflow, so an
# aces caller sends only run-aces-round-trip and waits on aces-round-trip.
new_case
printf '%s\n' '{"id":"pipeline-aces"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"aces-round-trip","status":"success"}]}' >"$CURL_POLL_DIR/poll-1.json"
run_action_values 5 0 0 2 aces
[[ $(<"$case_dir/status") == 0 ]] || fail "aces case exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "aces-round-trip: success"
request=$(head -1 "$CURL_ARGS")
assert_contains "$request" '"run-aces-round-trip":true'
if [[ "$request" == *'run-excel-round-trip'* ]]; then
  fail "aces caller also selected the excel round-trip"
fi

# An aces request whose pipeline only ran excel-round-trip is a mis-selection:
# another format's success must never satisfy it.
new_case
printf '%s\n' '{"id":"pipeline-aces-misselected"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success"}]}' >"$CURL_POLL_DIR/poll-1.json"
run_action_values 5 0 0 2 aces
[[ $(<"$case_dir/status") == 3 ]] || fail "aces mis-selection exited $(<"$case_dir/status")"
assert_contains "$(<"$case_dir/output")" "aces-round-trip was not visible"

# The format is required and shape-checked before CircleCI is contacted.
for bad_format in "" "Excel" "excel;true" "../aces"; do
  new_case
  printf '%s\n' '{"id":"pipeline-bad-format"}' >"$CURL_POST_RESPONSE"
  set +e
  format_output=$(
    CIRCLECI_API_TOKEN=stub-token \
      CIRCLECI_PROJECT=project \
      CIRCLECI_BRANCH=main \
      CIRCLECI_TRIGGERED_BY=test \
      CIRCLECI_ROUND_TRIP_FORMAT="$bad_format" \
      CIRCLECI_TIMEOUT_SECONDS=5 \
      CIRCLECI_POLL_SECONDS=0 \
      CIRCLECI_EMPTY_GRACE_SECONDS=0 \
      CIRCLECI_MAX_TRANSIENT_FAILURES=2 \
      "$action_script" 2>&1
  )
  format_status=$?
  set -e
  [[ "$format_status" != 0 ]] || fail "format '$bad_format' was accepted"
  assert_contains "$format_output" "CIRCLECI_ROUND_TRIP_FORMAT"
  [[ ! -s "$CURL_ARGS" ]] || fail "format '$bad_format' reached curl"
done

# ---------------------------------------------------------------------------
# Identity outputs.
#
# These exist so a caller can fetch the round-trip's artifacts, and the caller
# that needs them most is the one whose round-trip went RED — import-pipeline-
# tests' Lee Rocky hand-off, which filed nothing on a red night because it had
# no JUnit and so no failing test to name. Every case below therefore checks
# the outputs on a failing run as well as a passing one.
# ---------------------------------------------------------------------------

# A FAILED round-trip still reports where its results are. This is the case the
# whole feature is for; a success-only assertion would pass with the emit moved
# to the happy path, which is exactly the bug.
new_case
printf '%s\n' '{"id":"pipeline-red"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"failed","id":"wf-red"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","job_number":4242}]}' >"$CURL_JOB_RESPONSE"
run_action
[[ $(<"$case_dir/status") == 1 ]] || fail "red identity case exited $(<"$case_dir/status")"
[[ "$(output_value job-number)" == "4242" ]] \
  || fail "a failed round-trip did not report its job number: '$(output_value job-number)'"
[[ "$(output_value workflow-id)" == "wf-red" ]] \
  || fail "a failed round-trip did not report its workflow id"
[[ "$(output_value pipeline-id)" == "pipeline-red" ]] \
  || fail "a failed round-trip did not report its pipeline id"
[[ "$(output_value exit-code)" == "1" ]] \
  || fail "a failed round-trip reported exit-code '$(output_value exit-code)'"
# `failure-code` is what the reusable workflow re-raises. It carries the same
# code, and it exists so that re-raise needs no branch of its own.
[[ "$(output_value failure-code)" == "1" ]] \
  || fail "a failed round-trip reported failure-code '$(output_value failure-code)'"
assert_contains "$(grep -F '/job' "$CURL_ARGS")" "/workflow/wf-red/job"
# Where the results are is said in the run log, by the script rather than by a
# workflow step no harness here can run.
assert_contains "$(<"$case_dir/output")" "CircleCI job number: 4242 (workflow wf-red)"

# A passing round-trip reports the same identity, with exit-code 0.
new_case
printf '%s\n' '{"id":"pipeline-green"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success","id":"wf-green"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","job_number":7}]}' >"$CURL_JOB_RESPONSE"
run_action
[[ $(<"$case_dir/status") == 0 ]] || fail "green identity case exited $(<"$case_dir/status")"
[[ "$(output_value job-number)" == "7" ]] || fail "green run did not report its job number"
[[ "$(output_value exit-code)" == "0" ]] || fail "green run reported a non-zero exit-code"
assert_contains "$(<"$case_dir/output")" "CircleCI job number: 7 (workflow wf-green)"
# A green run must write NO failure-code. This is the whole guard behind the
# re-raise having no sanitizing branch: `exit "${FAILURE_CODE:-1}"` can only be
# handed a genuine failure code or nothing, never a zero to exit green on.
[[ -z "$(output_value failure-code)" ]] \
  || fail "a green round-trip wrote failure-code '$(output_value failure-code)', which the re-raise would exit with"

# A rerun leaves the superseded job in the list under the SAME name. The later
# entry is the one that produced this round-trip's artifacts, so the lookup must
# take the last name match, not the first.
new_case
printf '%s\n' '{"id":"pipeline-rerun"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success","id":"wf-rerun"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"excel-round-trip","job_number":900},{"name":"excel-round-trip","job_number":901}]}' >"$CURL_JOB_RESPONSE"
run_action
[[ "$(output_value job-number)" == "901" ]] \
  || fail "two jobs of the same name did not resolve to the later one: '$(output_value job-number)'"

# The job number is selected BY NAME. A workflow holding several jobs must not
# hand back whichever came first -- that would report another job's artifacts
# as this round-trip's.
new_case
printf '%s\n' '{"id":"pipeline-multi"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success","id":"wf-multi"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"setup","job_number":10},{"name":"excel-round-trip","job_number":11}]}' >"$CURL_JOB_RESPONSE"
run_action
[[ "$(output_value job-number)" == "11" ]] \
  || fail "job number was not selected by name: '$(output_value job-number)'"

# One job under a different name is unambiguous, so it is used.
new_case
printf '%s\n' '{"id":"pipeline-sole"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success","id":"wf-sole"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"something-else","job_number":55}]}' >"$CURL_JOB_RESPONSE"
run_action
[[ "$(output_value job-number)" == "55" ]] \
  || fail "the sole job was not used as the job number: '$(output_value job-number)'"

# SEVERAL jobs, none matching the name, is ambiguous. Empty, never a guess: an
# empty number makes a consumer skip the fetch, a wrong one makes it report
# some other job's results as this round-trip's.
new_case
printf '%s\n' '{"id":"pipeline-ambiguous"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success","id":"wf-amb"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' '{"items":[{"name":"a","job_number":1},{"name":"b","job_number":2}]}' >"$CURL_JOB_RESPONSE"
run_action
[[ $(<"$case_dir/status") == 0 ]] || fail "ambiguous jobs changed the verdict"
[[ -z "$(output_value job-number)" ]] \
  || fail "ambiguous jobs produced a guessed job number: '$(output_value job-number)'"
# Ambiguity is "nothing to say", and it must not be reported as "could not ask":
# the lookup succeeded here.
assert_contains "$(<"$case_dir/output")" "Workflow wf-amb ran but its job could not be identified"
if [[ "$(<"$case_dir/output")" == *"CircleCI job lookup failed"* ]]; then
  fail "legitimate ambiguity was reported as a lookup failure"
fi

# The lookup is best-effort and must never change the round-trip's verdict. A
# green round-trip whose job lookup 500s is still green.
#
# But it must not be SILENT about it either. A caller reading an empty job
# number needs to know whether the lookup failed or found nothing to report --
# both end in an empty number, and only the log can tell them apart.
new_case
printf '%s\n' '{"id":"pipeline-lookup-down"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success","id":"wf-down"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' 'curl: (22) The requested URL returned error: 500' >"$CURL_JOB_RESPONSE"
printf '%s\n' '1' >"$CURL_JOB_STATUS"
run_action
[[ $(<"$case_dir/status") == 0 ]] \
  || fail "a failed job lookup changed the verdict to $(<"$case_dir/status")"
[[ -z "$(output_value job-number)" ]] || fail "a failed job lookup invented a job number"
assert_contains "$(<"$case_dir/output")" "CircleCI job lookup failed"
# CircleCI's own words, not a generic message: an auth error, a 5xx and a
# timeout are different problems and the log must say which.
assert_contains "$(<"$case_dir/output")" "The requested URL returned error: 500"

# A lookup that answers 200 with something that is not JSON is a third case
# again, and is reported as unreadable rather than as a failed call.
new_case
printf '%s\n' '{"id":"pipeline-lookup-garbage"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[{"name":"excel-round-trip","status":"success","id":"wf-garbage"}]}' >"$CURL_POLL_DIR/poll-1.json"
printf '%s\n' 'not-json' >"$CURL_JOB_RESPONSE"
run_action
[[ $(<"$case_dir/status") == 0 ]] \
  || fail "an unreadable job list changed the verdict to $(<"$case_dir/status")"
[[ -z "$(output_value job-number)" ]] || fail "an unreadable job list invented a job number"
assert_contains "$(<"$case_dir/output")" "CircleCI job lookup unreadable"

# A workflow that never appeared has nothing to fetch, and must say so by
# emitting an empty number rather than calling the artifacts API at all.
new_case
printf '%s\n' '{"id":"pipeline-absent"}' >"$CURL_POST_RESPONSE"
printf '%s\n' '{"items":[]}' >"$CURL_POLL_DIR/poll-1.json"
run_action
[[ $(<"$case_dir/status") == 3 ]] || fail "absent workflow exited $(<"$case_dir/status")"
[[ -z "$(output_value job-number)" ]] || fail "absent workflow reported a job number"
[[ "$(output_value exit-code)" == "3" ]] \
  || fail "absent workflow reported exit-code '$(output_value exit-code)'"
[[ "$(output_value failure-code)" == "3" ]] \
  || fail "absent workflow reported failure-code '$(output_value failure-code)'"
# No workflow at all is the third branch of the log: not "its job could not be
# identified", which would send a reader looking for a job that never existed.
assert_contains "$(<"$case_dir/output")" "No CircleCI workflow was identified"
if [[ "$(<"$case_dir/output")" == *"ran but its job could not be identified"* ]]; then
  fail "a pipeline with no workflow claimed a workflow had run"
fi
if grep -Fq '/job' "$CURL_ARGS"; then
  fail "absent workflow still asked CircleCI for a job list"
fi

# An input-validation failure exits before any CircleCI call, and the trap must
# survive that: unbound pipeline_id/workflow_id would abort under `set -u` and
# turn a clean exit 2 into a confusing trap error.
new_case
set +e
(
  CIRCLECI_API_TOKEN=stub-token CIRCLECI_PROJECT=p CIRCLECI_BRANCH=main \
    CIRCLECI_TRIGGERED_BY=t CIRCLECI_ROUND_TRIP_FORMAT=excel \
    CIRCLECI_TIMEOUT_SECONDS=notanumber GITHUB_OUTPUT="$GITHUB_OUTPUT" \
    "$action_script"
) >"$case_dir/early.out" 2>&1
early_status=$?
set -e
[[ "$early_status" == 2 ]] || fail "early validation failure exited $early_status"
[[ "$(output_value exit-code)" == "2" ]] \
  || fail "early failure did not report exit-code 2: '$(output_value exit-code)'"
[[ "$(output_value failure-code)" == "2" ]] \
  || fail "early failure did not report failure-code 2: '$(output_value failure-code)'"
[[ -z "$(output_value job-number)" ]] || fail "early failure reported a job number"

# --- the contract one and two levels up -------------------------------------
#
# Every case above calls round_trip.sh directly, so none of them can see the
# action or the reusable workflow dropping the outputs on the floor.

for action_output in job-number workflow-id pipeline-id exit-code failure-code; do
  grep -Fq "  ${action_output}:" "$action_yaml" \
    || fail "action.yml declares no ${action_output} output"
  # shellcheck disable=SC2016  # ${{ }} is GitHub Actions syntax to match literally
  grep -Fq "value: \${{ steps.round-trip.outputs.${action_output} }}" "$action_yaml" \
    || fail "action.yml does not map ${action_output} from the round-trip step"
done
grep -Eq '^      id: round-trip$' "$action_yaml" \
  || fail "action.yml's step has no id, so its outputs cannot be mapped"

for wf_output in job-number workflow-id pipeline-id; do
  # shellcheck disable=SC2016  # ${{ }} is GitHub Actions syntax to match literally
  grep -Fq "value: \${{ jobs.round-trip.outputs.${wf_output} }}" "$workflow_file" \
    || fail "the reusable workflow does not export ${wf_output} to its callers"
  # shellcheck disable=SC2016  # ${{ }} is GitHub Actions syntax to match literally
  grep -Fq "${wf_output}: \${{ steps.round-trip.outputs.${wf_output} }}" "$workflow_file" \
    || fail "the reusable workflow's job does not carry ${wf_output} up from the step"
done

# The outputs are wanted on the red run, and a failing composite action does not
# reliably publish them. These two lines are what makes the red case work, and
# removing either leaves every direct-invocation case above green.
grep -Fq "continue-on-error: true" "$workflow_file" \
  || fail "the action step must not fail the job directly, or its outputs are lost on a red round-trip"
grep -Fq "if: steps.round-trip.outcome != 'success'" "$workflow_file" \
  || fail "the reusable workflow never re-raises the round-trip's failure"
# ...and the re-raise must use the action's own code, not a bare 1, or 1/3/4/5
# all arrive at the caller as the same failure.
# shellcheck disable=SC2016  # ${{ }} is GitHub Actions syntax to match literally
grep -Fq 'FAILURE_CODE: ${{ steps.round-trip.outputs.failure-code }}' "$workflow_file" \
  || fail "the re-raise does not read the action's failure code"
# It re-raises THAT code, and defaults to 1 rather than to nothing -- an empty
# expansion would make `exit` return the previous command's status, which here
# is the successful echo, and the job would go green on a red round-trip.
# shellcheck disable=SC2016  # a shell expansion to match literally, not expand
grep -Fq 'exit "${FAILURE_CODE:-1}"' "$workflow_file" \
  || fail "the re-raise does not exit with the failure code, defaulted to 1"
# The job-number branching belongs to round_trip.sh, where the cases above run
# it. A `run:` block here would be logic nothing in this repo can execute.
if grep -q 'JOB_NUMBER' "$workflow_file"; then
  fail "the reusable workflow reintroduced job-number branching that no test can reach"
fi

echo "PASS: CircleCI round-trip action tests"
