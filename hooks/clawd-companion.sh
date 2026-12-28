#!/usr/bin/env bash
# Claude Code hook dispatcher for the Clawd desktop companion. Registered on
# SessionStart/SessionEnd/UserPromptSubmit/PreToolUse/Stop/Notification/
# SubagentStart/SubagentStop.
# Launches/quits the companion app based on how many Claude Code sessions are
# currently open —
# tracked as one marker file per session_id (not a raw counter), so a
# duplicate or missed event can't drift the count out of sync — and pushes
# mood changes by writing a small state file the app watches for.
set -euo pipefail

CREATURE_DIR="$HOME/.claude/creature"
SESSIONS_DIR="$CREATURE_DIR/sessions"
PROJECT_DIR="$HOME/Library/Mobile Documents/com~apple~CloudDocs/Projects/clawd-companion"
APP_BUNDLE="$PROJECT_DIR/build/ClawdCompanion.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/ClawdCompanion"
LOG_FILE="$CREATURE_DIR/companion.log"

mkdir -p "$SESSIONS_DIR"

PAYLOAD="$(cat)"

# Hooks run without nvm's shell setup, so `node` is often not on PATH. Fall
# back to the newest nvm-installed version (or Homebrew) before giving up.
NODE_BIN="$(command -v node 2>/dev/null || true)"
if [ -z "$NODE_BIN" ]; then
  # Highest installed nvm version (version sort, not alphabetical, so v24
  # beats v8).
  NODE_BIN="$(ls -d "$HOME"/.nvm/versions/node/*/bin/node 2>/dev/null | sort -V | tail -n 1 || true)"
fi
if [ -z "$NODE_BIN" ]; then
  for cand in /opt/homebrew/bin/node /usr/local/bin/node; do
    if [ -x "$cand" ]; then NODE_BIN="$cand"; break; fi
  done
fi
if [ -z "$NODE_BIN" ]; then
  echo "clawd-companion.sh: node not found" >>"$LOG_FILE"
  exit 0
fi

PARSED="$(printf '%s' "$PAYLOAD" | "$NODE_BIN" -e '
  let d = "";
  process.stdin.on("data", c => d += c);
  process.stdin.on("end", () => {
    let p;
    try { p = JSON.parse(d); } catch { p = {}; }
    console.log(p.hook_event_name || "");
    console.log(p.session_id || "");
    console.log(p.tool_name || "");
    console.log(p.permission_mode || "");
    console.log(p.notification_type || "");
    console.log(p.agent_id || "");
    console.log(p.source || "");
  });
' 2>>"$LOG_FILE")"

EVENT="$(printf '%s\n' "$PARSED" | sed -n '1p')"
SESSION_ID="$(printf '%s\n' "$PARSED" | sed -n '2p')"
TOOL_NAME="$(printf '%s\n' "$PARSED" | sed -n '3p')"
PERMISSION_MODE="$(printf '%s\n' "$PARSED" | sed -n '4p')"
NOTIFICATION_TYPE="$(printf '%s\n' "$PARSED" | sed -n '5p')"
AGENT_ID="$(printf '%s\n' "$PARSED" | sed -n '6p')"
START_SOURCE="$(printf '%s\n' "$PARSED" | sed -n '7p')"
[ -z "$SESSION_ID" ] && SESSION_ID="unknown"
# The id becomes part of file paths (including rm -rf targets), so keep it to
# filename-safe characters. Real ids are UUIDs and pass through unchanged.
SESSION_ID="${SESSION_ID//[^A-Za-z0-9_-]/_}"

# The hook script's own parent process is the actual long-lived `claude` CLI
# process for this session (confirmed via ps: PreToolUse's $PPID resolves
# straight to the `claude --resume=<session_id> ...` process, not some
# intermediate shell) -- recorded so the app can tell a session file left
# behind by a crash/force-quit (SessionEnd never fires) from one still
# genuinely in progress, instead of trusting the file's mere existence
# forever.
SESSION_PID="$PPID"

# permission_mode is a common field on every hook event (not tied to a
# specific tool), so this reflects whether we're *currently* in plan mode
# regardless of which tool (if any) is running -- plan mode spans many tool
# calls between EnterPlanMode and ExitPlanMode, not just one.
PLANNING="false"
[ "$PERMISSION_MODE" = "plan" ] && PLANNING="true"

# Subagents currently running for this session, tracked as one marker file
# per agent_id (written on SubagentStart, removed on SubagentStop) for the
# same drift-proofing reason sessions are. Markers older than two hours are
# pruned on every count, so an agent that was killed without a SubagentStop
# can't leave the orbiting helpers spinning forever.
AGENTS_DIR="$CREATURE_DIR/agents/$SESSION_ID"
count_agents() {
  [ -d "$AGENTS_DIR" ] || { echo 0; return; }
  find "$AGENTS_DIR" -type f -mmin +120 -delete 2>/dev/null || true
  find "$AGENTS_DIR" -type f 2>/dev/null | wc -l | tr -d ' '
}
AGENT_COUNT="$(count_agents)"

# Maps a tool name to the mood it should show while that tool runs.
mood_for_tool() {
  case "$1" in
    Artifact|mcp__claude-artifacts__publish_*|mcp__claude-artifacts__edit_version|mcp__claude-artifacts__create_from_type)
      echo "creating" ;;
    Edit|Write|NotebookEdit) echo "typing" ;;
    Read|Grep|Glob|WebFetch|WebSearch) echo "inspecting" ;;
    *) echo "working" ;;
  esac
}

# Maps a tool name to which dock app Clawd should walk to while it runs.
# Unmapped tools clear the target so Clawd resumes idle-wandering.
target_for_tool() {
  case "$1" in
    Bash) echo "terminal" ;;
    Read|Grep|Glob|Write|Edit|NotebookEdit) echo "finder" ;;
    WebFetch|WebSearch) echo "browser" ;;
    *) echo "" ;;
  esac
}

# One state file per session, named for its session_id. The file's
# existence is what tells the app this session is live -- it spawns a
# color-tinted companion per file and despawns when the file goes away -- and
# its contents are that session's own mood, so concurrent sessions animate
# independently instead of clobbering one shared state file.
#
# Written to a temp file and moved into place: the app watches this
# directory, and a partially-written file would otherwise be read as
# malformed JSON and dropped.
write_state() {
  # Unique per run ($$): parallel tool calls fire several hooks for the same
  # session at once, and with a shared temp name one run's mv took the file
  # out from under another's, failing that hook and dropping its update.
  local tmp="$SESSIONS_DIR/.$SESSION_ID.$$.tmp"
  printf '{"state":"%s","target":"%s","planning":%s,"agents":%s,"pid":%s}' "$1" "${2:-}" "$PLANNING" "$AGENT_COUNT" "$SESSION_PID" > "$tmp"
  mv -f "$tmp" "$SESSIONS_DIR/$SESSION_ID.json"
}

# Rewrites the state file after the agent count changed, keeping whatever
# the session was already doing. Every write bumps the app's mood event, and
# celebrating/needsAttention/waving trigger alerts or a re-flash, so those
# are never replayed from here -- they become "delegating" (or idle once the
# last agent is gone) instead.
refresh_for_agent_change() {
  local file="$SESSIONS_DIR/$SESSION_ID.json" cur="idle" tgt=""
  if [ -f "$file" ]; then
    cur="$(sed -n 's/.*"state":"\([^"]*\)".*/\1/p' "$file")"
    tgt="$(sed -n 's/.*"target":"\([^"]*\)".*/\1/p' "$file")"
  fi
  case "$cur" in
    celebrating|needsAttention|waving|idle|delegating|"")
      if [ "$AGENT_COUNT" -gt 0 ]; then cur="delegating"; else cur="idle"; fi
      tgt=""
      ;;
  esac
  write_state "$cur" "$tgt"
}

launch_app_if_needed() {
  if [ -x "$APP_BIN" ] && ! pgrep -f "$APP_BIN" >/dev/null 2>&1; then
    open -g "$APP_BUNDLE" >>"$LOG_FILE" 2>&1
  fi
}

case "$EVENT" in
  SessionStart)
    # Creating the file is what spawns this session's companion; "waving"
    # gives it a hello animation, which the app auto-reverts to idle a
    # couple of seconds after rendering.
    #
    # Compaction also fires SessionStart, usually mid-turn: that's the same
    # session carrying on, so keep its mood and its running subagents.
    if [ "$START_SOURCE" != "compact" ] || [ ! -f "$SESSIONS_DIR/$SESSION_ID.json" ]; then
      rm -rf "$AGENTS_DIR"
      AGENT_COUNT=0
      write_state "waving"
    fi
    ;;
  SessionEnd)
    # Removing the file despawns just this session's companion. The app
    # quits itself once the last one is gone, so there's no separate
    # "everyone out" signal to send.
    rm -f "$SESSIONS_DIR/$SESSION_ID.json" "$SESSIONS_DIR/.$SESSION_ID."*tmp
    rm -rf "$AGENTS_DIR"
    ;;
  SubagentStart)
    if [ -n "$AGENT_ID" ]; then
      mkdir -p "$AGENTS_DIR"
      : > "$AGENTS_DIR/${AGENT_ID//[^A-Za-z0-9_-]/_}"
      AGENT_COUNT="$(count_agents)"
    fi
    refresh_for_agent_change
    ;;
  SubagentStop)
    if [ -n "$AGENT_ID" ]; then
      rm -f "$AGENTS_DIR/${AGENT_ID//[^A-Za-z0-9_-]/_}"
      AGENT_COUNT="$(count_agents)"
    fi
    refresh_for_agent_change
    ;;
  UserPromptSubmit)
    write_state "thinking"
    ;;
  PreToolUse)
    if [ "$TOOL_NAME" = "ExitPlanMode" ]; then
      # ExitPlanMode means Claude just finished a plan and is presenting it
      # for approval -- a real "come look at this" moment, not generic tool
      # activity. Falling through to mood_for_tool's default ("working")
      # left this looking like ordinary background work, so the idle/
      # unfocused jump-for-attention fallback fired instead of a flash once
      # mood drifted back to idle -- no Notification event covers "plan is
      # awaiting your approval" the way it covers a permission prompt.
      write_state "needsAttention"
    else
      write_state "$(mood_for_tool "$TOOL_NAME")" "$(target_for_tool "$TOOL_NAME")"
    fi
    ;;
  PostToolUse|PostToolUseFailure)
    # A permission prompt's Notification arrives *after* that tool's
    # PreToolUse, and approving it fires no hook of its own -- so without
    # this, the needsAttention flash kept going through the approved tool's
    # whole run, until the next tool or Stop. Only clears that case; every
    # other mood is left alone so normal walks/animations are unaffected.
    cur_file="$SESSIONS_DIR/$SESSION_ID.json"
    if [ -f "$cur_file" ] && grep -q '"state":"needsAttention"' "$cur_file"; then
      write_state "working"
    fi
    ;;
  Stop)
    # The main turn ended, but subagents (typically background ones) may
    # still be running -- Claude isn't actually done, so no completion
    # alert yet. The turn that follows once they report back ends with its
    # own Stop, which celebrates.
    if [ "$AGENT_COUNT" -gt 0 ]; then
      write_state "delegating"
    else
      write_state "celebrating"
    fi
    ;;
  Interrupt|StopFailure)
    # The turn ended without a Stop: Esc, or an API error. Without these the
    # last mood (hammering, thinking) kept playing until the next prompt.
    # Nothing finished, so no celebration.
    if [ "$AGENT_COUNT" -gt 0 ]; then
      write_state "delegating"
    else
      write_state "idle"
    fi
    ;;
  Notification)
    # Only the types that actually wait on the user should make Clawd flash
    # and head back to the editor. The rest (auth_success, agent_completed,
    # elicitation_complete, ...) are informational, and more get added over
    # time, so this lists what counts. Empty: versions that sent no type.
    case "$NOTIFICATION_TYPE" in
      permission_prompt|idle_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input|quota_auto_resume_stale|"")
        write_state "needsAttention" ;;
    esac
    ;;
esac

# Relaunch on any event that left a live session behind, not just
# SessionStart. The app now exits on its own once the last session file is
# gone, so a session that outlives one of those exits (or a crash, or a
# manual Quit) would otherwise never get its companion back.
if [ "$EVENT" != "SessionEnd" ]; then
  launch_app_if_needed
fi

exit 0
