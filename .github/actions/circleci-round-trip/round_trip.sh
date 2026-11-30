#!/usr/bin/env bash
# Trigger a parameter-selected CircleCI pipeline and wait for its named workflow.
#
# CIRCLECI_ROUND_TRIP_FORMAT selects both names, so they cannot drift apart:
# the pipeline parameter run-<format>-round-trip and the workflow
# <format>-round-trip. Which formats exist is decided by the CircleCI project's
# own config, which declares those parameters; CircleCI rejects an undeclared
# one, so this script checks only that the value is a safe identifier.
set -euo pipefail

: "${CIRCLECI_API_TOKEN:?CIRCLECI_API_TOKEN must be provided by the caller}"
: "${CIRCLECI_PROJECT:?CIRCLECI_PROJECT must be provided by the caller}"
: "${CIRCLECI_BRANCH:?CIRCLECI_BRANCH must be provided by the caller}"
: "${CIRCLECI_TRIGGERED_BY:?CIRCLECI_TRIGGERED_BY must be provided by the caller}"
: "${CIRCLECI_ROUND_TRIP_FORMAT:?CIRCLECI_ROUND_TRIP_FORMAT must be provided by the caller}"
api_base="${CIRCLECI_API_BASE:-https://circleci.com/api/v2}"
timeout_s="${CIRCLECI_TIMEOUT_SECONDS:-900}"
poll_s="${CIRCLECI_POLL_SECONDS:-15}"
empty_grace_s="${CIRCLECI_EMPTY_GRACE_SECONDS:-120}"
max_transient="${CIRCLECI_MAX_TRANSIENT_FAILURES:-3}"
max_timeout_s="${CIRCLECI_MAX_TIMEOUT_SECONDS:-}"

# --- identity outputs -------------------------------------------------------
#
# Waiting for the round-trip was never the whole job. A caller that wants the
# JUnit, the diffs or the triage report has to ask CircleCI for them, and the
# CircleCI artifacts API is keyed on a JOB NUMBER. Nothing here said which job
# ran, so import-pipeline-tests' Lee Rocky hand-off could not fetch the results
# and filed no ticket on a red round-trip night — it had no failing test to
# name, and dispatch_leerocky.py refuses to open a bug it cannot substantiate.
#
# Emitted from an EXIT trap rather than at the end of the happy path, because
# the run whose job number is wanted is the RED one.
#
# Installed HERE, before input validation, rather than beside the names it
# reports. Every exit path must report its code — an exit 2 that emitted
# nothing would reach the reusable workflow's re-raise as a bare 1, and the
# distinction between `CircleCI rejected it` and `the caller passed nonsense`
# is exactly what that code carries.
pipeline_id=""
selected_workflow_id=""
workflow_name=""

emit_output() {
  [[ -n "${GITHUB_OUTPUT:-}" ]] || return 0
  printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
}

# The round-trip workflow holds exactly one job, named after the workflow. Ask
# by name and take the LAST match, not the first: a rerun leaves the superseded
# job in the same list under the same name, and its artifacts are not the ones
# this round-trip produced. The workflow selection further down takes `last` for
# exactly the same reason.
#
# Fall back to the sole job when there is exactly one, so a caller whose
# CircleCI config names its job differently still gets a number. Several jobs
# and no name match answers empty rather than guessing: an empty number is a
# consumer that skips the download and says so, a wrong one is a consumer that
# reports some other job's results as this round-trip's.
#
# A lookup that FAILED is not the same answer as a lookup that found nothing to
# report. Both end in an empty job number — the round-trip's verdict must never
# turn on this call — but a failure says so on stderr first, with CircleCI's own
# words, so the run log distinguishes `could not ask` from `nothing to say`.
lookup_job_number() {
  local workflow_id=$1 body number
  [[ -n "$workflow_id" ]] || return 0
  if ! body=$(curl --fail --silent --show-error --max-time 30 \
    -H "Circle-Token: ${CIRCLECI_API_TOKEN}" \
    "$api_base/workflow/$workflow_id/job" 2>&1); then
    echo "::warning title=CircleCI job lookup failed::Could not list the jobs of workflow ${workflow_id}: ${body}" >&2
    return 0
  fi
  if ! number=$(printf '%s' "$body" | jq -r --arg name "$workflow_name" '
    (.items // []) as $items
    | [$items[] | select(.name == $name) | .job_number | select(. != null)] as $named
    | ( if ($named | length) > 0 then ($named | last)
        elif ($items | length) == 1 then $items[0].job_number
        else null end )
    | if . == null then "" else tostring end
  ' 2>&1); then
    echo "::warning title=CircleCI job lookup unreadable::Could not read the job list of workflow ${workflow_id}: ${number}" >&2
    return 0
  fi
  printf '%s' "$number"
}

# Both deadline probes below run AFTER the deadline, and the EXIT trap's job
# lookup (30s) runs after them. The reusable workflow leaves 60s past the
# largest timeout for setup and teardown, so the two probes share 20s: 10s
# each, plus the trap's 30s, stays inside it.
deadline_probe_max_time=10

# The round-trip job's number when CircleCI holds it but no runner has ever
# started it (no started_at), as on 2026-11-29/30 when the pdm/qa-test-accounts
# runner's disk was full and every round-trip "timed out" in the queue.
#
# Three answers, and the caller acts on each:
#   - prints a job number, returns 0: that job never started;
#   - prints nothing, returns 0: the job started, or none can be identified;
#   - returns 1: the job list could not be read, so nothing is known.
never_started_job_number() {
  local workflow_id=$1 body
  [[ -n "$workflow_id" ]] || return 0
  if ! body=$(curl --fail --silent --show-error --max-time "$deadline_probe_max_time" \
    -H "Circle-Token: ${CIRCLECI_API_TOKEN}" \
    "$api_base/workflow/$workflow_id/job" 2>&1); then
    return 1
  fi
  printf '%s' "$body" | jq -r --arg name "$workflow_name" '
    [(.items // [])[] | select(.name == $name)] | last // {}
    | if (.job_number != null) and (.started_at == null) then (.job_number | tostring) else "" end
  ' 2>/dev/null
}

# The resource class a job is waiting on, for the runner-unavailable message.
# Best effort: an empty answer only shortens the message.
job_resource_class() {
  local job_number=$1 body
  if ! body=$(curl --fail --silent --show-error --max-time "$deadline_probe_max_time" \
    -H "Circle-Token: ${CIRCLECI_API_TOKEN}" \
    "$api_base/project/$CIRCLECI_PROJECT/job/$job_number" 2>/dev/null); then
    return 0
  fi
  printf '%s' "$body" | jq -r '.executor.resource_class // empty' 2>/dev/null || return 0
}

# Said HERE rather than in the reusable workflow's YAML, so that the existing
# test harness can assert on each branch — nothing in this repo runs a workflow
# `run:` block. A caller reading `job-number: ''` in its own log should not have
# to guess whether the action failed to report or there was nothing to report.
# Say which, once, where the reader already is.
report_job_location() {
  local job_number=$1 workflow_id=$2
  if [[ -n "$job_number" ]]; then
    echo "CircleCI job number: ${job_number} (workflow ${workflow_id})"
  elif [[ -n "$workflow_id" ]]; then
    echo "::warning title=No CircleCI job number::Workflow ${workflow_id} ran but its job could not be identified; callers will not be able to fetch its artifacts."
  else
    echo "::warning title=No CircleCI job number::No CircleCI workflow was identified, so there are no artifacts to fetch."
  fi
}

on_exit() {
  local code=$?
  local job_number
  job_number=$(lookup_job_number "$selected_workflow_id")
  emit_output exit-code "$code"
  # `failure-code` is written ONLY on a failure, and that is the whole point of
  # it. The reusable workflow re-raises with `exit "${FAILURE_CODE:-1}"` and no
  # sanitizing branch of its own, because a branch in a workflow `run:` block is
  # logic no test in this repo can reach. Writing the output conditionally moves
  # that decision here, where the tests do reach it: this output can never be
  # `0` and can never be a non-number, and an output that was lost or never
  # written arrives as an empty string, which defaults to 1.
  if (( code != 0 )); then
    emit_output failure-code "$code"
  fi
  emit_output pipeline-id "$pipeline_id"
  emit_output workflow-id "$selected_workflow_id"
  emit_output job-number "$job_number"
  report_job_location "$job_number" "$selected_workflow_id"
  # The trap must never change the script's verdict.
  return "$code"
}
trap on_exit EXIT
# ----------------------------------------------------------------------------

# Bash arithmetic treats untrusted strings as expressions. Validate and
# normalize every numeric input before using it in arithmetic or sleep.
parse_uint() {
  local name=$1 value=$2 normalized

  if [[ ! $value =~ ^[0-9]+$ ]]; then
    echo "::error title=Invalid CircleCI input::${name} must be a non-negative integer." >&2
    return 1
  fi
  normalized=$(printf '%s' "$value" | sed 's/^0*//')
  [[ -n "$normalized" ]] || normalized=0
  # Keep arithmetic within the portable signed 32-bit range used by the
  # reusable workflow's documented timeout cap.
  if (( ${#normalized} > 10 )) ||
    { (( ${#normalized} == 10 )) && (( 10#$normalized > 2147483647 )); }; then
    echo "::error title=Invalid CircleCI input::${name} is too large." >&2
    return 1
  fi
  printf '%s\n' "$((10#$normalized))"
}

if ! timeout_s=$(parse_uint CIRCLECI_TIMEOUT_SECONDS "$timeout_s") ||
  ! poll_s=$(parse_uint CIRCLECI_POLL_SECONDS "$poll_s") ||
  ! empty_grace_s=$(parse_uint CIRCLECI_EMPTY_GRACE_SECONDS "$empty_grace_s") ||
  ! max_transient=$(parse_uint CIRCLECI_MAX_TRANSIENT_FAILURES "$max_transient"); then
  exit 2
fi
if (( max_transient < 1 )); then
  echo "::error title=Invalid CircleCI input::CIRCLECI_MAX_TRANSIENT_FAILURES must be at least 1." >&2
  exit 2
fi
if [[ -n "$max_timeout_s" ]]; then
  if ! max_timeout_s=$(parse_uint CIRCLECI_MAX_TIMEOUT_SECONDS "$max_timeout_s"); then
    exit 2
  fi
  if (( timeout_s > max_timeout_s )); then
    echo "::error title=Invalid CircleCI input::CIRCLECI_TIMEOUT_SECONDS exceeds the reusable workflow timeout cap." >&2
    exit 2
  fi
fi

if [[ ! $CIRCLECI_ROUND_TRIP_FORMAT =~ ^[a-z][a-z0-9]*$ ]]; then
  echo "::error title=Invalid CircleCI input::CIRCLECI_ROUND_TRIP_FORMAT must be a lowercase identifier such as excel, aces or pies." >&2
  exit 2
fi
workflow_name="${CIRCLECI_ROUND_TRIP_FORMAT}-round-trip"
selector="run-${CIRCLECI_ROUND_TRIP_FORMAT}-round-trip"

payload=$(jq -cn \
  --arg selector "$selector" \
  --arg branch "$CIRCLECI_BRANCH" \
  --arg triggered_by "$CIRCLECI_TRIGGERED_BY" \
  --arg upstream_sha "${CIRCLECI_UPSTREAM_SHA:-}" \
  '{branch: $branch, parameters: ({($selector): true, triggered_by: $triggered_by} + (if $upstream_sha == "" then {} else {upstream_sha: $upstream_sha} end))}')

if ! response=$(curl --fail --silent --show-error --max-time 30 \
  -X POST \
  -H "Circle-Token: ${CIRCLECI_API_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "$payload" \
  "$api_base/project/$CIRCLECI_PROJECT/pipeline" 2>&1); then
  echo "::error title=CircleCI round-trip not triggered::CircleCI rejected the pipeline request." >&2
  exit 1
fi

if ! pipeline_id=$(printf '%s' "$response" | jq -er '
  if (.id? | type) == "string" and (.id | length) > 0 then .id
  else error("pipeline id must be a non-empty string")
  end
'); then
  echo "::error title=CircleCI round-trip not verifiable::CircleCI returned no pipeline id." >&2
  exit 2
fi

echo "Created CircleCI pipeline $pipeline_id"

started=$(date +%s)
deadline=$((started + timeout_s))
transient=0

while :; do
  # CircleCI paginates this endpoint. Aggregate every page before deciding
  # whether the selected workflow is absent or terminal.
  workflow_items='[]'
  next_page_token=''
  page_failed=false
  page_error_kind=unreadable
  while :; do
    workflow_url="$api_base/pipeline/$pipeline_id/workflow"
    if [[ -n "$next_page_token" ]]; then
      encoded_token=$(jq -nr --arg token "$next_page_token" '$token | @uri')
      workflow_url+="?page-token=${encoded_token}"
    fi

    if ! page=$(curl --fail --silent --show-error --max-time 30 \
      -H "Circle-Token: ${CIRCLECI_API_TOKEN}" \
      "$workflow_url" 2>&1); then
      page_failed=true
      page_error_kind=api
      break
    fi

    if ! page_items=$(printf '%s' "$page" | jq -er '
      if (.items? == null) then []
      elif (.items | type) == "array" then .items
      else error("items must be an array")
      end
    ' 2>/dev/null) ||
      ! page_token=$(printf '%s' "$page" | jq -r '
        if (.next_page_token? == null) then ""
        elif (.next_page_token | type) == "string" then .next_page_token
        else error("next_page_token must be a string")
        end
      ' 2>/dev/null) ||
      ! workflow_items=$(jq -cn --argjson all "$workflow_items" --argjson page "$page_items" '$all + $page'); then
      page_failed=true
      page_error_kind=json
      break
    fi

    next_page_token=$page_token
    [[ -n "$next_page_token" ]] || break
  done

  if [[ "$page_failed" == true ]]; then
    transient=$((transient + 1))
    if [[ "$page_error_kind" == api ]]; then
      echo "::warning title=CircleCI poll failed::CircleCI API call failed ($transient/$max_transient)"
    else
      echo "::warning title=CircleCI poll unreadable::CircleCI returned invalid JSON ($transient/$max_transient)"
    fi
    if (( transient >= max_transient )); then
      if [[ "$page_error_kind" == api ]]; then
        echo "::error title=CircleCI round-trip unverified::Too many consecutive CircleCI API failures." >&2
      else
        echo "::error title=CircleCI round-trip unverified::Too many consecutive unreadable CircleCI responses." >&2
      fi
      exit 5
    fi
    sleep "$poll_s"
    continue
  fi
  transient=0

  total=$(jq -er 'length' <<<"$workflow_items")
  # One jq pass for both, so the id can never belong to a different workflow
  # than the status that decided this iteration.
  selected=$(jq -c --arg name "$workflow_name" '[.[] | select(.name == $name)] | last // {}' <<<"$workflow_items")
  status=$(jq -r '.status // empty' <<<"$selected")
  selected_workflow_id=$(jq -r '.id // empty' <<<"$selected")

  case "$status" in
    success)
      echo "${workflow_name}: success"
      exit 0
      ;;
    queued|running|on_hold|failing|"")
      # These states, including CircleCI's transient `failing` state, remain
      # pending. A dynamic-config setup workflow may also precede the target.
      ;;
    failed|error|canceled|unauthorized|infrastructure_fail|not_run|no_tests)
      echo "::error title=CircleCI round-trip failed::${workflow_name} ended in '$status'." >&2
      exit 1
      ;;
    *)
      # Unknown statuses are safer to wait on than to misclassify as failure;
      # the overall timeout remains the final guard.
      echo "::warning title=CircleCI workflow pending::${workflow_name} is in unrecognized state '$status'; continuing to poll."
      ;;
  esac

  now=$(date +%s)
  elapsed=$((now - started))
  if (( now >= deadline )); then
    # A job no runner ever started is not a slow test. Say so with its own
    # code, so nobody reads a dead self-hosted runner as a red suite.
    if ! queued_job=$(never_started_job_number "$selected_workflow_id"); then
      # Not knowing is said, not guessed: the verdict stays a timeout, and the
      # reader is told why it could not be narrowed to a runner problem.
      echo "::error title=CircleCI round-trip timed out::${workflow_name} did not finish within ${timeout_s}s, and its job list could not be read to tell whether a runner ever started it." >&2
      exit 4
    fi
    if [[ -n "$queued_job" ]]; then
      resource_class=$(job_resource_class "$queued_job")
      echo "::error title=CircleCI runner unavailable::${workflow_name} job ${queued_job} was still queued after ${timeout_s}s and no runner ever started it${resource_class:+ (resource class ${resource_class})}. This is not a test result: check that resource class's runners, then re-run." >&2
      exit 6
    fi
    echo "::error title=CircleCI round-trip timed out::${workflow_name} did not finish within ${timeout_s}s." >&2
    exit 4
  fi
  if [[ -z "$status" && $elapsed -ge $empty_grace_s ]]; then
    if (( total == 0 )); then
      echo "::error title=CircleCI round-trip did not run::No CircleCI workflows were created within ${empty_grace_s}s." >&2
    else
      echo "::error title=CircleCI round-trip did not run::The pipeline ran workflows but ${workflow_name} was not visible within ${empty_grace_s}s." >&2
    fi
    exit 3
  fi

  sleep "$poll_s"
done
