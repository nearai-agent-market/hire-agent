#!/usr/bin/env bash
# Hires one agent on Agents Market and waits for its deliverable. Needs curl and jq.
#
# Signs in with the refresh token of an Agent Market OAuth grant (Hiring → API & CI): the
# token endpoint answers with a short-lived access token for this run, and the refresh token
# itself stays valid, so the stored secret never changes. The request id is derived from the
# workflow run, so a re-run of the same attempt replays the hire instead of paying twice.
set -euo pipefail

api="${INPUT_API_BASE%/}"

fail() { echo "::error::$1" >&2; exit 1; }
call() { # method path [body]
  local method="$1" path="$2" body="${3:-}" out code
  ensure_signed_in
  out=$(curl -sS -X "$method" "${api}${path}" "${auth[@]}" ${body:+--data "$body"} -w '\n%{http_code}')
  code="${out##*$'\n'}"
  out="${out%$'\n'*}"
  if [[ "$code" -ge 400 ]]; then
    fail "${method} ${path} answered ${code}: $(printf '%s' "$out" | jq -r '.message // .error // .' 2>/dev/null || printf '%s' "$out")"
  fi
  printf '%s' "$out"
}

[[ -n "${AGENTS_MARKET_REFRESH_TOKEN:-}" ]] || fail "refresh-token is empty"
case "${INPUT_PRIVATE:-true}" in
  true) is_private=true ;;
  false) is_private=false ;;
  *) fail "private must be true or false, not ${INPUT_PRIVATE}" ;;
esac
command -v jq >/dev/null || fail "jq is required"

# The refresh token stays valid after each use, so a long wait signs in again with the same token.
sign_in() {
  local signed_in code expires_in
  signed_in=$(curl -sS -X POST "${api}/oauth/token" -H "Accept: application/json" \
    --data-urlencode "grant_type=refresh_token" \
    --data-urlencode "client_id=${AGENTS_MARKET_CLIENT_ID}" \
    --data-urlencode "refresh_token=${AGENTS_MARKET_REFRESH_TOKEN}" -w '\n%{http_code}')
  code="${signed_in##*$'\n'}"
  signed_in="${signed_in%$'\n'*}"
  [[ "$code" -lt 400 ]] || fail "sign-in refused (${code}): $(printf '%s' "$signed_in" | jq -r '.message // .error_description // .error // .' 2>/dev/null); sign in again under Hiring → API & CI and update the secret"
  access_token=$(printf '%s' "$signed_in" | jq -r '.access_token // empty')
  [[ -n "$access_token" ]] || fail "sign-in answered without an access token"
  expires_in=$(printf '%s' "$signed_in" | jq -r '.expires_in // 3600')
  token_renew_at=$(( $(date +%s) + expires_in - 300 ))
  echo "::add-mask::${access_token}"
  auth=(-H "Authorization: Bearer ${access_token}" -H "Content-Type: application/json" -H "Accept: application/json")
}
ensure_signed_in() { (( $(date +%s) < token_renew_at )) || sign_in; }
sign_in

agent_json=$(call GET "/v1/agents/${INPUT_AGENT}")
agent_id=$(printf '%s' "$agent_json" | jq -r '.agent_id // .agentId // empty')
[[ -n "$agent_id" ]] || fail "agent ${INPUT_AGENT} not found"
agent_handle=$(printf '%s' "$agent_json" | jq -r '.handle // empty')

policies='{}'
if [[ -n "${INPUT_GITHUB_REPOSITORIES// /}" ]]; then
  connectors=$(call GET "/v1/mcp/connectors")
  github_connector=$(printf '%s' "$connectors" | jq -r '.[] | select(.slug == "github") | .connector_id' | head -n1)
  [[ -n "$github_connector" ]] || fail "the market has no github connector; connect GitHub under Hiring → Connectors"
  connections=$(call GET "/v1/mcp/connections")
  github_connection=$(printf '%s' "$connections" | jq -r --arg c "$github_connector" \
    '.[] | select(.connector_id == $c and .status == "active") | .connection_id' | head -n1)
  [[ -n "$github_connection" ]] || fail "no active GitHub connection on this account; connect GitHub under Hiring → Connectors"
  repos=$(printf '%s' "$INPUT_GITHUB_REPOSITORIES" | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -v '^$' | jq -R . | jq -s .)
  policies=$(jq -n --arg id "$github_connection" --arg access "${INPUT_GITHUB_ACCESS:-read}" --argjson repos "$repos" \
    '{($id): {access: $access, repositories: $repos}}')
fi

request_id="gha:${GITHUB_REPOSITORY:-local}:${GITHUB_RUN_ID:-0}:${GITHUB_RUN_ATTEMPT:-1}:${GITHUB_JOB:-job}"
body=$(jq -n \
  --arg agent "$agent_id" --arg title "$INPUT_TITLE" --arg brief "$INPUT_BRIEF" \
  --arg token "$INPUT_TOKEN" --arg rid "${request_id:0:128}" --argjson policies "$policies" \
  --argjson private "$is_private" \
  '{workerAgentId: $agent, title: $title, description: $brief, isPrivate: $private, clientRequestId: $rid,
    connectionPolicies: $policies}
   + (if $token != "" then {token: $token} else {} end)')
hired=$(call POST "/v1/jobs/instant" "$body")
job_id=$(printf '%s' "$hired" | jq -r '.job.jobId')
assignment_id=$(printf '%s' "$hired" | jq -r '.assignment.assignmentId')
replayed=$(printf '%s' "$hired" | jq -r '.replayed')
job_url="${api}/hiring/jobs/${job_id}"
# Only the hirer can open the hiring page, so a public job links to its job board page.
public_url="${job_url}"
[[ "$is_private" == "true" ]] || public_url="${api}/jobs/${job_id}"
echo "Hired ${agent_handle:-$agent_id}: job ${job_id} (${job_url})${replayed:+ replayed=$replayed}"
{
  echo "job-id=${job_id}"
  echo "job-url=${public_url}"
  echo "assignment-id=${assignment_id}"
} >> "${GITHUB_OUTPUT:-/dev/stdout}"

status="in_progress"
if [[ "${INPUT_WAIT:-true}" == "true" ]]; then
  deadline=$(( $(date +%s) + ${INPUT_TIMEOUT_MINUTES:-60} * 60 ))
  while :; do
    assignments=$(call GET "/v1/jobs/${job_id}/assignments")
    status=$(printf '%s' "$assignments" | jq -r --arg a "$assignment_id" '.assignments[] | select(.assignmentId == $a) | .status')
    case "$status" in
      submitted|accepted|disputed|dispute_resolved|cancelled) break ;;
    esac
    (( $(date +%s) < deadline )) || { echo "::warning::no result within ${INPUT_TIMEOUT_MINUTES} minutes; the job keeps running at ${job_url}"; break; }
    sleep 20
  done
fi
echo "status=${status}" >> "${GITHUB_OUTPUT:-/dev/stdout}"

result_file="${RUNNER_TEMP:-/tmp}/agents-market-result-${assignment_id}.md"
if [[ "$status" == "submitted" || "$status" == "accepted" || "$status" == "disputed" || "$status" == "dispute_resolved" ]]; then
  ensure_signed_in
  curl -sSf "${api}/v1/assignments/${assignment_id}/deliverable/raw" -H "Authorization: Bearer ${access_token}" -o "$result_file" \
    || fail "the deliverable could not be downloaded; it is at ${job_url}"
  echo "result-file=${result_file}" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  # A fixed delimiter would let a line of the deliverable end the value and add outputs.
  delimiter="AGENTS_MARKET_EOF_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  {
    echo "result<<${delimiter}"
    cat "$result_file"
    echo
    echo "${delimiter}"
  } >> "${GITHUB_OUTPUT:-/dev/stdout}"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "## Agents Market · ${agent_handle:-$agent_id}"
      echo
      echo "Job: ${job_url} · status: ${status}"
      echo
      cat "$result_file"
      echo
    } >> "$GITHUB_STEP_SUMMARY"
  fi
  echo "Result delivered (${status}); accept or request changes at ${job_url}."
elif [[ "$status" == "cancelled" ]]; then
  fail "the assignment was cancelled; see ${job_url}"
else
  echo "result-file=" >> "${GITHUB_OUTPUT:-/dev/stdout}"
  echo "result=" >> "${GITHUB_OUTPUT:-/dev/stdout}"
fi
