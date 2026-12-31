#!/usr/bin/env bash
# Seed a throwaway SEAL_HOME with one session per search-match class.
#
# Design §7b requires this so that every "Done when" item in the
# requirements is visible to a person, not only to a test. A diff that
# compiles and a suite that goes green is exactly what a plausibly-wrong
# change also produces.
#
# Usage:
#   eval "$(test/fixtures/session-search/seed.sh)"   # prints export lines
#   make run ARGS="serve"
#
# Or pass a root:
#   test/fixtures/session-search/seed.sh /tmp/my-fixtures
#
# Why this emits JSONL by hand instead of calling Haskell's encodeConvLine:
# that encoder is a Haskell function with no CLI surface — the `seal` binary
# exposes no line-emitting subcommand. The anti-drift guarantee design §7b
# wanted is therefore forfeited for this fixture, which is acceptable: a
# drift shows up immediately as a fixture that renders nothing, and the real
# writer's encoding is pinned by its own tests.
set -euo pipefail

ROOT="${1:-$(mktemp -d "${TMPDIR:-/tmp}/seal-search-fixtures.XXXXXX")}"
STATE="$ROOT/state/sessions"
mkdir -p "$ROOT/config" "$STATE" "$ROOT/keys" "$ROOT/cache"

# --- helpers ---------------------------------------------------------------

# json_string <text> — minimal JSON string escaping for descriptions.
json_string() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}

# write_meta <dir> <sid> <desc> <channel> <repo> [parent]
write_meta() {
  local dir="$1" sid="$2" desc="$3" channel="$4" repo="$5" parent="${6:-}"
  mkdir -p "$dir"
  local parent_json="null"
  if [ -n "$parent" ]; then parent_json="\"$parent\""; fi
  cat > "$dir/session.json" <<JSON
{
  "id": "$sid",
  "provider": "anthropic",
  "model": "claude-opus-4",
  "channel": "$channel",
  "parent": $parent_json,
  "agent": null,
  "system_override": null,
  "agent_name": null,
  "description": $(json_string "$desc"),
  "seal_front_matter": true,
  "repo_url": "$repo",
  "machine": null,
  "repo_branch": null,
  "created_at": "2026-03-10T00:00:00Z",
  "last_active": "2026-03-10T00:00:00Z"
}
JSON
}

# top <sid> — a top-level session dir.
top() { echo "$STATE/$1"; }

# child_dir <parent> <child> — a child transcript dir. It lives under the
# PARENT, not at the top level: its absence from sessions/<child> is exactly
# why include_children needs its own path resolution.
child_dir() { echo "$STATE/$1/agents/$2"; }

msg_user() {
  printf '{"role":"User","content":[{"tag":"CbText","contents":%s}]}\n' "$1"
}

msg_assistant() {
  printf '{"role":"Assistant","content":[{"tag":"CbText","contents":%s}]}\n' "$1"
}

ACME="github.com/acme/api"
OTHER="github.com/other/web"

# --- the eleven match classes (design §7b) ---------------------------------
#
# Each session's description deliberately does NOT contain "fixtureneedle",
# so a class is reachable only through the surface it is meant to exercise.
# Otherwise every class would match via its description, and none of the
# author-filter cases would prove anything.

# 1. human text containing the query.
S1=20260310-100000-001
write_meta "$(top $S1)" "$S1" "human text" cli "$ACME"
{ msg_user '"fixtureneedle spoken by a person"'
  msg_assistant '"acknowledged"'
} > "$(top $S1)/conversation.jsonl"

# 2. assistant text containing it, with no human text matching.
S2=20260310-100000-002
write_meta "$(top $S2)" "$S2" "assistant text" cli "$ACME"
{ msg_user '"please look into the flaky test"'
  msg_assistant '"fixtureneedle appears only in the assistant reply"'
} > "$(top $S2)/conversation.jsonl"

# 3. tool-result text containing it.
S3=20260310-100000-003
write_meta "$(top $S3)" "$S3" "tool result" cli "$ACME"
{ msg_assistant '{"role":"Assistant","content":[{"tag":"CbToolUse","id":"call-3","name":"SEARCH_FILES","input":{}}]}'
  msg_user '{"role":"User","content":[{"tag":"CbToolResult","forId":"call-3","parts":[{"tag":"TrpText","contents":"fixtureneedle found in tool output"}],"isError":false}]}'
} > "$(top $S3)/conversation.jsonl"

# 4. subagent-completion notice containing it.
S4=20260310-100000-004
write_meta "$(top $S4)" "$S4" "subagent completion" cli "$ACME"
{ msg_user '"carry on"'
  msg_user '"[subagent abc123 completed] status=Completed exit=Completed summary=fixtureneedle done"'
} > "$(top $S4)/conversation.jsonl"

# 5. continuation prompt containing it.
S5=20260310-100000-005
write_meta "$(top $S5)" "$S5" "continuation prompt" cli "$ACME"
{ msg_user '"start a long answer"'
  msg_user '"[System: Your previous response was truncated by the output length limit. Continue exactly where you left off. Do not restart or repeat prior text. Finish the answer directly. fixtureneedle]"'
} > "$(top $S5)/conversation.jsonl"

# 6. the synthetic idle wake.
S6=20260310-100000-006
write_meta "$(top $S6)" "$S6" "idle wake" cli "$ACME"
{ msg_user '"a real question"'
  msg_user '"[harness: idle wake] fixtureneedle"'
} > "$(top $S6)/conversation.jsonl"

# 7. description-only match: the query is in the DESCRIPTION, never in a
#    message. Present under from:any, absent under from:user (DoD 9).
S7=20260310-100000-007
write_meta "$(top $S7)" "$S7" "fixtureneedle in the description" cli "$ACME"
{ msg_user '"nothing relevant here"'
} > "$(top $S7)/conversation.jsonl"

# 8. a SECRET_MANAGE tool result, WITH the paired tool use. Without the
#    pairing the redaction accumulator never seeds and a human would wrongly
#    conclude DoD 6 passed.
S8=20260310-100000-008
write_meta "$(top $S8)" "$S8" "secret tool result" cli "$ACME"
{ msg_assistant '{"role":"Assistant","content":[{"tag":"CbToolUse","id":"secret-call","name":"SECRET_MANAGE","input":{"value":"AKIAZZZFAKE1234567"}}]}'
  msg_user '{"role":"User","content":[{"tag":"CbToolResult","forId":"secret-call","parts":[{"tag":"TrpText","contents":"AKIAZZZFAKE1234567"}],"isError":false}]}'
} > "$(top $S8)/conversation.jsonl"

# 9. a CHILD transcript whose delegation goal is the query. The goal is
#    chosen by the PARENT MODEL, so it is not human text despite riding on a
#    User-role message. Invisible unless include_children is set (DoD 10).
S9P=20260310-100000-009
S9C=20260310-100000-019
write_meta "$(top $S9P)" "$S9P" "parent of a child" cli "$ACME"
{ msg_user '"delegate the parser work"'
} > "$(top $S9P)/conversation.jsonl"
write_meta "$(child_dir $S9P $S9C)" "$S9C" "" agent ""
{ msg_user '"fixtureneedle refactor the parser please"'
} > "$(child_dir $S9P $S9C)/conversation.jsonl"

# 10. HANDOFF: a TOP-LEVEL session (parent = null) on channel "agent" whose
#     first message the parent MODEL supplied. Directory nesting cannot
#     identify it, which is why the exemption keys on the creating channel.
S10=20260310-100000-010
write_meta "$(top $S10)" "$S10" "handoff goal" agent "$ACME"
{ msg_user '"fixtureneedle take over the migration from here"'
} > "$(top $S10)/conversation.jsonl"

# 11. CRON: a TOP-LEVEL session on channel "cron" whose prompt the model
#     supplied. Classified blanket-harness, because CronJob records no
#     creator, so an operator-typed and a model-created prompt cannot be
#     told apart.
S11=20260310-100000-011
write_meta "$(top $S11)" "$S11" "cron prompt" cron "$ACME"
{ msg_user '"fixtureneedle nightly triage run"'
} > "$(top $S11)/conversation.jsonl"

# --- contrast fixtures for DoD 5 ------------------------------------------
#
# Without these a filter cannot be SHOWN to narrow: a repo filter that
# narrows nothing looks identical to one that does not work.

CONTRAST=20260310-100000-100
write_meta "$(top $CONTRAST)" "$CONTRAST" "other repo, other channel" telegram "$OTHER"
{ msg_user '"fixtureneedle in another repo"'
} > "$(top $CONTRAST)/conversation.jsonl"

# A session dir that carries a stray `archived` marker file from an older
# Seal: it lists and searches like any other session.
ARCH=20260310-100000-101
write_meta "$(top $ARCH)" "$ARCH" "a session with a stray archived marker" cli "$ACME"
{ msg_user '"fixtureneedle in a session with a stray marker"'
} > "$(top $ARCH)/conversation.jsonl"
touch "$(top $ARCH)/archived"

# --- report ---------------------------------------------------------------

cat <<EOF
export SEAL_HOME="$ROOT"
export SEAL_VAULT_PASSPHRASE="\${SEAL_VAULT_PASSPHRASE:-fixture-passphrase}"

# Then, by hand (design §7b):
#   SESSION_MANAGE action=search query=fixtureneedle from=any          -> classes 1-11 + contrast
#   ... query=fixtureneedle from=user                                 -> class 1 ONLY
#   ... query=fixtureneedle include_children=true                     -> adds class 9
#   ... query=fixtureneedle                                          -> includes class 101 (marker ignored)
#   ... query=fixtureneedle repo=acme                                 -> excludes 100
#   ... query=fixtureneedle channel=telegram                          -> only 100
#   ... query=fixtureneedle channel=cron                              -> only 11
#   ... query=fixtureneedle channel=agent                             -> classes 9, 10
#   ... query=description                                             -> class 7 only
#   ... query=AKIAZZZFAKE1234567 (and every 4-char prefix)            -> ZERO hits
#   take a '#N' from the from=any reply and call action=get around_index=<N>
#   search from INSIDE $S1                                            -> never lists $S1
EOF
