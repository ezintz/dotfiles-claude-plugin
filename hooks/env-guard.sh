#!/bin/bash
# PreToolUse hook (Bash matcher): the single entry point for the env guards.
#
# One registered hook, one `jq` invocation, one pass over the command line —
# instead of one process per guarded tool on *every* Bash tool call. The
# per-tool knowledge lives in guards/*.guard profiles, which this script sources
# in turn; adding a tool is a new profile file and nothing else.
#
# A profile declares (all optional except GUARD_BINS):
#
#   GUARD_BINS        space-separated binaries the profile guards ("terraform tofu")
#   GUARD_STYLE       vocab | positional | sql  — how the action verb is found
#   GUARD_VOCAB       vocab style: every subcommand the tool knows, read or write
#   GUARD_VALFLAGS    vocab style: flags that consume the following word
#   GUARD_DESTRUCTIVE alternation of state-mutating verbs
#   GUARD_READONLY    positional style: read verbs, so one appearing before a
#                     destructive word wins (`openstack server list` on a host
#                     called "restart-me")
#   GUARD_BOOLS       positional style: flags that must NOT swallow the next word
#   GUARD_DRYRUN      alternation of flags that make this invocation persist nothing
#   GUARD_SAFE_TARGET regex; a resolved target matching it passes through
#   GUARD_REASON_TAIL sentence appended to the default prompt reason
#   GUARD_HELP_TOKENS alternation guard_is_help treats as a help flag; default
#                     '--help|-h|-help' — a profile whose `-h` means something
#                     else (mysql/psql: --host) overrides it
#
#   guard_resolve_target()  prints the target of the current segment ($GUARD_SEG)
#   guard_classify_extra()  vocab/positional: optional, 0 = destructive (sets
#                           GUARD_ACTION), 1 = read-only, 2 = no opinion, apply
#                           the default check. sql style: required — it IS the
#                           classifier, since there is no vocab/positional verb
#                           to fall back to (see mysql.guard/psql.guard).
#   guard_prepare()         vocab: optional, runs before the subcommand is looked
#                           up and may rewrite GUARD_ARGS; 0 = destructive
#   guard_reason()          optional; prints the whole prompt reason, given the
#                           resolved target as $1
#
# See guard-lib.sh for how a command line is split and how a subcommand is
# identified without tripping on release names, file paths and flag values.
#
# A prompt that is about to fire is checked against the user's per-project
# allowlist first (guard_allowed), so a disposable target — the benchmark
# database, the kind cluster — can be pre-approved for one checkout without
# weakening any profile. The file is only read at that point, never on the
# common path.
set -u

# Static text only: `ask` has to work when jq, or anything else, does not.
guard_ask_plain() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"env-guard %s, so this command has not been checked. Explicit user confirmation required."}}\n' "$1"
}

# The classifier runs as a child that has to *say* it is done, because silence
# is how Claude Code is told a command is fine: a shell that dies on an unset
# variable or a syntax error in a profile is silent too.
#
# The limit is this script's own and stays well below the hook timeout in
# hooks.json, so that running long ends in a question the user can answer
# rather than in the block a timed-out hook becomes.
GUARD_TIME_LIMIT=10
if [ "${1:-}" != classify ]; then
  guard_pid='' guard_out=''
  SECONDS=0
  {
    IFS= read -r -t "$GUARD_TIME_LIMIT" guard_pid
    IFS= read -r -d '' -t "$GUARD_TIME_LIMIT" guard_out
  } < <("$BASH" -p "${BASH_SOURCE[0]}" classify 2>/dev/null)
  case "$guard_out" in
    '{'*)    printf '%s' "$guard_out" ;;
    'pass'*) ;;
    *)
      if [ "$SECONDS" -ge "$GUARD_TIME_LIMIT" ]; then
        kill -9 "$guard_pid" 2>/dev/null
        guard_ask_plain "gave up after $GUARD_TIME_LIMIT seconds (the command is too large to classify, or a tool it asks for the target did not answer)"
      else
        guard_ask_plain 'failed while classifying this command (an internal error)'
      fi ;;
  esac
  exit 0
fi
printf '%s\n' "$$"

guard_pass() { printf 'pass\n'; exit 0; }

GUARD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$GUARD_DIR/guard-lib.sh"

# Without jq nothing can be parsed or classified, and exiting 0 here used to
# mean every destructive command ran unprompted on any machine missing it (a
# fresh Linux box). Asking on *every* call would be approved reflexively, so
# only a payload that names a guarded binary asks; the list is read from the
# profiles' GUARD_BINS so it cannot drift from what is actually guarded.
if [ ! -x "$GUARD_JQ" ]; then
  GUARD_RAW_INPUT=$(cat)
  set +f
  GUARD_BIN_RE=$(sed -n "s/^GUARD_BINS='\(.*\)'/\1/p" "$GUARD_DIR"/guards/*.guard | tr ' \n' '||')
  set -f
  GUARD_BIN_RE="${GUARD_BIN_RE%|}"
  [ -n "$GUARD_BIN_RE" ] || exit 1
  if printf '%s' "$GUARD_RAW_INPUT" | grep -qE "(^|[^[:alnum:]_-])($GUARD_BIN_RE)([^[:alnum:]_-]|$)"; then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"env-guard cannot classify this command: jq is not installed, so its target cannot be checked. Install jq to restore the guard. Explicit user confirmation required."}}'
    exit 0
  fi
  guard_pass
fi

if ! GUARD_INPUT=$(guard_input); then
  guard_ask_plain 'could not read its input (jq failed, or the payload is not the JSON it expects)'
  exit 0
fi
# No newline back means no command field at all (a non-Bash tool call).
case "$GUARD_INPUT" in
  *'
'*) GUARD_CWD="${GUARD_INPUT%%'
'*}"; GUARD_CMD="${GUARD_INPUT#*'
'}" ;;
  *) guard_pass ;;
esac
[ -n "$GUARD_CMD" ] || guard_pass
# The project the command runs in, for guard_allowed. Every hook payload
# carries it; the fallback is for running this script by hand.
[ -n "$GUARD_CWD" ] || GUARD_CWD="$PWD"
guard_normalize "$GUARD_CMD"
GUARD_CMD="$GUARD_NORMAL"
# Pre-strip copy: a profile whose payload IS its heredoc body (mysql/psql SQL,
# not YAML/values data) reconstructs it from this via guard_heredoc_body_for.
GUARD_RAW_CMD="$GUARD_CMD"

# Heredoc bodies are data being written, not commands being run — strip them
# before anything else looks at the command line. Guarded by a glob so the
# common case pays nothing.
GUARD_HEREDOC_BODY=''
GUARD_HEREDOC_CONSUMER=''
GUARD_HEREDOC_EXPANSIONS=''
GUARD_HEREDOC_SCRIPTS=''
# What guard_shell_pipes scans: the raw line, whose quoting it needs, but
# without heredoc bodies, or prose quoting `curl … | bash` would ask as if it
# ran. A body a shell consumes is added back below, since that one does run.
GUARD_PIPE_CMD=$GUARD_RAW_CMD
case "$GUARD_CMD" in
  *'<<'*)
    GUARD_CMD=$(guard_strip_heredocs "$GUARD_CMD")
    GUARD_PIPE_CMD=$(guard_strip_heredocs "$GUARD_RAW_CMD")
    # What a body *is* depends on who consumes it (see guard-lib.sh). Both
    # execution walks need a consumer that can run something at all, and one
    # grep answers that for both — see GUARD_HEREDOC_EXEC_RE for why skipping
    # on a miss is sound.
    if printf '%s' "$GUARD_RAW_CMD" | grep -qE "$GUARD_HEREDOC_EXEC_RE"; then
      # A shell or ssh executes the body line by line, so it is classified as a
      # script and the prompt can name the real target.
      GUARD_HEREDOC_SCRIPTS=$(guard_heredoc_script_bodies "$GUARD_RAW_CMD")
      GUARD_PIPE_CMD="$GUARD_PIPE_CMD
$(guard_heredoc_bodies "$GUARD_RAW_CMD" shell)"
      # Another language's interpreter executes it as opaque code; all that can
      # be spotted there is a call into an exec API (guard_heredoc_shells_out).
      GUARD_HEREDOC_BODY=$(guard_heredoc_bodies "$GUARD_RAW_CMD" interp)
      if [ -n "$GUARD_HEREDOC_BODY" ]; then
        GUARD_HEREDOC_CONSUMER=$(printf '%s' "$GUARD_HEREDOC_BODY" \
          | sed -n 's/^#guard-src:heredoc into //p' | head -n1)
      fi
    fi
    # An unquoted delimiter still expands whoever the consumer is, so the
    # substitutions run before the body is written or piped anywhere. A body
    # with no substitution syntax in it anywhere expands to nothing, and prose
    # is the usual case.
    case "$GUARD_RAW_CMD" in
      *'$('*|*'`'*)
        GUARD_HEREDOC_EXPANSIONS=$(guard_heredoc_expansions "$GUARD_RAW_CMD")
        if [ -n "$GUARD_HEREDOC_EXPANSIONS" ]; then
          GUARD_HEREDOC_EXPANSIONS="#guard-src:heredoc expansion
$GUARD_HEREDOC_EXPANSIONS"
        fi ;;
    esac ;;
esac

# Segment once for all profiles, and add everything the command executes without
# spelling it out inline: script files, make recipes, heredocs a shell runs, and
# whatever a pipeline feeds into a shell. Each block carries a `#guard-src:`
# marker so a prompt can say where the segment came from.
#
# Each expander runs in a subshell, where dying on an unset variable looks like
# having found nothing; the word at the end is how to tell the two apart.
guard_expand() { # <function> [args]…
  local out
  out=$("$@"; printf '\n#guard-done')
  case "$out" in
    *'#guard-done') GUARD_EXPANDED="$GUARD_EXPANDED
${out%#guard-done}" ;;
    *) exit 1 ;;
  esac
}
GUARD_EXPANDED=''
guard_expand guard_segments "$GUARD_CMD"
GUARD_ALL_SEGMENTS="${GUARD_EXPANDED#?}"
GUARD_EXPANDED="$GUARD_ALL_SEGMENTS
$GUARD_HEREDOC_EXPANSIONS
$GUARD_HEREDOC_SCRIPTS"
guard_expand guard_script_bodies "$GUARD_ALL_SEGMENTS"
guard_expand guard_make_recipes "$GUARD_ALL_SEGMENTS"
guard_expand guard_shell_pipes "$GUARD_PIPE_CMD"
guard_expand guard_inline_scripts "$GUARD_RAW_CMD" "$GUARD_ALL_SEGMENTS"
GUARD_ALL_SEGMENTS="$GUARD_EXPANDED"

case "$GUARD_ALL_SEGMENTS" in
  *KUBECONFIG=*|*HELM_KUBE*=*|*PGHOST*=*|*PGSERVICE=*|*MYSQL_HOST=*|*TF_WORKSPACE=*)
    GUARD_ASSIGNED=$(guard_target_assignments "$GUARD_ALL_SEGMENTS") ;;
esac

# A marker counts only at the start of a line, where the helpers print it; the
# first line is always a segment, which guard_segments keeps marker-free.
GUARD_NL='
'
# A pipeline feeding a shell from a producer whose output cannot be read is a
# script that runs before anyone has seen it. Not profile-specific, so it is
# settled here rather than inside the per-profile loop.
case "$GUARD_ALL_SEGMENTS" in
  *"$GUARD_NL"'#guard-opaque-pipe '*)
    GUARD_OPAQUE=$(printf '%s' "$GUARD_ALL_SEGMENTS" \
      | sed -n 's/^#guard-opaque-pipe //p' | head -n1)
    guard_ask "\`${GUARD_OPAQUE%% *}\` output is piped into \`${GUARD_OPAQUE##* }\`: the script runs before it can be read. Explicit user confirmation required." ;;
esac

# The same thing with a file in the middle: a script this command generates and
# then executes does not exist yet, so what it will contain cannot be read from
# the command line either. Settled here for the same reason.
case "$GUARD_ALL_SEGMENTS" in
  *"$GUARD_NL"'#guard-opaque-write '*)
    GUARD_OPAQUE=$(printf '%s' "$GUARD_ALL_SEGMENTS" \
      | sed -n 's/^#guard-opaque-write //p' | head -n1)
    guard_ask "\`${GUARD_OPAQUE%% *}\` writes \`${GUARD_OPAQUE##* }\`, which this same command then runs: the script's contents cannot be read before it executes. Explicit user confirmation required." ;;
esac

# The allowlist is the guard's off switch, so nothing that names it runs
# unasked, reading it included: telling `cat` from `tee` and `sed -i` apart is
# not worth being wrong about. The extension is left off and case ignored,
# since `guard-allow.c*` and, on macOS, `Guard-Allow.conf` reach the same file.
shopt -s nocasematch
if [[ "$GUARD_RAW_CMD$GUARD_ALL_SEGMENTS" == *"$GUARD_ALLOW_STEM"* ]]; then
  guard_ask "This command names ${GUARD_ALLOW_FILE##*/}, the list of what env-guard lets through without asking. Explicit user confirmation required."
fi
shopt -u nocasematch

# guard-lib turns globbing off (untrusted word-splitting); turn it back on just
# long enough to enumerate the profiles.
set +f
GUARD_PROFILES=()
for f in "$GUARD_DIR"/guards/*.guard; do
  [ -r "$f" ] && GUARD_PROFILES[${#GUARD_PROFILES[@]}]="$f"
done
set -f
# No profiles means a broken install, not a harmless command.
[ ${#GUARD_PROFILES[@]} -gt 0 ] || exit 1

guard_is_fn() { declare -F "$1" >/dev/null 2>&1; }

# Profiles are sourced into this shell one after another, so anything the
# previous one defined has to go first — otherwise a profile without a
# guard_classify_extra silently inherits the last one's.
guard_profile_reset() {
  unset -f guard_classify_extra guard_resolve_target guard_reason guard_prepare
  GUARD_BINS=''
  GUARD_BIN=''
  GUARD_STYLE='vocab'
  GUARD_VOCAB=''
  GUARD_VALFLAGS=''
  GUARD_DESTRUCTIVE=''
  GUARD_READONLY=''
  GUARD_BOOLS=''
  GUARD_DRYRUN=''
  GUARD_SAFE_TARGET=''
  GUARD_REASON_TAIL='Explicit user confirmation required.'
  GUARD_ACTION=''
  GUARD_SEG=''
  GUARD_SRC=''
  GUARD_HELP_TOKENS='--help|-h|-help'
  GUARD_SQL_REST=''
  # Where a `cd` earlier in the command has moved to; empty when unknown.
  GUARD_SEG_DIR="$GUARD_CWD"
}

guard_default_reason() {
  printf 'Destructive %s "%s" targets %s. %s' \
    "$GUARD_BIN" "$GUARD_ACTION" "$1" "$GUARD_REASON_TAIL"
}

# 0 when the current invocation (GUARD_ARGS) mutates state; GUARD_ACTION names it.
guard_classify() {
  local rc verb
  GUARD_ACTION=''
  guard_is_help && return 1

  case "$GUARD_STYLE" in
    vocab)
      # Exact token match against the tool's full vocabulary, so a read-only
      # subcommand shields everything after it: `helm template test chart` is a
      # template render, not `helm test`.
      guard_is_fn guard_prepare && guard_prepare && return 0
      guard_subcommand "$GUARD_VOCAB" "$GUARD_VALFLAGS" || return 1
      if guard_is_fn guard_classify_extra; then
        guard_classify_extra; rc=$?
        [ $rc -eq 0 ] && return 0
        [ $rc -eq 1 ] && return 1
      fi
      [[ "$GUARD_SUB" =~ ^($GUARD_DESTRUCTIVE)$ ]] || return 1
      GUARD_ACTION="$GUARD_SUB"
      ;;
    positional)
      # Object-verb grammars (`openstack server delete`, `argocd app sync`) have
      # no fixed subcommand list, so the verb is looked for among positional
      # words only — `--revision sync-test` and an app named `my-app-set` are
      # flag values, not verbs.
      guard_positionals "$GUARD_BOOLS"
      if guard_is_fn guard_classify_extra; then
        guard_classify_extra; rc=$?
        [ $rc -eq 0 ] && return 0
        [ $rc -eq 1 ] && return 1
      fi
      verb=$(guard_pos_match "${GUARD_DESTRUCTIVE}|${GUARD_READONLY}") || return 1
      [[ "$verb" =~ ^($GUARD_DESTRUCTIVE)$ ]] || return 1
      GUARD_ACTION="$verb"
      ;;
    sql)
      # No subcommand vocabulary and no fixed verb position — the verb is a
      # SQL keyword that can appear in an -e/-c value, a heredoc body or a
      # redirected file, never in argv itself. guard_classify_extra is not
      # optional for this style; it IS the classifier (mysql.guard/psql.guard).
      if guard_is_fn guard_classify_extra; then
        guard_classify_extra; rc=$?
        [ $rc -eq 0 ] && return 0
        [ $rc -eq 1 ] && return 1
      fi
      return 1
      ;;
    *)
      return 1 ;;
  esac
  return 0
}

for guard_profile in "${GUARD_PROFILES[@]}"; do
  guard_profile_reset
  . "$guard_profile"
  [ -n "$GUARD_BINS" ] || continue

  # Cheap pre-filter: most Bash calls (ls, npm, cargo) mention none of the
  # guarded binaries and skip the whole profile without a single fork. Matched
  # against the expanded segments, not the raw command line — `bash deploy.sh`
  # never says "kubectl", but the script it runs does.
  # The heredoc body is part of the haystack even though it was stripped from
  # the segments: guard_heredoc_shells_out below looks at nothing else, so a
  # profile filtered out here would never get to run it.
  guard_hit=0
  for guard_b in $GUARD_BINS; do
    case "$GUARD_ALL_SEGMENTS$GUARD_HEREDOC_BODY" in *"$guard_b"*) guard_hit=1; break ;; esac
  done
  [ $guard_hit -eq 1 ] || continue

  # A heredoc body that hands this binary to an interpreter's exec API runs it,
  # and the body is too opaque to resolve a target from — so it asks, naming the
  # binary rather than a cluster it cannot determine. The verb it *can* read
  # goes in the prompt: "runs helm uninstall" is something to approve or refuse,
  # where a bare binary name leaves nothing to decide on.
  if [ -n "$GUARD_HEREDOC_BODY" ]; then
    for guard_b in $GUARD_BINS; do
      guard_heredoc_shells_out "$guard_b" || continue
      if [ "$GUARD_HEREDOC_MANY" = 1 ]; then
        guard_ask "A heredoc body passed to ${GUARD_HEREDOC_CONSUMER:-an interpreter} calls $guard_b more times than can be read one by one, so none of them has been vouched for. $GUARD_REASON_TAIL"
      elif [ -n "$GUARD_HEREDOC_ACTION" ]; then
        guard_ask "A heredoc body passed to ${GUARD_HEREDOC_CONSUMER:-an interpreter} runs $guard_b \"$GUARD_HEREDOC_ACTION\" (its target cannot be read from the body). $GUARD_REASON_TAIL"
      else
        guard_ask "A heredoc body passed to ${GUARD_HEREDOC_CONSUMER:-an interpreter} shells out to $guard_b with no readable subcommand (neither the verb nor its target can be read from the body). $GUARD_REASON_TAIL"
      fi
    done
  fi

  # Every segment is classified, dry-run-checked and target-resolved on its own.
  # Judging the whole command line by whichever mutation happens to be written
  # first is how `kubectl --context orbstack apply -f a.yml && kubectl --context
  # production apply -f b.yml` gets the production apply approved on the
  # strength of the local one.
  GUARD_SRC=''
  while IFS= read -r guard_seg; do
    [ -n "$guard_seg" ] || continue
    # Provenance marker from one of the expanders: everything after it came out
    # of that script / recipe / heredoc / pipe until the next marker, and the
    # prompt says so (guard_where).
    case "$guard_seg" in
      '#guard-src:'*) GUARD_SRC="${guard_seg#\#guard-src:}"; GUARD_SEG_DIR="$GUARD_CWD"; continue ;;
      '#guard-opaque-pipe '*) continue ;;
    esac
    case "$guard_seg" in
      *cd*) guard_cd "$GUARD_SEG_DIR" "$guard_seg" && { GUARD_SEG_DIR="$GUARD_CD_DIR"; continue; } ;;
    esac
    GUARD_SEG="$guard_seg"

    for guard_b in $GUARD_BINS; do
      guard_reaches "$guard_b" "$guard_seg" || continue
      GUARD_BIN="$guard_b"

      [ -n "$GUARD_DRYRUN" ] && guard_dry_run "$GUARD_DRYRUN" && continue
      guard_classify || continue

      if guard_is_fn guard_resolve_target; then
        guard_target=$(guard_resolve_target)
      else
        guard_target='unknown'
      fi

      if [ -n "$GUARD_SAFE_TARGET" ] \
         && printf '%s' "$guard_target" | grep -qE "$GUARD_SAFE_TARGET"; then
        continue
      fi

      # A target the user pre-approved for this project — the throwaway
      # benchmark database, the kind cluster. See guard_allowed in guard-lib.sh.
      guard_allowed "$GUARD_BIN" "$GUARD_ACTION" "$guard_target" && continue

      # guard_where is appended centrally so the profiles that override
      # guard_reason keep their own wording and still name the command.
      if guard_is_fn guard_reason; then
        guard_ask "$(guard_reason "$guard_target")$(guard_where)"
      else
        guard_ask "$(guard_default_reason "$guard_target")$(guard_where)"
      fi
    done
  done <<EOF
$GUARD_ALL_SEGMENTS
EOF
done

guard_pass
