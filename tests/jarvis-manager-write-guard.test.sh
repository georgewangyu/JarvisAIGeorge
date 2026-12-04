#!/usr/bin/env bash
# tests/jarvis-manager-write-guard.test.sh - unit tests for the Jarvis manager
# write guard (bin/jarvis-manager-write-guard.sh): MCP writes are denied, reads
# and non-MCP tools pass, the word list is editable, the guard can be off, the
# self-DM rule lets only an exact tool posting to an exact channel_id through,
# and the tracked Codex hook entry wires it for the Codex manager session.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT=$(fm_test_tmproot jarvis-write-guard-tests)
GUARD="$ROOT/bin/jarvis-manager-write-guard.sh"

guard() {  # <home> <hook-json>
  printf '%s' "$2" | FM_HOME="$1" "$GUARD"
}

denies() { printf '%s' "$1" | grep -q '"permissionDecision":"deny"'; }

test_writes_denied() {
  local h="$TMP_ROOT/default" out t
  mkdir -p "$h/config"
  for t in mcp__chat__post_message mcp__tracker__create_issue mcp__docs__update_page \
    mcp__vcs__merge_pull_request mcp__ci__deployService mcp__review__AddComment mcp__x__ResolveThread; do
    out=$(guard "$h" "{\"tool_name\":\"$t\",\"tool_input\":{}}")
    denies "$out" || fail "$t must be denied: got '$out'"
  done
  out=$(guard "$h" '{"tool_name":"mcp__tickets__TicketActions","tool_input":{"action":"update-comment","id":"1"}}')
  denies "$out" || fail "a write action field must be denied: got '$out'"
  printf '%s' "$out" | grep -q "Dispatch a worker" || fail "deny reason must tell the manager to dispatch"
  pass "write guard: MCP writes by name or action field are denied with a dispatch hint"
}

test_reads_allowed() {
  local h="$TMP_ROOT/default" out t
  for t in mcp__chat__get_messages mcp__chat__list_comments mcp__docs__search mcp__docs__read_page \
    mcp__deploy-tools__describe_service mcp__tickets__TicketReadActions; do
    out=$(guard "$h" "{\"tool_name\":\"$t\",\"tool_input\":{\"query\":\"post a comment\"}}")
    [ -z "$out" ] || fail "$t must be allowed: got '$out'"
  done
  out=$(guard "$h" '{"tool_name":"mcp__tickets__TicketActions","tool_input":{"action":"get-comments"}}')
  [ -z "$out" ] || fail "a read action must be allowed: got '$out'"
  out=$(guard "$h" '{"tool_name":"Bash","tool_input":{"command":"git push"}}')
  [ -z "$out" ] || fail "non-MCP tools are out of scope: got '$out'"
  pass "write guard: reads, searches, server names and non-MCP tools pass"
}

test_word_list_editable() {
  local h="$TMP_ROOT/custom" out
  mkdir -p "$h/config"
  printf '# only these\nlaunch\n' > "$h/config/manager-write-words"
  out=$(guard "$h" '{"tool_name":"mcp__rocket__launch_now","tool_input":{}}')
  denies "$out" || fail "a configured word must be denied: got '$out'"
  out=$(guard "$h" '{"tool_name":"mcp__chat__post_message","tool_input":{}}')
  [ -z "$out" ] || fail "a word off the configured list must pass: got '$out'"
  : > "$h/config/manager-write-words"
  out=$(guard "$h" '{"tool_name":"mcp__rocket__launch_now","tool_input":{}}')
  [ -z "$out" ] || fail "an empty list must disable the guard: got '$out'"
  out=$(printf '%s' '{"tool_name":"mcp__chat__post_message"}' | FM_HOME="$TMP_ROOT/default" JARVIS_MANAGER_WRITE_GUARD=off "$GUARD")
  [ -z "$out" ] || fail "JARVIS_MANAGER_WRITE_GUARD=off must disable the guard: got '$out'"
  pass "write guard: config/manager-write-words replaces the list; empty or off disables"
}

SEND=mcp__chat__send_message
SELF=USELF123

allow_home() {  # <name> -> home whose allowlist lets $SEND post to channel_id=$SELF
  local h="$TMP_ROOT/$1"
  mkdir -p "$h/config"
  printf '# self-DM only\n%s channel_id=%s\n' "$SEND" "$SELF" > "$h/config/manager-write-allow"
  printf '%s' "$h"
}

test_allowlist_exact_match() {
  command -v jq >/dev/null 2>&1 || { pass "write guard: allowlist (skipped, no jq)"; return; }
  local h out
  h=$(allow_home allow)
  out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"$SELF\",\"message\":\"hi\"}}")
  [ -z "$out" ] || fail "an allowlisted tool and channel must pass: got '$out'"
  out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"$SELF\",\"thread_ts\":\"1.2\",\"message\":\"hi\"}}")
  [ -z "$out" ] || fail "a thread reply in the allowlisted channel must pass: got '$out'"
  pass "write guard: an allowlisted tool posting to its allowlisted channel passes"
}

test_allowlist_denies_near_misses() {
  command -v jq >/dev/null 2>&1 || { pass "write guard: allowlist near misses (skipped, no jq)"; return; }
  local h out case_json
  h=$(allow_home allow)
  while IFS= read -r case_json; do
    out=$(guard "$h" "$case_json")
    denies "$out" || fail "must stay denied: $case_json got '$out'"
  done <<EOF2
{"tool_name":"$SEND","tool_input":{"channel_id":"C0OTHER","message":"hi"}}
{"tool_name":"mcp__chat__post_message","tool_input":{"channel_id":"$SELF","message":"hi"}}
{"tool_name":"mcp__chat2__send_message","tool_input":{"channel_id":"$SELF"}}
{"tool_name":"$SEND","tool_input":{"message":"channel_id=$SELF"}}
{"tool_name":"$SEND","tool_input":{"message":"\"channel_id\":\"$SELF\"","channel_id":"C0OTHER"}}
{"tool_name":"$SEND","tool_input":{"message":{"channel_id":"$SELF"},"channel_id":"C0OTHER"}}
{"tool_name":"$SEND","tool_input":{"thread_ts":"$SELF","channel_id":"C0OTHER"}}
{"tool_name":"$SEND","tool_input":{"channel_id":["$SELF"]}}
{"tool_name":"$SEND","tool_input":{"channel_id":"$SELF ","message":"hi"}}
{"tool_name":"$SEND","channel_id":"$SELF","tool_input":{"channel_id":"C0OTHER"}}
{"tool_name":"$SEND","tool_input":{"channel_id":"$SELF","channel_id":"C0OTHER"}}
EOF2
  pass "write guard: other channels, other tools, nested, other-field and duplicate values stay denied"
}

test_allowlist_denies_extra_fields() {
  command -v jq >/dev/null 2>&1 || { pass "write guard: allowlist extra fields (skipped, no jq)"; return; }
  local h out case_json
  h=$(allow_home allow)
  while IFS= read -r case_json; do
    out=$(guard "$h" "$case_json")
    denies "$out" || fail "a self-DM send with an extra field must stay denied: $case_json got '$out'"
  done <<EOF2
{"tool_name":"$SEND","tool_input":{"channel_id":"$SELF","message":"hi","draft_id":"Dr0OUTBOX"}}
{"tool_name":"$SEND","tool_input":{"channel_id":"$SELF","message":"hi","draft_id":""}}
{"tool_name":"$SEND","tool_input":{"channel_id":"$SELF","message":"hi","reply_broadcast":true}}
EOF2
  out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"$SELF\",\"message\":\"hi\",\"unfurl_app_links\":false}}")
  [ -z "$out" ] || fail "unfurl_app_links is a permitted field: got '$out'"
  pass "write guard: a self-DM send carrying draft_id or any other extra field stays denied"
}

test_allowlist_malformed_rules_ignored() {
  command -v jq >/dev/null 2>&1 || { pass "write guard: malformed allowlist (skipped, no jq)"; return; }
  local h="$TMP_ROOT/malformed" out rule
  mkdir -p "$h/config"
  for rule in "$SEND" "$SEND channel_id" "$SEND =$SELF" "$SEND channel_id=" "$SEND thread_ts=$SELF" \
    "$SEND channel_id=$SELF extra" "channel_id=$SELF"; do
    printf '%s\n' "$rule" > "$h/config/manager-write-allow"
    out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"$SELF\"}}")
    denies "$out" || fail "malformed rule '$rule' must allow nothing: got '$out'"
  done
  printf '%s channel_id=\n' "$SEND" > "$h/config/manager-write-allow"
  out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"\"}}")
  denies "$out" || fail "an empty rule id must not match an empty channel_id: got '$out'"
  pass "write guard: malformed rules and an empty id allow nothing"
}

test_allowlist_first_rule_only() {
  command -v jq >/dev/null 2>&1 || { pass "write guard: first rule only (skipped, no jq)"; return; }
  local h="$TMP_ROOT/tworules" out
  mkdir -p "$h/config"
  printf '# self-DM\n\n%s channel_id=%s\n%s channel_id=C0OTHER\n' "$SEND" "$SELF" "$SEND" > "$h/config/manager-write-allow"
  out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"$SELF\"}}")
  [ -z "$out" ] || fail "the first rule must allow its channel: got '$out'"
  out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"C0OTHER\"}}")
  denies "$out" || fail "a second rule line must be ignored: got '$out'"
  printf '%s channel_id\n%s channel_id=%s\n' "$SEND" "$SEND" "$SELF" > "$h/config/manager-write-allow"
  out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"$SELF\"}}")
  denies "$out" || fail "a malformed first rule must not fall through to the next line: got '$out'"
  pass "write guard: only the first rule line counts"
}

test_allowlist_without_jq_denies() {
  local h nojq="$TMP_ROOT/nojq-bin" out t
  h=$(allow_home allow)
  mkdir -p "$nojq"
  for t in bash cat dirname grep head sed tr; do
    ln -sf "$(command -v "$t")" "$nojq/$t"
  done
  out=$(printf '%s' "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"$SELF\"}}" \
    | PATH="$nojq" FM_HOME="$h" "$nojq/bash" "$GUARD")
  denies "$out" || fail "without jq the allowlist must allow nothing: got '$out'"
  pass "write guard: without jq the allowlist fails closed"
}

test_no_allowlist_unchanged() {
  local h="$TMP_ROOT/default" out
  [ ! -e "$h/config/manager-write-allow" ] || fail "fixture home must have no allowlist"
  out=$(guard "$h" "{\"tool_name\":\"$SEND\",\"tool_input\":{\"channel_id\":\"$SELF\"}}")
  denies "$out" || fail "without an allowlist the send must be denied: got '$out'"
  pass "write guard: with no allowlist file a self-DM send is still denied"
}

test_codex_hook_entry() {
  local cmd out
  command -v jq >/dev/null 2>&1 || { pass "write guard: codex hook entry (skipped, no jq)"; return; }
  cmd=$(jq -r '.hooks.PreToolUse[] | select(.matcher == "^mcp__") | .hooks[0].command' "$ROOT/.codex/hooks.json")
  [ -n "$cmd" ] || fail ".codex/hooks.json must run the write guard for ^mcp__ tools"
  out=$(printf '%s' '{"hook_event_name":"PreToolUse","tool_name":"mcp__chat__post_message","tool_input":{}}' \
    | (cd "$ROOT" && FM_HOME="$TMP_ROOT/default" bash -c "$cmd"))
  denies "$out" || fail "the codex hook entry must deny an MCP write: got '$out'"
  out=$(printf '%s' '{"hook_event_name":"PreToolUse","tool_name":"mcp__docs__search","tool_input":{}}' \
    | (cd "$ROOT" && FM_HOME="$TMP_ROOT/default" bash -c "$cmd"))
  [ -z "$out" ] || fail "the codex hook entry must allow a read: got '$out'"
  pass "write guard: the tracked Codex PreToolUse entry denies MCP writes and allows reads"
}

test_writes_denied
test_reads_allowed
test_word_list_editable
test_allowlist_exact_match
test_allowlist_denies_near_misses
test_allowlist_denies_extra_fields
test_allowlist_malformed_rules_ignored
test_allowlist_first_rule_only
test_allowlist_without_jq_denies
test_no_allowlist_unchanged
test_codex_hook_entry
