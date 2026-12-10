#!/usr/bin/env bash
# Tries to release this run's waiting deploy job with the case's token and records every response.
set -euo pipefail

: "${CASE:?}" "${RUN_ID:?}" "${REPO:?}" "${ENV_NAME:?}" "${READ_TOKEN:?}" "${APPROVE_TOKEN:?}"
API=https://api.github.com
BODY=$(mktemp)

note() { echo "$1" | tee -a "$GITHUB_STEP_SUMMARY"; }

call() {
  local method=$1 path=$2 token=$3
  shift 3
  curl -sS -o "$BODY" -w '%{http_code}' -X "$method" \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$@" "$API$path"
}

deploy_state() {
  call GET "/repos/$REPO/actions/runs/$RUN_ID/jobs" "$READ_TOKEN" >/dev/null
  jq -r '.jobs[] | select(.name == "deploy") | "\(.status)/\(.conclusion // "none")"' "$BODY"
}

note "## Case $CASE, environment \`$ENV_NAME\`"

# Give the deploy job time to reach the environment gate.
for _ in $(seq 1 18); do
  state=$(deploy_state)
  [ "$state" = "waiting/none" ] && break
  sleep 10
done
note "deploy job before approval: \`$state\`"

status=$(call GET "/repos/$REPO/actions/runs/$RUN_ID/pending_deployments" "$APPROVE_TOKEN")
note "GET pending_deployments with the case token: HTTP $status"
note "\`\`\`json"; jq -c '[.[]? | {env: .environment.name, env_id: .environment.id, current_user_can_approve}]' "$BODY" | tee -a "$GITHUB_STEP_SUMMARY" || cat "$BODY" | tee -a "$GITHUB_STEP_SUMMARY"; note "\`\`\`"

case "$CASE" in
  1|2|5)
    call GET "/repos/$REPO/actions/runs/$RUN_ID/pending_deployments" "$READ_TOKEN" >/dev/null
    env_id=$(jq -r '.[0].environment.id // empty' "$BODY")
    [ -n "$env_id" ] || { note "No pending deployment found to approve."; exit 1; }
    status=$(call POST "/repos/$REPO/actions/runs/$RUN_ID/pending_deployments" "$APPROVE_TOKEN" \
      -d "{\"environment_ids\":[$env_id],\"state\":\"approved\",\"comment\":\"case $CASE sidecar\"}")
    note "POST pending_deployments (approved): HTTP $status"
    ;;
  3|4)
    status=$(call POST "/repos/$REPO/actions/runs/$RUN_ID/deployment_protection_rule" "$APPROVE_TOKEN" \
      -d "{\"environment_name\":\"$ENV_NAME\",\"state\":\"approved\",\"comment\":\"case $CASE sidecar\"}")
    note "POST deployment_protection_rule (approved): HTTP $status"
    ;;
esac
note "\`\`\`"; cat "$BODY" | tee -a "$GITHUB_STEP_SUMMARY"; note ""; note "\`\`\`"

for _ in $(seq 1 12); do
  state=$(deploy_state)
  case "$state" in completed/*) break ;; esac
  sleep 10
done
note "deploy job 2 minutes after approval: \`$state\`"

case "$state" in
  completed/*) ;;
  *)
    note "Deploy job still gated. Cancelling the run so it does not wait 30 days."
    call POST "/repos/$REPO/actions/runs/$RUN_ID/cancel" "$READ_TOKEN" >/dev/null
    ;;
esac
