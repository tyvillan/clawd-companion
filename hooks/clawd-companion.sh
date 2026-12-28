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
# A mascot must never get in Claude Code's way: any failure below would show
# up there as a hook error, and exit status 2 would even block the tool call.
trap 'exit 0' EXIT

CREATURE_DIR="$HOME/.claude/creature"
SESSIONS_DIR="$CREATURE_DIR/sessions"
PROJECT_DIR="$HOME/Library/Mobile Documents/com~apple~CloudDocs/Projects/clawd-companion"
APP_BUNDLE="$PROJECT_DIR/build/ClawdCompanion.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/ClawdCompanion"
LOG_FILE="$CREATURE_DIR/companion.log"

mkdir -p "$SESSIONS_DIR"

PAYLOAD="$(cat)"

# Hooks run without nvm's shell setup, so `node` is often not on PATH. Fall
# back to the newest nvm-installed version (or Homebrew).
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

PARSE_JS='
  function fields(d) {
    let p;
    try { p = JSON.parse(d) || {}; } catch (e) { p = {}; }
    // Stop lists what is still running in the background. Blank when the
    // field is missing (older versions), so that never reads as "none".
    const agentish = ["subagent", "teammate", "workflow"];
    const running = Array.isArray(p.background_tasks)
      ? String(p.background_tasks.filter(t => t && agentish.includes(t.type)).length) : "";
    return [p.hook_event_name, p.session_id, p.tool_name, p.permission_mode, p.notification_type,
      p.agent_id, p.source, p.agent_type, running].map(v => v || "").join("\n");
  }
'
if [ -n "$NODE_BIN" ]; then
  PARSED="$(printf '%s' "$PAYLOAD" | "$NODE_BIN" -e "$PARSE_JS"'
    let d = "";
    process.stdin.on("data", c => d += c);
    process.stdin.on("end", () => console.log(fields(d)));
  ' 2>>"$LOG_FILE")"
else
  # Claude Code doesn't need Node, so plenty of Macs have none. macOS can run
  # the same JavaScript itself, just a little slower.
  PARSED="$(printf '%s' "$PAYLOAD" | /usr/bin/osascript -l JavaScript -e "$PARSE_JS"'
    ObjC.import("Foundation");
    const input = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
    fields(ObjC.unwrap($.NSString.alloc.initWithDataEncoding(input, $.NSUTF8StringEncoding)) || "");
  ' 2>>"$LOG_FILE")"
fi

EVENT="$(printf '%s\n' "$PARSED" | sed -n '1p')"
SESSION_ID="$(printf '%s\n' "$PARSED" | sed -n '2p')"
TOOL_NAME="$(printf '%s\n' "$PARSED" | sed -n '3p')"
PERMISSION_MODE="$(printf '%s\n' "$PARSED" | sed -n '4p')"
NOTIFICATION_TYPE="$(printf '%s\n' "$PARSED" | sed -n '5p')"
AGENT_ID="$(printf '%s\n' "$PARSED" | sed -n '6p')"
START_SOURCE="$(printf '%s\n' "$PARSED" | sed -n '7p')"
AGENT_TYPE="$(printf '%s\n' "$PARSED" | sed -n '8p')"
BACKGROUND_AGENTS="$(printf '%s\n' "$PARSED" | sed -n '9p')"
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
# Bundle id of the app the session was started from (macOS hands it down to
# child processes). Only needed where that app isn't an ancestor of the session,
# such as iTerm and tmux.
HOST_APP="${__CFBundleIdentifier:-}"
HOST_APP="${HOST_APP//[^A-Za-z0-9._-]/}"

# permission_mode isn't tied to a specific tool, so this reflects whether
# we're *currently* in plan mode regardless of which tool (if any) is running
# -- plan mode spans many tool calls between EnterPlanMode and ExitPlanMode,
# not just one. Some events (Notification, SubagentStart, StopFailure) don't
# carry the field at all: that says nothing about the mode, so keep the last
# known one rather than dropping the blueprint mid-plan.
PLANNING="false"
if [ "$PERMISSION_MODE" = "plan" ]; then
  PLANNING="true"
elif [ -z "$PERMISSION_MODE" ] && grep -qs '"planning":true' "$SESSIONS_DIR/$SESSION_ID.json"; then
  PLANNING="true"
fi

# Subagents currently running for this session, tracked as one marker file
# per agent_id (written on SubagentStart, removed on SubagentStop) for the
# same drift-proofing reason sessions are. Markers older than two hours are
# pruned on every count, so an agent that was killed without a SubagentStop
# can't leave the orbiting helpers spinning forever.
AGENTS_DIR="$CREATURE_DIR/agents/$SESSION_ID"
count_agents() {
  [ -d "$AGENTS_DIR" ] || { echo 0; return; }
  find "$AGENTS_DIR" -type f -mmin +120 -delete 2>/dev/null || true
  # A parallel run may remove the directory at any point (Stop, Interrupt).
  { find "$AGENTS_DIR" -type f 2>/dev/null || true; } | wc -l | tr -d ' '
}
# Marks AGENT_ID as running. The built-in web-fetch agent is skipped: Claude
# Code doesn't run our SubagentStop for it, so its marker would never go away
# and every later Stop would look like work was still going on.
mark_agent() {
  if [ -n "$AGENT_ID" ] && [ "$AGENT_TYPE" != "web-fetch" ]; then
    mkdir -p "$AGENTS_DIR" 2>/dev/null || true
    { : > "$AGENTS_DIR/${AGENT_ID//[^A-Za-z0-9_-]/_}"; } 2>/dev/null || true
  fi
}
AGENT_COUNT="$(count_agents)"

# Who is waiting on the user: one marker per asker, "main" or an agent id. An
# agent working alongside must not end the flash for somebody else's prompt.
# Known for questions and plans from PreToolUse, and for permission prompts
# from PermissionRequest (if that's registered). With no marker, anything that
# happens next ends the flash.
ASKING_DIR="$CREATURE_DIR/asking/$SESSION_ID"
ASKER="${AGENT_ID//[^A-Za-z0-9_-]/_}"
ASKER="${ASKER:-main}"
mark_asking() {
  mkdir -p "$ASKING_DIR" 2>/dev/null || true
  { : > "$ASKING_DIR/$ASKER"; } 2>/dev/null || true
}
done_asking() { rm -f "$ASKING_DIR/$ASKER" 2>/dev/null || true; }
is_flashing() { grep -qs '"state":"needsAttention"' "$SESSIONS_DIR/$SESSION_ID.json"; }
# True while a prompt from someone other than this event's sender is showing.
other_prompt_waiting() {
  is_flashing && [ -n "$(ls -A "$ASKING_DIR" 2>/dev/null || true)" ]
}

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
  # "event" names what happened. A quiet write (third argument) repeats the
  # last one: the app then updates what it shows without alerting or walking
  # again. An id rather than a flag, because the app only sees the latest
  # write: a flag set right after a real event used to hide that event.
  local event=""
  if [ "${3:-false}" = "true" ]; then
    event="$(sed -n 's/.*"event":"\([^"]*\)".*/\1/p' "$SESSIONS_DIR/$SESSION_ID.json" 2>/dev/null || true)"
  fi
  printf '{"state":"%s","target":"%s","planning":%s,"agents":%s,"event":"%s","host":"%s","pid":%s}' "$1" "${2:-}" "$PLANNING" "$AGENT_COUNT" "${event:-$$-$RANDOM}" "$HOST_APP" "$SESSION_PID" > "$tmp"
  mv -f "$tmp" "$SESSIONS_DIR/$SESSION_ID.json"
}

# Rewrites the state file after the agent count changed, keeping whatever
# the session was already doing. Every write bumps the app's mood event, and
# celebrating/waving would replay their animation or alert, so those become
# "delegating" (or idle once the last agent is gone) instead. needsAttention
# stays, written quietly: a prompt is still waiting on the user, whatever a
# parallel agent just did.
refresh_for_agent_change() {
  local file="$SESSIONS_DIR/$SESSION_ID.json" cur="idle" tgt=""
  if [ -f "$file" ]; then
    cur="$(sed -n 's/.*"state":"\([^"]*\)".*/\1/p' "$file" 2>/dev/null || true)"
    tgt="$(sed -n 's/.*"target":"\([^"]*\)".*/\1/p' "$file" 2>/dev/null || true)"
  fi
  case "$cur" in
    needsAttention)
      write_state "$cur" "" true
      return
      ;;
    celebrating|waving|idle|delegating|"")
      if [ "$AGENT_COUNT" -gt 0 ]; then cur="delegating"; else cur="idle"; fi
      write_state "$cur"
      return
      ;;
  esac
  write_state "$cur" "$tgt" true
}

launch_app_if_needed() {
  # By process name, so a copy running from anywhere counts.
  if pgrep -x ClawdCompanion >/dev/null 2>&1; then return 0; fi
  # Never fail the hook over this: Claude Code shows that as an error.
  if [ -x "$APP_BIN" ]; then
    open -g "$APP_BUNDLE" --args --from-hook >>"$LOG_FILE" 2>&1 || true
  elif [ "$EVENT" = "SessionStart" ] || [ "$EVENT" = "UserPromptSubmit" ]; then
    # A downloaded copy, or a clone kept elsewhere: let macOS find it. Not on
    # every tool call, since there may be no copy at all.
    open -g -b com.tyvillan.clawdcompanion --args --from-hook >/dev/null 2>&1 || true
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
      rm -rf "$AGENTS_DIR" 2>/dev/null || true
      rm -rf "$ASKING_DIR" 2>/dev/null || true
      AGENT_COUNT=0
      PLANNING="false"
      [ "$PERMISSION_MODE" = "plan" ] && PLANNING="true"
      write_state "waving"
    fi
    ;;
  SessionEnd)
    # Removing the file despawns just this session's companion. The app
    # quits itself once the last one is gone, so there's no separate
    # "everyone out" signal to send.
    rm -f "$SESSIONS_DIR/$SESSION_ID.json" "$SESSIONS_DIR/.$SESSION_ID."*tmp
    rm -rf "$AGENTS_DIR" "$ASKING_DIR" 2>/dev/null || true
    ;;
  SubagentStart)
    mark_agent
    AGENT_COUNT="$(count_agents)"
    refresh_for_agent_change
    ;;
  SubagentStop)
    # Only agents that were counted. Claude Code also fires this for its own
    # internal helpers (prompt suggestions, /btw), typically right after a
    # Stop, which used to cut the celebration off.
    marker="$AGENTS_DIR/$ASKER"
    if [ -n "$AGENT_ID" ] && [ -f "$marker" ]; then
      rm -f "$marker"
      AGENT_COUNT="$(count_agents)"
      if [ -f "$ASKING_DIR/$ASKER" ]; then
        # It was the one asking, so the prompt went with it.
        done_asking
        if is_flashing && ! other_prompt_waiting; then
          if [ "$AGENT_COUNT" -gt 0 ]; then write_state "delegating"; else write_state "idle"; fi
          exit 0
        fi
      fi
      refresh_for_agent_change
    fi
    ;;
  UserPromptSubmit)
    done_asking
    write_state "thinking"
    ;;
  PreToolUse)
    # A tool call from inside a subagent proves it's running: this restores
    # one an interrupt cleared, and keeps a long one from ageing out.
    if [ -n "$AGENT_ID" ]; then
      mark_agent
      AGENT_COUNT="$(count_agents)"
    fi
    done_asking
    if [ "$TOOL_NAME" = "ExitPlanMode" ] || [ "$TOOL_NAME" = "AskUserQuestion" ]; then
      # ExitPlanMode means Claude just finished a plan and is presenting it
      # for approval -- a real "come look at this" moment, not generic tool
      # activity. Falling through to mood_for_tool's default ("working")
      # left this looking like ordinary background work, so the idle/
      # unfocused jump-for-attention fallback fired instead of a flash once
      # mood drifted back to idle -- no Notification event covers "plan is
      # awaiting your approval" the way it covers a permission prompt.
      # AskUserQuestion is the same: he hammered away while Claude was in
      # fact stopped, waiting for an answer.
      mark_asking
      write_state "needsAttention"
    elif other_prompt_waiting; then
      write_state "needsAttention" "" true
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
    done_asking
    if is_flashing && ! other_prompt_waiting; then
      write_state "working"
    fi
    ;;
  PermissionRequest)
    # Only remembers who is asking. The flash waits for the Notification, so
    # a prompt answered within a few seconds doesn't set it off. Prints
    # nothing: output here would be read as a decision on the request.
    mark_asking
    ;;
  Stop)
    # The main turn ended, but subagents (typically background ones) may
    # still be running -- Claude isn't actually done, so no completion
    # alert yet. The turn that follows once they report back ends with its
    # own Stop, which celebrates. Claude Code's own list settles it: an
    # agent that was killed fires no SubagentStop, and its leftover marker
    # would otherwise block every celebration for two hours.
    if [ "$BACKGROUND_AGENTS" = "0" ]; then
      rm -rf "$AGENTS_DIR" 2>/dev/null || true
      rm -rf "$ASKING_DIR" 2>/dev/null || true
      AGENT_COUNT=0
    fi
    done_asking
    if other_prompt_waiting; then
      write_state "needsAttention" "" true
    elif [ "$AGENT_COUNT" -gt 0 ]; then
      write_state "delegating"
    else
      write_state "celebrating"
    fi
    ;;
  Interrupt)
    # Esc also kills the agents the turn was waiting on, without a
    # SubagentStop for them. Any that do live on (background ones) are marked
    # again by their next tool call.
    rm -rf "$AGENTS_DIR" "$ASKING_DIR" 2>/dev/null || true
    AGENT_COUNT=0
    write_state "idle"
    ;;
  StopFailure)
    # An API error ended the turn without a Stop. Without this (and Interrupt
    # above) the last mood kept playing until the next prompt.
    # Nothing finished, so no celebration.
    done_asking
    if [ "$AGENT_COUNT" -gt 0 ]; then
      write_state "delegating"
    else
      write_state "idle"
    fi
    ;;
  Notification)
    # Only the types that actually wait on the user should make Clawd flash
    # and head back to the editor. The rest (auth_success, agent_completed,
    # ...) are informational, and more get added over
    # time, so this lists what counts. Empty: versions that sent no type.
    case "$NOTIFICATION_TYPE" in
      permission_prompt|idle_prompt|elicitation_dialog|elicitation_url_dialog|agent_needs_input|quota_auto_resume_stale|"")
        write_state "needsAttention" ;;
      elicitation_complete|elicitation_response)
        # The form was filled in; its tool may still run for a long while.
        if is_flashing && ! other_prompt_waiting; then write_state "working"; fi ;;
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
