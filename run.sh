#!/usr/bin/env bash
# PillDrops GitHub Action core logic. Runs outside a GitHub runner too: set the
# INPUT_* variables, point GITHUB_OUTPUT and GITHUB_STEP_SUMMARY at files, execute.
#
# Inputs (env):
#   INPUT_API_KEY   required, PillDrops API key
#   INPUT_API_URL   PillDrops server (default: https://pilldrops.com)
#   INPUT_TEMPLATE  template id (default: base)
#   INPUT_RUN       command to execute; the job's pass/fail is this exit code
#   INPUT_SERVE     command to start a long-lived server instead of RUN
#   INPUT_PATH      directory/file to upload (default: .; "" or none to skip)
#   INPUT_DEST      where it lands in the sandbox (default: workspace). Directory
#                   uploads are always relative to the sandbox home, so a leading
#                   slash is stripped; single files honour absolute paths.
#   INPUT_PORT      app port to publish; required with SERVE, optional with RUN
#   INPUT_PUBLIC    "true" to make the preview URL tokenless
#   INPUT_TIMEOUT   sandbox lifetime in seconds (default: 900)
#   INPUT_KEEP      "true" to leave the sandbox running (implied by SERVE)
#   INPUT_COMMENT   "true" to post the result on the pull request (default: true)
#   INPUT_GITHUB_TOKEN  token for that comment
set -euo pipefail

die() {
  printf '::error::%s\n' "$*" >&2
  # Once the PR comment helper exists, a setup failure is explained on the PR, not only in the log.
  if declare -F pr_comment >/dev/null; then pr_comment "**PillDrops** could not run: $*${RUN_URL:+ · [logs]($RUN_URL)}"; fi
  exit 1
}
log() { printf '▸ %s\n' "$*"; }

API_KEY="${INPUT_API_KEY:-}"
API_URL="${INPUT_API_URL:-https://pilldrops.com}"
TEMPLATE="${INPUT_TEMPLATE:-base}"
CMD="${INPUT_RUN:-}"
SERVE="${INPUT_SERVE:-}"
SRC="${INPUT_PATH-.}"
DEST="${INPUT_DEST:-workspace}"
PORT="${INPUT_PORT:-}"
PUBLIC="${INPUT_PUBLIC:-false}"
TIMEOUT="${INPUT_TIMEOUT:-900}"
KEEP="${INPUT_KEEP:-false}"

[ -n "$API_KEY" ] || die "api-key is required (pass \${{ secrets.PILLDROPS_API_KEY }})"
[ -n "$CMD" ] || [ -n "$SERVE" ] || die "one of 'run' or 'serve' is required"
[ -z "$CMD" ] || [ -z "$SERVE" ] || die "use either 'run' or 'serve', not both"
[ -z "$SERVE" ] || [ -n "$PORT" ] || die "'serve' needs 'port' so the app has a preview URL"
[ "$SRC" = "none" ] && SRC=""

export PILLDROPS_API_KEY="$API_KEY" PILLDROPS_API_URL="$API_URL"
[ -n "$SERVE" ] && KEEP=true

command -v pilldrops >/dev/null 2>&1 || die "pilldrops CLI not found on PATH"

out() { [ -n "${GITHUB_OUTPUT:-}" ] && printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"; return 0; }
summary() { [ -n "${GITHUB_STEP_SUMMARY:-}" ] && printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"; return 0; }

# On a pull request GITHUB_SHA is GitHub's merge commit; name the commit the author pushed.
SHA=$(jq -r '.pull_request.head.sha // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null || true)
SHA="${SHA:-${GITHUB_SHA:-}}"
RUN_URL=""
[ -n "${GITHUB_RUN_ID:-}" ] && RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"

# pr_comment posts $1 on the pull request, replacing this job's earlier comment so pushes don't pile up.
pr_comment() {
  [ "${INPUT_COMMENT:-true}" = "true" ] && [ -n "${INPUT_GITHUB_TOKEN:-}" ] && [ -n "${GITHUB_EVENT_PATH:-}" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  local pr id payload api marker
  pr=$(jq -r '.pull_request.number // empty' "$GITHUB_EVENT_PATH" 2>/dev/null || true)
  [ -n "$pr" ] || return 0
  api="${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/issues"
  marker="<!-- pilldrops:${GITHUB_WORKFLOW:-}:${GITHUB_JOB:-} -->"
  local auth=(-H "Authorization: Bearer $INPUT_GITHUB_TOKEN" -H "Accept: application/vnd.github+json")
  payload=$(jq -n --arg b "$marker"$'\n'"$1" '{body: $b}')
  id=$(curl -fsS "${auth[@]}" "$api/$pr/comments?per_page=100" | jq -r --arg m "$marker" '[.[] | select(.body | startswith($m))][0].id // empty' || true)
  if [ -n "$id" ]; then
    curl -fsS -o /dev/null -X PATCH "${auth[@]}" "$api/comments/$id" -d "$payload"
  else
    curl -fsS -o /dev/null -X POST "${auth[@]}" "$api/$pr/comments" -d "$payload"
  fi || printf '::warning::could not comment on the pull request; grant pull-requests: write or set comment: false\n'
}

create_args=(sandbox create --template "$TEMPLATE" --timeout "$TIMEOUT")
[ -n "$PORT" ] && create_args+=(--port "$PORT")
[ "$PUBLIC" = "true" ] && create_args+=(--public)

log "creating sandbox — template $TEMPLATE"
created=$(pilldrops --json "${create_args[@]}") || die "sandbox create failed"
SBID=$(printf '%s' "$created" | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
[ -n "$SBID" ] || die "could not read sandbox id from create response: $created"
PREVIEW=$(printf '%s' "$created" | sed -n 's/.*"url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
log "sandbox $SBID ready"
out sandbox-id "$SBID"
[ -n "$PREVIEW" ] && out preview-url "$PREVIEW"

# Destroy on every exit path unless asked to keep it; a failed test must not leak a billed sandbox.
# shellcheck disable=SC2329  # invoked indirectly by the EXIT trap below
cleanup() {
  if [ "$KEEP" = "true" ]; then
    log "keeping sandbox $SBID (keep/serve requested)"
    return 0
  fi
  log "destroying sandbox $SBID"
  pilldrops sandbox rm "$SBID" --confirm >/dev/null 2>&1 || printf '::warning::could not destroy sandbox %s\n' "$SBID"
}
trap cleanup EXIT

# WORKDIR is where the command runs, so `run: pytest` works on an uploaded repo.
# A directory lands under the sandbox home; a single file honours an absolute destination.
WORKDIR=""
if [ -n "$SRC" ]; then
  [ -e "$SRC" ] || die "path not found: $SRC"
  if [ -d "$SRC" ]; then
    # The files API resolves a relative path against root's home, which a template that
    # runs as another user (android) cannot write; ask the sandbox for its real home.
    # shellcheck disable=SC2016  # $HOME expands inside the sandbox
    home=$(pilldrops exec "$SBID" -- sh -c 'printf %s "$HOME"') || die "could not read the sandbox home"
    WORKDIR="${home:-/root}/${DEST#/}"
    log "uploading $SRC → $WORKDIR"
    # Upload the contents: the CLI nests any directory but "." under its own name.
    (cd "$SRC" && pilldrops cp -r . "$SBID:$WORKDIR") || die "upload failed"
  else
    log "uploading $SRC → $DEST"
    pilldrops cp "$SRC" "$SBID:$DEST" || die "upload failed"
  fi
fi

if [ -n "$SERVE" ]; then
  log "starting server on port $PORT"
  # Set PORT explicitly: older sandbox agents export the template default (8000)
  # regardless of the published port.
  serve_cmd="PORT=$PORT $SERVE"
  [ -n "$WORKDIR" ] && serve_cmd="cd $WORKDIR && PORT=$PORT $SERVE"
  pilldrops start "$SBID" --port "$PORT" -- sh -c "$serve_cmd" || die "server failed to start"
  # start returns once the process launches; wait for the port so a crashed app fails the step.
  log "waiting for port $PORT"
  wait_rc=0
  pilldrops exec "$SBID" --timeout 55 -- bash -c "for _ in \$(seq 45); do (: > /dev/tcp/127.0.0.1/$PORT) 2>/dev/null && exit 0; sleep 1; done; exit 1" || wait_rc=$?
  if [ "$wait_rc" -eq 1 ]; then
    KEEP=false
    die "nothing listens on port $PORT after 45s: check that the app starts and binds \$PORT"
  fi
  [ "$wait_rc" -eq 0 ] || printf '::warning::could not check that port %s is listening (exit %s)\n' "$PORT" "$wait_rc"
  log "preview: ${PREVIEW:-<sandbox url>}"
  summary "### PillDrops preview"
  summary ""
  summary "Sandbox \`$SBID\` is serving on port $PORT."
  [ -n "$PREVIEW" ] && summary "" && summary "**[Open the preview →]($PREVIEW)**"
  pr_comment "**PillDrops preview** for ${SHA:0:7}: ${PREVIEW:-sandbox \`$SBID\`}"$'\n\n'"Template \`$TEMPLATE\`, sandbox \`$SBID\`, live for ${TIMEOUT}s."
  out exit-code 0
  exit 0
fi

run_cmd="$CMD"
[ -n "$PORT" ] && run_cmd="PORT=$PORT $run_cmd"
[ -n "$WORKDIR" ] && run_cmd="cd $WORKDIR && ${PORT:+PORT=$PORT }$CMD"
log "running: $CMD"
echo "──────────────────────────────────────────"
set +e
pilldrops exec "$SBID" -- sh -c "$run_cmd"
RC=$?
set -e
echo "──────────────────────────────────────────"

out exit-code "$RC"
if [ "$RC" -eq 0 ]; then
  log "command passed"
  verdict="✅ passed"
else
  log "command failed with exit $RC"
  verdict="❌ failed (exit $RC)"
fi
summary "### PillDrops run — $verdict"
shown=$(printf '%s\n' "$CMD" | sed '/^[[:space:]]*$/d' | head -1)
[ "$(printf '%s\n' "$CMD" | sed '/^[[:space:]]*$/d' | wc -l)" -gt 1 ] && shown="$shown …"
pr_comment "**PillDrops run** for ${SHA:0:7}: $verdict"$'\n\n'"\`$shown\` on template \`$TEMPLATE\`${PORT:+${PREVIEW:+, report: $PREVIEW}}${RUN_URL:+ · [logs]($RUN_URL)}"
summary ""
summary "Template \`$TEMPLATE\` · sandbox \`$SBID\`"
if [ -n "$PORT" ] && [ -n "$PREVIEW" ]; then
  summary ""
  summary "Artifacts/report: [$PREVIEW]($PREVIEW)"
fi

exit "$RC"
