#!/bin/bash
# smallcontext: SessionStart(compact) hook.
# After any compaction (auto or manual), inject instructions to re-orient from disk
# (this worktree's rolling handoff) instead of trusting the lossy compaction summary.
# Registered in this plugin's hooks/hooks.json under hooks.SessionStart, matcher
# "compact". macOS stat(1) syntax.
# Rollback: the "Uninstall / rollback" section of this plugin's README.

INPUT=$(cat)
CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
[ -z "$CWD" ] && CWD="$PWD"

# Repo identity shared by every worktree of the project. Used by the "session" slug below and
# by the miss-fallback further down, so compute it once.
# Guard on a real directory, not just non-empty: git <2.31 lacks --path-format and rev-parse
# echoes that unknown token back to stdout (pass-through), so COMMON can be non-empty junk.
# [ -d ] rejects it and falls through to the CWD basename (correct when cwd is the main checkout).
COMMON=$(git -C "$CWD" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
if [ -d "$COMMON" ]; then REPO=$(basename "$(dirname "$COMMON")"); else REPO=$(basename "$CWD"); fi

# Slug keying (see docs/DESIGN.md "Slug keying"). Default "repo" is byte-identical to
# the original: <toplevel-basename>-<hash of the toplevel path>. "session" keys on the
# session id instead, so several sessions launched from one repo root (e.g. worktree
# streams whose cwd is the main checkout) each get their own handoff silo.
if [ "${SMALLCONTEXT_SLUG_MODE:-repo}" = "session" ]; then
  SID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
  if [ -z "$SID" ]; then
    TP=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' 2>/dev/null)
    SID=$(basename "$TP" .jsonl 2>/dev/null)
  fi
  SLUG="$REPO-$(printf '%s' "$SID" | cut -c1-8)"
else
  ROOT=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$CWD")
  SLUG="$(basename "$ROOT")-$(printf '%s' "$ROOT" | shasum | cut -c1-8)"
fi
DIR="$HOME/.claude/handoffs/$SLUG"

NEWEST=""
if [ -d "$DIR" ]; then
  NEWEST=$(ls -t "$DIR"/ROLLING-HANDOFF.xml 2>/dev/null | head -1)
fi

if [ -n "$NEWEST" ]; then
  NOW=$(date +%s)
  MTIME=$(stat -f %m "$NEWEST" 2>/dev/null || echo "$NOW")
  AGE_MIN=$(( (NOW - MTIME) / 60 ))
  CTX="Context was just compacted; the summary is lossy. Re-orient from disk before continuing: (1) read $NEWEST (written ${AGE_MIN} min ago); (2) follow its orientation pointers, governing plan/charter document first; (3) resume the in-flight task. Trust the disk state over the compaction summary wherever they disagree. Do NOT delete the rolling handoff file — it is reusable."
else
  # The keyed slug missed. Under SMALLCONTEXT_SLUG_MODE=session this is the COMMON case rather
  # than an edge case: a fresh session's id — and therefore its slug — is new every time, so the
  # keyed lookup can never reach the handoff a PREVIOUS session wrote. Silently falling back to
  # generic advice discards that continuity and is what makes session-mode handoffs feel
  # write-only. Instead, enumerate this repo's other recent handoffs and let the model pick the
  # one matching the work it was doing. Costs one find; bounded to the 5 newest inside 14 days.
  SIBS=$(find "$HOME/.claude/handoffs" -maxdepth 2 -name ROLLING-HANDOFF.xml -mtime -14 2>/dev/null \
         | grep -i -- "$REPO")
  # Sort newest-first only when there is something to sort: a bare `ls -t` (empty $SIBS) would
  # list the CURRENT DIRECTORY and turn "no handoffs" into a list of unrelated filenames.
  [ -n "$SIBS" ] && SIBS=$(ls -t $SIBS 2>/dev/null | head -5)
  if [ -n "$SIBS" ]; then
    NOW=$(date +%s)
    LIST=""
    for f in $SIBS; do
      MT=$(stat -f %m "$f" 2>/dev/null || echo "$NOW")
      AGE=$(( (NOW - MT) / 60 ))
      NA=$(grep -o '<next_immediate_action>[^<]*</next_immediate_action>' "$f" 2>/dev/null \
           | head -1 | sed 's/<[^>]*>//g' | cut -c1-100)
      LIST="${LIST}
  - ${f} (${AGE} min old)${NA:+ — next: ${NA}}"
    done
    CTX="Context was just compacted; the summary is lossy. No handoff exists under this session's own slug (${SLUG}), but earlier sessions in this repo left these:${LIST}

Read the one whose task matches the work you were doing, then the governing plan/charter document it names, then resume. If none matches, re-read the durable documents governing the current task instead. Trust the disk state over the compaction summary wherever they disagree. Do NOT delete any rolling handoff file — they are reusable."
  else
    CTX="Context was just compacted; the summary is lossy. Before continuing, re-read from disk the durable documents governing the current task (the plan/charter doc if one exists, project CLAUDE.md pointers, recent git log), then resume the in-flight task. Trust the disk state over the compaction summary wherever they disagree."
  fi
fi

jq -n --arg ctx "$CTX" '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$ctx}}'
