#!/usr/bin/env bash
# bin/jarvis-manager-write-guard.sh - Claude Code and Codex PreToolUse hook for the Jarvis
# manager session: refuse MCP tools that look like writes, so the manager
# dispatches a worker instead of changing a live system from its own thread.
#
# Wiring: Claude Code, the manager agent's frontmatter `hooks` (agents-src/jarvis-ai-george.md)
# runs this for matcher `mcp__.*`, so it is active only while the manager agent
# is the session. Codex: the home's .codex/hooks.json PreToolUse entry (matcher
# ^mcp__) runs it for the primary session; Codex worker launches disable hooks.
# Both tools take the same deny JSON. Workers never load it.
#
# Input: the hook JSON on stdin. Only tool_name and, when present, a top-level
# string field named action, operation, method or mode in tool_input are read.
# A call is a write when any word of those values is on the write list.
# Words are split on non-letters and camelCase: `mcp__srv__post_message` ->
# post, message; `CRAddComment` -> cr, add, comment. Plurals do not match, so
# `list_comments` stays a read.
#
# Write list: config/manager-write-words (one word per line, # comments) under
# FM_HOME or this repo, else the built-in default below. Edit that file to add
# or drop words. An empty file disables the guard.
# Off for one session: JARVIS_MANAGER_WRITE_GUARD=off.
#
# Allowlist: config/manager-write-allow under FM_HOME or this repo, absent by
# default. One rule per line, # comments: `<tool name> <field>=<value>`, for
# example `mcp__srv__send_message channel_id=C123`. A write the list would deny
# passes only when tool_name equals a rule's tool name exactly and the
# top-level tool_input field of that name is a string equal to the value
# exactly (the value runs to the end of the line, trailing spaces trimmed).
# A value in another field, in a nested object, or at the top level of the
# hook JSON never matches. A malformed rule, an empty value, or no jq allows
# nothing, so the guard fails closed.
#
# Output: on a write, a PreToolUse deny decision with the reason; otherwise
# nothing (exit 0, the normal permission flow continues). No dependencies
# beyond bash, grep, sed and tr; the allowlist alone also needs jq.

set -u

DEFAULT_WORDS="create update delete send post comment deploy publish merge resolve write edit remove"

[ "${JARVIS_MANAGER_WRITE_GUARD:-on}" = off ] && exit 0

input=$(cat)

script_dir=$(cd "$(dirname "$0")" && pwd)
home="${FM_HOME:-$(dirname "$script_dir")}"
words_file="${JARVIS_MANAGER_WRITE_WORDS:-$home/config/manager-write-words}"
allow_file="$home/config/manager-write-allow"

if [ -f "$words_file" ]; then
  words=$(sed -e 's/#.*//' "$words_file" | tr '[:upper:]' '[:lower:]' | tr -s '[:space:],' '\n' | grep -v '^$' || true)
  [ -z "$words" ] && exit 0
else
  words=$(printf '%s' "$DEFAULT_WORDS" | tr ' ' '\n')
fi

# Pull a top-level "key": "value" string out of the hook JSON. Tool names and
# action verbs never contain quotes, so a plain pattern is enough.
json_str() {  # <key>
  printf '%s' "$input" | grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -1 \
    | sed -e 's/^.*:[[:space:]]*"//' -e 's/"$//'
}

tool=$(json_str tool_name)
case "$tool" in
  mcp__*) ;;
  *) exit 0 ;;
esac

# The tool's own name is the part after the last "__" (server names may hold
# write-looking words, such as a "deploy-tools" server, so skip them).
short=${tool##*__}
subject="$short"
for key in action operation method mode; do
  v=$(json_str "$key")
  [ -n "$v" ] && subject="$subject $v"
done

tokens=$(printf '%s' "$subject" | sed -e 's/\([a-z0-9]\)\([A-Z]\)/\1 \2/g' -e 's/\([A-Z]\)\([A-Z][a-z]\)/\1 \2/g' \
  | tr -c '[:alpha:]' '\n' | tr '[:upper:]' '[:lower:]' | grep -v '^$' || true)

hit=
for t in $tokens; do
  if printf '%s\n' "$words" | grep -qx -- "$t"; then
    hit=$t
    break
  fi
done
[ -z "$hit" ] && exit 0

# True when an allowlist rule names this exact tool and an exact top-level
# tool_input string value. Parsed with jq so no other part of the JSON counts.
allowed() {
  [ -f "$allow_file" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  local rule_tool rule_pair field value
  while read -r rule_tool rule_pair; do
    case "$rule_pair" in
      *=*) ;;
      *) continue ;;
    esac
    field=${rule_pair%%=*}
    value=${rule_pair#*=}
    case "$field" in
      '' | *[!A-Za-z0-9_]*) continue ;;
    esac
    [ -n "$value" ] || continue
    printf '%s' "$input" | jq -e --arg tool "$rule_tool" --arg field "$field" --arg value "$value" '
      .tool_name == $tool
      and (.tool_input | type) == "object"
      and (.tool_input[$field] | type) == "string"
      and .tool_input[$field] == $value' >/dev/null 2>&1 && return 0
  done < <(sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$allow_file" | grep -v '^[[:space:]]*$' || true)
  return 1
}
allowed && exit 0

reason="Jarvis manager write guard: '$tool' looks like a write ('$hit'). The manager does not change live systems from its own thread. Dispatch a worker with this change in its brief. Reads and searches stay allowed. Word list: config/manager-write-words."
reason=$(printf '%s' "$reason" | sed 's/["\\]/\\&/g')
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$reason"
exit 0
