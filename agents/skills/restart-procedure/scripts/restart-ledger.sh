#!/usr/bin/env bash
# Ledger for the restart-procedure skill.
#
# One round of a restart lives in $XDG_STATE_HOME/agent-restart/<round>/
# (default ~/.local/state/agent-restart), outside every repo and outside the OS
# temp directory, so it survives a reboot. Readiness is decided by files in that
# directory, not by chat messages: any agent harness that can run a shell
# command can take part, and messages only wake sessions up.
#
#   round.json                      round id, coordinator, expected sessions
#   notes/<harness>-<session>.md    each session's restart note
#   ready/<harness>-<session>.json  ready record, or a skip record with a reason
#   resume.txt                      the resume commands, for reference only
#
# Needs bash, jq, and curl. Never starts a harness service: OpenCode is only
# queried when its shared service is already running. Session names, reasons,
# and directories come from other sessions, so every value that reaches a shell
# line or a comment is quoted or stripped of control characters first.
set -euo pipefail
umask 077

STATE_HOME="${XDG_STATE_HOME:-$HOME/.local/state}"
STATE_ROOT="$STATE_HOME/agent-restart"
OC_STATE="$STATE_HOME/opencode/service.json"
OC_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/service.json"
POLL="${RESTART_LEDGER_POLL:-2}"
ROSTER_EVERY="${RESTART_LEDGER_ROSTER_EVERY:-10}"

usage() {
  cat <<'EOF'
usage: restart-ledger.sh <subcommand> [args]

  roster [--only NAME...]          open sessions as JSON (the caller is always kept)
  begin [--only NAME...]           start a round, print its id
  notify-opencode ROUND SESSION    send the join notice to an OpenCode session
  note ROUND                       write this session's restart note from stdin
  note-path ROUND                  print this session's restart-note path
  note-show ROUND                  print this session's restart note
  ready ROUND --state mid-task|waiting|idle [--resume-cmd CMD] [--cwd DIR]
                                   report this session ready (note must exist);
                                   --resume-cmd and --cwd are for other harnesses
  skip ROUND HARNESS SESSION --reason TEXT [--force]
                                   record a session that cannot be reached;
                                   SESSION is an id, handle, name, or id prefix
  status ROUND                     one line per session
  wait ROUND [--timeout SECS]      block until every session is settled
  commands ROUND                   print one resume command per session

Session detection for note, note-path, note-show, ready, begin:
--harness H --session ID, else CLAUDE_CODE_SESSION_ID, else OPENCODE_SESSION_ID.
EOF
}

die() {
  printf 'restart-ledger: %s\n' "$*" >&2
  exit 1
}

warn() {
  printf 'restart-ledger: %s\n' "$*" >&2
}

# jq helpers shared by several programs. `clean` replaces control characters so
# a name or reason cannot start a new line in a comment or a terminal. The text
# is jq source, so the single quotes are deliberate.
# shellcheck disable=SC2016
JQ_COMMON='
  def clean: gsub("[\u0001-\u001f\u007f]"; "?");
  def matches($n): $n != "" and (
    .name == $n or .handle == $n
    or (($n | length) >= 8 and (.sessionId | startswith($n))));
'

# --- arguments ---------------------------------------------------------------

parse_opts() {
  OPT_HARNESS=""
  OPT_SESSION=""
  OPT_STATE=""
  OPT_CWD=""
  OPT_RESUME=""
  OPT_REASON=""
  OPT_TIMEOUT=900
  OPT_FORCE=0
  ONLY=()
  POS=()
  while [ $# -gt 0 ]; do
    case $1 in
      --harness) OPT_HARNESS=${2:?--harness needs a value}; shift 2 ;;
      --session) OPT_SESSION=${2:?--session needs a value}; shift 2 ;;
      --state) OPT_STATE=${2:?--state needs a value}; shift 2 ;;
      --cwd) OPT_CWD=${2:?--cwd needs a value}; shift 2 ;;
      --resume-cmd) OPT_RESUME=${2:?--resume-cmd needs a value}; shift 2 ;;
      --reason) OPT_REASON=${2:?--reason needs a value}; shift 2 ;;
      --timeout) OPT_TIMEOUT=${2:?--timeout needs a value}; shift 2 ;;
      --force) OPT_FORCE=1; shift ;;
      --only)
        shift
        while [ $# -gt 0 ] && [[ $1 != --* ]]; do
          ONLY+=("$1")
          shift
        done
        ;;
      --*) die "unknown option: $1" ;;
      *) POS+=("$1"); shift ;;
    esac
  done
  [[ $OPT_TIMEOUT =~ ^[0-9]+$ ]] || die "--timeout must be a whole number of seconds"
}

json_array() {
  if [ $# -eq 0 ]; then
    echo '[]'
  else
    printf '%s\n' "$@" | jq -R . | jq -sc .
  fi
}

# Sets SELF_HARNESS and SELF_ID: flags first, then the harness's own env var.
resolve_self() {
  SELF_HARNESS=""
  SELF_ID=""
  if [ -n "$OPT_HARNESS" ] || [ -n "$OPT_SESSION" ]; then
    SELF_HARNESS=$OPT_HARNESS
    SELF_ID=$OPT_SESSION
  elif [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then
    SELF_HARNESS=claude
    SELF_ID=$CLAUDE_CODE_SESSION_ID
  elif [ -n "${OPENCODE_SESSION_ID:-}" ]; then
    SELF_HARNESS=opencode
    SELF_ID=$OPENCODE_SESSION_ID
  fi
}

need_self() {
  [ -n "$SELF_HARNESS" ] && [ -n "$SELF_ID" ] ||
    die "cannot tell which session this is; pass --harness and --session"
}

# File-name-safe key for one session.
session_key() {
  printf '%s-%s' "$1" "$2" | tr -c 'A-Za-z0-9._-' '_'
}

# Prints the round directory, or dies when the id is malformed or unknown.
round_dir() {
  local id=${1:-}
  [[ $id =~ ^[A-Za-z0-9._-]+$ && $id != . && $id != .. ]] || die "invalid round id: '$id'"
  [ -f "$STATE_ROOT/$id/round.json" ] || die "no such round: $id"
  printf '%s\n' "$STATE_ROOT/$id"
}

# Prints the id of the one expected session that ARG names. Tiers, first with a
# match wins: exact id, handle, exact name, id prefix of 8+ characters. Returns
# 1 when nothing matches and 2 when several do.
resolve_session() {
  local dir=$1 harness=$2 arg=$3 found
  found=$(jq -c --arg h "$harness" --arg a "$arg" '
    .expected | map(select(.harness == $h)) as $s
    | [ ($s | map(select(.sessionId == $a))),
        ($s | map(select(.handle == $a))),
        ($s | map(select(.name == $a))),
        (if ($a | length) >= 8 then $s | map(select(.sessionId | startswith($a))) else [] end) ]
    | map(select(length > 0)) | first // []' "$dir/round.json")
  case $(jq length <<<"$found") in
    0) return 1 ;;
    1) jq -r '.[0].sessionId' <<<"$found" ;;
    *)
      warn "'$arg' is ambiguous: $(jq -r 'map(.sessionId) | join(", ")' <<<"$found")"
      return 2
      ;;
  esac
}

# --- Claude Code ---------------------------------------------------------------

claude_roster() {
  local raw out
  command -v claude >/dev/null 2>&1 || { echo '[]'; return; }
  raw=$(claude agents --json 2>/dev/null) || { echo '[]'; return; }
  out=$(jq -c "$JQ_COMMON"'[.[] | {
      harness: "claude",
      sessionId,
      name: ((.name // .sessionId[0:8]) | tostring | clean),
      cwd,
      kind,
      status: (.status // .state // "unknown"),
      handle: (.id // null),
      source: "roster"
    }]' <<<"$raw" 2>/dev/null) || out=""
  echo "${out:-[]}"
}

# JSON array of live Claude session ids, or null when the roster is unavailable
# (a missing roster must never make a session look exited).
claude_live() {
  local raw out
  command -v claude >/dev/null 2>&1 || { echo null; return; }
  raw=$(claude agents --json 2>/dev/null) || { echo null; return; }
  out=$(jq -c '[.[].sessionId]' <<<"$raw" 2>/dev/null) || out=""
  echo "${out:-null}"
}

# --- OpenCode ------------------------------------------------------------------

# GET or POST against the shared service; prints the body, fails on non-2xx.
# The password goes to curl on stdin so it never appears in argv.
oc_request() {
  local method=$1 path=$2 body=${3:-} auth out code
  auth=$(printf 'opencode:%s' "$OC_PASS" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
  set -- -sS --max-time 10 -K - -X "$method" -w $'\n%{http_code}'
  if [ -n "$body" ]; then
    set -- "$@" -H 'content-type: application/json' --data "$body"
  fi
  out=$(printf 'user = "%s"\n' "$auth" | curl "$@" "${OC_URL%/}$path") || return 1
  code=${out##*$'\n'}
  if ! [[ $code =~ ^2[0-9][0-9]$ ]]; then
    warn "HTTP $code from $method $path"
    return 1
  fi
  printf '%s\n' "${out%$'\n'*}"
}

# Like oc_request GET, but also fails unless the body is a JSON object, so a
# proxy error page or an empty reply is rejected before any jq program sees it.
oc_json() {
  local body
  body=$(oc_request GET "$1") || return 1
  if ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$body"; then
    warn "unexpected reply from GET $1"
    return 1
  fi
  printf '%s\n' "$body"
}

# Succeeds, and sets OC_URL and OC_PASS, only when the shared service is already
# running. `opencode api` and `opencode session list` start a stopped service,
# so this reads the discovery file instead of calling the CLI.
oc_service_up() {
  local pid
  [ -r "$OC_STATE" ] || return 1
  pid=$(jq -r '.pid // empty' "$OC_STATE" 2>/dev/null) || return 1
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 1
  OC_URL=$(jq -r '.url // empty' "$OC_STATE")
  OC_PASS=$(jq -r '.password // empty' "$OC_STATE")
  if [ -z "$OC_PASS" ] && [ -r "$OC_CONFIG" ]; then
    OC_PASS=$(jq -r '.password // empty' "$OC_CONFIG")
  fi
  [ -n "$OC_URL" ] || return 1
  oc_request GET /api/info >/dev/null 2>&1
}

# Prints "PID<TAB>SESSION<TAB>CWD" for every live OpenCode TUI process that uses
# the shared service. SESSION is empty unless the command line names one with
# -s or --session. CWD is the positional project directory when there is one,
# else the process's directory. The service, `serve`, one-shot subcommands, and
# terminals with --standalone or --server (their sessions are not on the shared
# service) are skipped.
opencode_tuis() {
  local pid cmd exe sub session dir cwd i w skip
  local -a words
  while read -r pid cmd; do
    read -ra words <<<"$cmd"
    [ "${#words[@]}" -gt 0 ] || continue
    exe=${words[0]##*/}
    case $exe in opencode | .opencode-wrapped) ;; *) continue ;; esac
    sub=${words[1]:-}
    case $sub in
      serve | service | api | session | run | mcp | auth | models | upgrade | update | uninstall | acp | debug | plugin | stats | pair | reload) continue ;;
    esac
    session=""
    dir=""
    skip=0
    i=1
    while [ "$i" -lt "${#words[@]}" ]; do
      w=${words[i]}
      case $w in
        -s | --session) session=${words[i + 1]:-}; i=$((i + 2)); continue ;;
        --session=*) session=${w#--session=} ;;
        --server) skip=1; i=$((i + 2)); continue ;;
        --prompt | --log-level) i=$((i + 2)); continue ;;
        --standalone | --server=*) skip=1 ;;
        -*) ;;
        *) dir=$w ;;
      esac
      i=$((i + 1))
    done
    [ "$skip" -eq 0 ] || continue
    cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -n 1) || cwd=""
    if [ -n "$dir" ]; then
      case $dir in
        /*) ;;
        *) dir=$cwd/$dir ;;
      esac
      [ -d "$dir" ] && cwd=$dir
    fi
    printf '%s\t%s\t%s\n' "$pid" "$session" "$cwd"
  done < <(ps -axo pid=,command= 2>/dev/null || true)
}

# Prints a JSON array of every top-level session the service can show. The first
# list is followed through a few pages; each TUI directory is asked again, and
# each running session missing from the lists is fetched by id, in case the list
# is scoped to one directory. Every reply is checked, and failures are skipped.
opencode_sessions() {
  local tuis=$1 running=$2 path body next n=0 cwd id
  local chunks=""
  path='/api/session?parentID=null&limit=100'
  while [ "$n" -lt 5 ]; do
    body=$(oc_json "$path") || break
    chunks+=$(jq -c '(.data // []) | if type == "array" then . else [] end' <<<"$body")$'\n'
    next=$(jq -r '.cursor.next // empty' <<<"$body")
    [ -n "$next" ] || break
    path="/api/session?parentID=null&limit=100&cursor=$(jq -rn --arg c "$next" '$c | @uri')"
    n=$((n + 1))
  done
  while IFS= read -r cwd; do
    [ -n "$cwd" ] || continue
    body=$(oc_json "/api/session?parentID=null&limit=20&directory=$(jq -rn --arg d "$cwd" '$d | @uri')") || continue
    chunks+=$(jq -c '(.data // []) | if type == "array" then . else [] end' <<<"$body")$'\n'
  done < <(jq -r '.[].cwd // empty' <<<"$tuis" | sort -u)
  while IFS= read -r id; do
    [[ $id =~ ^[A-Za-z0-9._-]+$ ]] || continue
    printf '%s' "$chunks" | jq -se --arg id "$id" 'add // [] | any(.[]; .id == $id)' >/dev/null && continue
    body=$(oc_json "/api/session/$id") || continue
    chunks+=$(jq -c '[(.data // .) | select(type == "object" and has("id"))]' <<<"$body")$'\n'
  done < <(jq -r '.[]' <<<"$running")
  printf '%s' "$chunks" | jq -sc 'add // [] | unique_by(.id)'
}

# Running sessions are certain. Each live TUI adds its session: the one on its
# command line, else the newest top-level session in its directory (a guess).
# Always prints a JSON array, even when the service misbehaves.
opencode_roster() {
  local active running tuis sessions out
  oc_service_up || { echo '[]'; return; }
  tuis=$(opencode_tuis | jq -R 'split("\t") | {pid: (.[0] | tonumber), session: .[1], cwd: .[2]}' 2>/dev/null | jq -sc . 2>/dev/null) || tuis=""
  active=$(oc_json /api/session/active) || active='{}'
  running=$(jq -c '(.data // .) | if type == "object" then keys else [] end' <<<"$active" 2>/dev/null) || running=""
  sessions=$(opencode_sessions "${tuis:-[]}" "${running:-[]}") || sessions=""
  out=$(jq -nc "$JQ_COMMON"'
    def entry($s; $source; $status; $pid): {
      harness: "opencode",
      sessionId: $s.id,
      name: (($s.title // $s.id) | tostring | clean),
      cwd: ($s.location.directory // null),
      kind: "interactive",
      status: $status,
      handle: null,
      source: $source,
      pid: $pid
    };
    $sessions as $sessions
    | $running as $running
    | ($sessions
        | map(select(.id as $i | $running | any(. == $i)))
        | map(entry(.; "active"; "running"; null))) as $act
    | ($tuis
        | map(
            . as $t
            | if $t.session != "" then
                entry(
                  ($sessions | map(select(.id == $t.session)) | first)
                    // {id: $t.session, title: null, location: {directory: $t.cwd}};
                  "argv"; "idle"; $t.pid)
              else
                ($sessions | map(select(.location.directory == $t.cwd)) | max_by(.time.updated)) as $s
                | if $s == null then null else entry($s; "guessed"; "idle"; $t.pid) end
              end)
        | map(select(. != null))) as $tui
    | $act + $tui
    | unique_by(.sessionId)' \
    --argjson sessions "${sessions:-[]}" \
    --argjson running "${running:-[]}" \
    --argjson tuis "${tuis:-[]}" 2>/dev/null) || out=""
  echo "${out:-[]}"
}

# --- roster, begin ---------------------------------------------------------------

cmd_roster() {
  local all n
  parse_opts "$@"
  resolve_self
  all=$(jq -nc --argjson a "$(claude_roster)" --argjson b "$(opencode_roster)" '$a + $b')
  for n in ${ONLY[@]+"${ONLY[@]}"}; do
    jq -e "$JQ_COMMON"'any(.[]; matches($n))' --arg n "$n" <<<"$all" >/dev/null ||
      warn "no open session matches '$n'"
  done
  jq -c "$JQ_COMMON"'
    map(select(
      ($only | length) == 0
      or .sessionId == $self
      or (. as $e | $only | any(. as $n | $e | matches($n)))))' \
    --argjson only "$(json_array ${ONLY[@]+"${ONLY[@]}"})" \
    --arg self "$SELF_ID" <<<"$all"
}

cmd_begin() {
  local roster base round dir n=0 coordinator
  parse_opts "$@"
  resolve_self
  roster=$(cmd_roster "$@")
  mkdir -p "$STATE_ROOT"
  base=$(date +%Y%m%d-%H%M%S)
  round=$base
  until mkdir "$STATE_ROOT/$round" 2>/dev/null; do
    n=$((n + 1))
    [ "$n" -lt 50 ] || die "cannot create a round directory under $STATE_ROOT"
    round=$base-$n
  done
  dir=$STATE_ROOT/$round
  mkdir "$dir/notes" "$dir/ready"
  coordinator=$(jq -c --arg h "$SELF_HARNESS" --arg s "$SELF_ID" \
    'map(select(.harness == $h and .sessionId == $s)) | first // null' <<<"$roster")
  if [ "$coordinator" = null ]; then
    warn "this session is not in the roster; it will not get a resume command"
  fi
  jq -n \
    --arg round "$round" \
    --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson coordinator "$coordinator" \
    --argjson expected "$roster" \
    '{round: $round, created: $created, coordinator: $coordinator, expected: $expected}' \
    >"$dir/round.json"
  printf '%s\n' "$round"
}

# --- notify, notes, ready, skip ----------------------------------------------------

cmd_notify_opencode() {
  local dir round=${1:-} session=${2:-} coordinator text body
  dir=$(round_dir "$round")
  [[ $session =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid session id: '$session'"
  oc_service_up || die "the OpenCode service is not running"
  coordinator=$(jq -r '.coordinator.name // "unknown"' "$dir/round.json")
  text="Restart pending: save your state and report ready (restart-procedure round $round). Use the restart-procedure skill to join round $round. Finish your current small step first, and start no new work. Coordinator: $coordinator."
  body=$(jq -nc --arg t "$text" '{text: $t, delivery: "steer"}')
  oc_request POST "/api/session/$session/prompt" "$body" >/dev/null ||
    die "could not notify OpenCode session $session"
  printf 'notified opencode session %s\n' "$session"
}

# Prints this session's note path for the round in $1; the remaining arguments
# are the caller's options.
note_file() {
  local dir=$1
  shift
  parse_opts "$@"
  resolve_self
  need_self
  printf '%s/notes/%s.md\n' "$dir" "$(session_key "$SELF_HARNESS" "$SELF_ID")"
}

cmd_note_path() {
  local dir
  dir=$(round_dir "${1:-}")
  shift
  note_file "$dir" "$@"
}

# Writing the note through the ledger keeps it inside the one command a peer is
# already allowed to run, so no file-write permission prompt blocks the round.
cmd_note() {
  local dir path content
  dir=$(round_dir "${1:-}")
  shift
  path=$(note_file "$dir" "$@")
  [ ! -t 0 ] || die "pipe the note in on stdin (a here-document works)"
  content=$(cat)
  [ -n "${content//[[:space:]]/}" ] || die "the note is empty"
  printf '%s\n' "$content" | write_record "$path"
  printf 'note saved: %s\n' "$path"
}

cmd_note_show() {
  local dir path
  dir=$(round_dir "${1:-}")
  shift
  path=$(note_file "$dir" "$@")
  [ -s "$path" ] || die "no note for this session in this round"
  cat "$path"
}

# Prints the session's entry: the round's expected roster first, then the live
# roster, then a minimal entry built from the arguments.
lookup_entry() {
  local dir=$1 harness=$2 session=$3 entry
  entry=$(jq -c --arg h "$harness" --arg s "$session" \
    '.expected | map(select(.harness == $h and .sessionId == $s)) | first // empty' "$dir/round.json")
  if [ -z "$entry" ]; then
    entry=$(jq -nc --argjson a "$(claude_roster)" --argjson b "$(opencode_roster)" \
      --arg h "$harness" --arg s "$session" \
      '$a + $b | map(select(.harness == $h and .sessionId == $s)) | first // empty')
  fi
  if [ -z "$entry" ]; then
    warn "session not in any roster; using the current directory as its launch directory"
    entry=$(jq -nc --arg h "$harness" --arg s "$session" --arg cwd "$PWD" \
      '{harness: $h, sessionId: $s, name: $s, cwd: $cwd, kind: "interactive", status: "unknown", handle: null, source: "self"}')
  fi
  printf '%s\n' "$entry"
}

# Writes stdin to the target atomically, so a reader never sees half a record.
write_record() {
  local target=$1 tmp
  tmp=$(mktemp "$target.XXXXXX")
  cat >"$tmp"
  mv "$tmp" "$target"
}

has_control() {
  [[ $1 == *[[:cntrl:]]* ]]
}

cmd_ready() {
  local dir key note entry resolved
  parse_opts "$@"
  dir=$(round_dir "${POS[0]:-}")
  case $OPT_STATE in
    mid-task | waiting | idle) ;;
    *) die "--state must be mid-task, waiting, or idle" ;;
  esac
  resolve_self
  need_self
  if resolved=$(resolve_session "$dir" "$SELF_HARNESS" "$SELF_ID" 2>/dev/null); then
    SELF_ID=$resolved
  fi
  if [ -n "$OPT_CWD" ]; then
    [[ $OPT_CWD == /* ]] || die "--cwd must be an absolute path"
    has_control "$OPT_CWD" && die "--cwd holds a control character"
  fi
  if [ -n "$OPT_RESUME" ]; then
    has_control "$OPT_RESUME" && die "--resume-cmd holds a control character"
    case $SELF_HARNESS in
      claude | opencode)
        warn "ignoring --resume-cmd: the helper builds the command for $SELF_HARNESS"
        OPT_RESUME=""
        ;;
    esac
  fi
  key=$(session_key "$SELF_HARNESS" "$SELF_ID")
  note="$dir/notes/$key.md"
  [ -s "$note" ] || die "write the restart note first (restart-ledger.sh note ${POS[0]})"
  entry=$(lookup_entry "$dir" "$SELF_HARNESS" "$SELF_ID")
  jq -n \
    --argjson e "$entry" \
    --arg phase "$OPT_STATE" \
    --arg cwd "$OPT_CWD" \
    --arg resume "$OPT_RESUME" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '$e
     + (if $cwd != "" then {cwd: $cwd} else {} end)
     + {outcome: "ready", phase: $phase, resume: (if $resume != "" then $resume else null end), readyAt: $at}' |
    write_record "$dir/ready/$key.json"
  printf 'ready: %s (%s)\n' "$(jq -r .name <<<"$entry")" "$OPT_STATE"
}

cmd_skip() {
  local dir harness session key target entry tmp rc=0 resolved
  parse_opts "$@"
  dir=$(round_dir "${POS[0]:-}")
  harness=${POS[1]:-}
  session=${POS[2]:-}
  [ -n "$harness" ] && [ -n "$session" ] || die "usage: skip ROUND HARNESS SESSION --reason TEXT"
  [ -n "$OPT_REASON" ] || die "--reason is required"
  has_control "$OPT_REASON" && die "--reason holds a control character"
  resolved=$(resolve_session "$dir" "$harness" "$session") || rc=$?
  if [ "$rc" -eq 0 ]; then
    session=$resolved
    entry=$(lookup_entry "$dir" "$harness" "$session")
  elif [ "$rc" -eq 2 ]; then
    die "give a longer id, or the id itself"
  elif [ "$OPT_FORCE" -eq 1 ]; then
    entry=$(jq -nc --arg h "$harness" --arg s "$session" --arg cwd "$OPT_CWD" \
      '{harness: $h, sessionId: $s, name: $s, cwd: (if $cwd != "" then $cwd else null end), kind: "interactive", status: "unknown", handle: null, source: "manual"}')
  else
    die "no session '$session' in this round for harness $harness (pass --force to record it anyway)"
  fi
  key=$(session_key "$harness" "$session")
  target="$dir/ready/$key.json"
  tmp=$(mktemp "$target.XXXXXX")
  jq -n --argjson e "$entry" --arg reason "$OPT_REASON" \
    '$e + {outcome: "skipped", reason: $reason}' >"$tmp"
  # A ready record always wins. Create the file only if none exists (ln fails
  # when a ready record lands first); replace only an earlier skip.
  if [ -e "$target" ]; then
    if jq -e '.outcome == "ready"' "$target" >/dev/null 2>&1; then
      rm -f "$tmp"
      echo "already ready; skip ignored"
      return 0
    fi
    mv "$tmp" "$target"
  elif ln "$tmp" "$target" 2>/dev/null; then
    rm -f "$tmp"
  else
    rm -f "$tmp"
    echo "already ready; skip ignored"
    return 0
  fi
  printf 'skipped: %s (%s)\n' "$(jq -r .name <<<"$entry")" "$OPT_REASON"
}

# --- states, status, wait, commands -----------------------------------------------

# One object per session: the expected roster plus any session that reported in
# unexpectedly, each with .state of ready, skipped, exited, or pending. A pending
# Claude session that left the live roster is exited, and so is a pending
# OpenCode session whose terminal process is gone. $1 is the round directory,
# $2 the claude_live output.
session_states() {
  local dir=$1 live=$2 records dead p
  records=$(find "$dir/ready" -type f -name '*.json' -exec cat {} + | jq -sc .)
  dead=$(
    for p in $(jq -r '.expected[] | select(.harness == "opencode" and .pid != null) | .pid' "$dir/round.json"); do
      kill -0 "$p" 2>/dev/null || echo "$p"
    done | jq -R 'tonumber' | jq -sc .
  )
  jq -nc \
    --slurpfile round "$dir/round.json" \
    --argjson records "${records:-[]}" \
    --argjson live "$live" \
    --argjson dead "${dead:-[]}" '
    def skey: ((.harness // "") + "-" + (.sessionId // "")) | gsub("[^A-Za-z0-9._-]"; "_");
    $round[0].expected as $exp
    | ($exp | map(skey)) as $expKeys
    | ($records | map({key: skey, value: .}) | from_entries) as $by
    | ($exp + ($records | map(select(skey as $k | ($expKeys | any(. == $k)) | not))))
    | map(
        . as $e
        | ($by[$e | skey] // null) as $r
        | ($e + ($r // {}))
        | .state = (
            if $r != null then $r.outcome
            elif $live != null and .harness == "claude" and ($live | any(. == $e.sessionId) | not) then "exited"
            elif .harness == "opencode" and (.pid // null) != null and ($dead | any(. == $e.pid)) then "exited"
            else "pending"
            end)
        | .detail = (
            if $r == null then null
            elif $r.outcome == "ready" then $r.phase
            else $r.reason
            end))'
}

# jq helpers for the printed output. `ordered` puts confirmed sessions first,
# keeping the roster order otherwise; status and commands use the same order.
ORDER_JQ='
  def ordered: sort_by(if .state == "ready" then 0 else 1 end);
'

print_status() {
  jq -r "$JQ_COMMON$ORDER_JQ"'
    ordered | .[]
    | [.state, .harness, .name, .sessionId, (.source // ""), ((.detail // "") | clean)] | @tsv' <<<"$1" |
    awk -F'\t' '{ printf "%-8s %-9s %-26s %s  [%s]%s\n", $1, $2, $3, $4, $5, ($6 != "" ? "  (" $6 ")" : "") }'
}

cmd_status() {
  local dir
  dir=$(round_dir "${1:-}")
  print_status "$(session_states "$dir" "$(claude_live)")"
}

cmd_wait() {
  local dir states live=null last=-1000000 start=$SECONDS pending
  parse_opts "$@"
  dir=$(round_dir "${POS[0]:-}")
  while :; do
    if [ $((SECONDS - last)) -ge "$ROSTER_EVERY" ]; then
      live=$(claude_live)
      last=$SECONDS
    fi
    states=$(session_states "$dir" "$live")
    pending=$(jq '[.[] | select(.state == "pending")] | length' <<<"$states")
    if [ "$pending" -eq 0 ]; then
      print_status "$states"
      return 0
    fi
    if [ $((SECONDS - start)) -ge "$OPT_TIMEOUT" ]; then
      print_status "$states"
      warn "timed out after ${OPT_TIMEOUT}s with $pending session(s) still pending"
      return 3
    fi
    sleep "$POLL"
  done
}

# A value is left bare when it is safe in a shell and does not start with - or =
# (zsh expands =word), and is quoted with @sh otherwise. Claude and OpenCode
# commands are always built here, from a launch directory that must be absolute;
# only another harness may bring its own command.
# shellcheck disable=SC2016
COMMANDS_JQ='
  def sh: if test("^[A-Za-z0-9_./:@%+,][A-Za-z0-9_./:@%+=,-]*$") then . else @sh end;
  def hascwd: (.cwd | type) == "string" and (.cwd | startswith("/"));
  def builtin: .harness == "claude" or .harness == "opencode";
  def resume:
    if .harness == "claude" then
      if hascwd then "cd \(.cwd | sh) && claude \(if .kind == "background" then "--bg " else "" end)--resume \(.sessionId | sh) \($prompt | sh)" else null end
    elif .harness == "opencode" then
      if hascwd then "cd \(.cwd | sh) && opencode -s \(.sessionId | sh) --prompt \($prompt | sh)" else null end
    elif (.resume // null) != null then .resume
    else null
    end;
'

cmd_commands() {
  local dir round=${1:-} states prompt
  dir=$(round_dir "$round")
  states=$(session_states "$dir" "$(claude_live)")
  prompt="Use the restart-procedure skill to resume from round $round."

  # Reference file: each command under a comment naming its session. It is not
  # a script; nothing runs it.
  jq -r --arg prompt "$prompt" "$JQ_COMMON$ORDER_JQ$COMMANDS_JQ"'
    ordered | .[] | select(resume != null)
    | "# \(.name | tostring | clean) [\(.state)\(if .detail then ": " + (.detail | tostring | clean) else "" end)]\n\(resume)"' <<<"$states" >"$dir/resume.txt"

  # Stdout: bare commands only. A trailing "# ..." would reach the program as
  # arguments in a zsh that has interactive_comments off.
  jq -r --arg prompt "$prompt" "$JQ_COMMON$ORDER_JQ$COMMANDS_JQ"'
    ordered | .[] | resume | select(. != null)' <<<"$states"

  jq -r --arg prompt "$prompt" "$JQ_COMMON$ORDER_JQ$COMMANDS_JQ"'
    ordered | .[]
    | (.name | tostring | clean) as $n
    | if resume == null then
        "no resume command: \($n) (\(.harness) \(.sessionId | tostring | clean))\(if builtin and (hascwd | not) then ", no launch directory" else "" end)"
      elif .state != "ready" then
        "not confirmed: \($n): \(
          if .state == "skipped" then "skipped, " + ((.detail // "no reason") | tostring | clean)
          elif .state == "exited" then "exited before reporting ready"
          else "no ready report"
          end)"
      elif (builtin | not) then
        "custom command from \($n): review it before you run it"
      else empty
      end' <<<"$states" >&2
}

# --- dispatch ------------------------------------------------------------------

main() {
  local sub=${1:-help}
  [ $# -eq 0 ] || shift
  case $sub in
    roster) cmd_roster "$@" ;;
    begin) cmd_begin "$@" ;;
    notify-opencode) cmd_notify_opencode "$@" ;;
    note) cmd_note "$@" ;;
    note-path) cmd_note_path "$@" ;;
    note-show) cmd_note_show "$@" ;;
    ready) cmd_ready "$@" ;;
    skip) cmd_skip "$@" ;;
    status) cmd_status "$@" ;;
    wait) cmd_wait "$@" ;;
    commands) cmd_commands "$@" ;;
    help | -h | --help) usage ;;
    *) die "unknown subcommand: $sub (try --help)" ;;
  esac
}

main "$@"
