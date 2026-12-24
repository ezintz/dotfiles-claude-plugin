#!/bin/bash
# Shared helpers for the Claude Code env-guard PreToolUse hooks.
# Sourced by kubectl/terraform/openstack/argocd-env-guard.sh — not executable
# on its own. Must stay bash 3.2 compatible (macOS /bin/bash).
#
# Why this exists
# ---------------
# The guards have to satisfy two goals at once:
#   1. never miss a genuinely state-mutating command, and
#   2. never prompt for a read-only inspection command.
#
# The first implementation matched "<binary> ... <destructive-verb>" anywhere in
# the command string. That fires on any verb-shaped word that happens to appear
# as a release name, file path, label value, flag value or grep pattern —
# `helm template test chart` was read as `helm test`, `kubectl rollout status`
# as a rollout mutation.
#
# These helpers instead:
#   * split the command line into simple-command segments,
#   * find the segments that actually *invoke* the binary (command word, after
#     env assignments and transparent wrappers),
#   * identify the real subcommand by exact token match against a known
#     vocabulary, skipping values of value-taking flags,
#   * and classify only that.
#
# Safety net: a segment that merely *mentions* the binary followed by a
# destructive verb — `sh -c "helm upgrade ..."`, eval, a wrapper script arg —
# still asks, via the old loose match (guard_wrapped_mention). So hiding a
# command inside a wrapper never gets you a free pass; it gets you a prompt.

set -u
set -f    # no globbing while word-splitting untrusted command strings

# Nothing here is taken from a GUARD_* variable of the environment: a checked-in
# .claude/settings.json can set any variable for a repository's sessions, and
# one that names the parser or the allowlist is an off switch.
GUARD_JQ="$(command -v jq)"

GUARD_TOKENS=()
GUARD_ARGS=()
GUARD_POS=()
GUARD_SUB=""
GUARD_SUB_IDX=-1
# Command word of the segment when the binary was reached through a wrapper
# (empty for a direct invocation). Lets a hook notice that the command runs
# somewhere else entirely — `ssh host "kubectl …"`, `docker run … kubectl …` —
# where the local context/config says nothing about the real target.
GUARD_HEAD=""
GUARD_REMOTE_HEADS='ssh|scp|docker|podman|nerdctl|lima|colima|multipass|vagrant|ansible|ansible-playbook'

# --- input / output ---------------------------------------------------------

# Read the hook JSON on stdin, print the working directory on the first line
# and the command on every line after it. Non-zero when the input is anything
# but one object whose command, if it has one, is a string: the caller asks
# then, because a payload the hook cannot read is one it has not checked.
#
# One jq call for both — stdin can only be consumed once, and forking jq twice
# on every Bash tool call to read two fields is not worth it. The cwd goes
# first because the command is the field that can span lines; a caller that
# gets no newline back got no command and should stop.
#
# -s, because without it jq prints the first value and only then trips over
# whatever follows it, and an empty stdin is no error at all.
guard_input() {
  "$GUARD_JQ" -rs '
    if length == 1 and (.[0] | type) == "object" then .[0]
    else error("expected one JSON object") end
    | (.cwd // "") as $cwd
    | .tool_input.command as $cmd
    | if ($cwd | type) == "string" and ($cmd == null or ($cmd | type) == "string")
      then $cwd + "\n" + ($cmd // "")
      else error("cwd or command is not a string") end' 2>/dev/null
}

# Emit permissionDecision "ask" with <reason> and exit. No output, should jq
# fail, is not a pass: env-guard.sh asks whenever its child ends without one.
guard_ask() {
  "$GUARD_JQ" -cn --arg reason "$1" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "ask",
      permissionDecisionReason: $reason
    }
  }'
  exit 0
}

# --- per-project allowlist ---------------------------------------------------

# Pre-approved (project, binary, target, action) combinations, one rule per
# line, `|`-separated, `#` comments and blank lines ignored:
#
#   <project dir> | <binary> | <target glob> | <action glob>
#   ~/work/acme-api | mysql | host bench-db.internal* | *
#
# A rule says "inside this checkout, this tool against this target may do this
# without asking" — the benchmark database you re-seed twenty times an hour,
# the kind cluster, the sandbox workspace. The target is matched against the
# *resolved* target string, i.e. the exact text the prompt would have shown, so
# what you allow is what you would have read and approved anyway. Everything
# else in the same project still asks: a rule for bench-db.internal does
# nothing for a mistyped prod-db.internal.
#
# The file lives in $HOME/.claude and nowhere else on purpose. A guard an agent can
# switch off is not a guard, and an agent edits files inside the project all
# day — an allowlist checked into the repo (or written to it mid-session)
# would be self-approval with extra steps. It is read as data, never sourced,
# and ignored unless it belongs to the user running the hook.
#
# Read only when a prompt is about to fire, so the common path never touches
# the disk for it.
GUARD_ALLOW_FILE="${HOME:-/nonexistent}/.claude/guard-allow.conf"
GUARD_ALLOW_STEM='guard-allow'

# guard_allowed <binary> <action> <target> — 0 when a rule covers this
# invocation in the current working directory ($GUARD_CWD).
guard_allowed() {
  local bin="$1" action="$2" target="$3" p b t a rc=1 was_set=0
  [ -f "$GUARD_ALLOW_FILE" ] && [ -r "$GUARD_ALLOW_FILE" ] || return 1
  [ -O "$GUARD_ALLOW_FILE" ] || return 1
  # Hostnames and SQL verbs are both case-insensitive, and the action string
  # echoes back whatever case the command was written in ("SQL TRUNCATE" for
  # one agent, "SQL truncate" for the next) — a rule that only matched one of
  # them would look like it worked until the day it silently did not.
  shopt -q nocasematch && was_set=1
  shopt -s nocasematch
  # `|| [ -n "$p" ]` so a final line without a trailing newline still counts.
  while IFS='|' read -r p b t a || [ -n "$p" ]; do
    p="$(guard_trim "$p")"
    case "$p" in ''|'#'*) continue ;; esac
    b="$(guard_trim "${b:-}")"
    t="$(guard_trim "${t:-}")"
    a="$(guard_trim "${a:-}")"
    [ -n "$b" ] || continue
    [ -n "$t" ] || t='*'
    [ -n "$a" ] || a='*'
    case "$p" in "~/"*) p="$HOME/${p#\~/}" ;; esac
    p="${p%/}"
    # The rule covers the project directory and everything under it, and is a
    # glob like the other fields, so `~/work/*-bench` and a bare `*` (every
    # project on this machine — think twice) both work.
    case "$GUARD_CWD/" in $p/*) ;; *) continue ;; esac
    [ "$b" = '*' ] || [ "$b" = "$bin" ] || continue
    # Unquoted on purpose: these are globs, and the right-hand side of [[ == ]]
    # is not word-split, so a target glob may contain spaces ("host bench-db*").
    [[ "$target" == $t ]] || continue
    [[ "$action" == $a ]] || continue
    rc=0
    break
  done < "$GUARD_ALLOW_FILE"
  [ "$was_set" = 1 ] || shopt -u nocasematch
  return $rc
}

# --- segmentation / tokenizing ----------------------------------------------

# Split a command line into rough simple-command segments, one per line.
# Over-splitting is harmless: a fragment that no longer starts with the binary
# is simply not treated as an invocation of it.
# The trailing newline matters: callers invoke this in a loop (one script body
# or one make recipe at a time) and append the results. Without it the last
# command of one body and the first of the next merge into a single line, and
# `bash a.sh && bash b.sh` ends up classifying `…/srv/appkubectl --context
# production delete …` — one token that matches no guard, so neither prompts.
#
# Segments never carry a marker: `#guard-` becomes `#guard_` in the text being
# split. Markers are printed by the helpers at the start of a line, and a command
# or script that merely contains the text — this plugin's own env-guard.sh does,
# in its case patterns — otherwise forged one: running it asked that "`` output
# is piped into ``". A line that *starts* with `#guard-src:` is kept, because
# guard_heredoc_bodies hands its labels through here (and defuses its body lines
# itself); forging one elsewhere could only relabel a prompt, not cause or
# suppress one. Free unless the text is there.
guard_segments() {
  local s="$1"
  case "$s" in *'#guard-'*) s=$(printf '%s\n' "$s" | sed '/^#guard-src:/!s/#guard-/#guard_/g') ;; esac
  printf '%s\n' "$s" | tr $';|&(){}`\n' $'\n\n\n\n\n\n\n\n'
}

# guard_normalize <text> — <text> as one simple command per line sees it, into
# $GUARD_NORMAL: backslash-newline joined, comments gone, and the redirections
# spelled with an `&` or a second `|` rewritten so that every `&` and `|` left
# separates something.
#
# Everything downstream splits on newline, `;`, `&` and `|` without looking at
# quotes. A continued line therefore used to arrive as two halves, neither of
# them an invocation of anything, `git push --force origin main 2>&1` as a push
# to a branch called `2>`, and a trailing `# try --dry-run first` as a flag.
#
# Comments and joins need to know what is quoted, hence the context stack.
# Heredoc bodies are copied verbatim: joining a line of one with its terminator
# would turn the rest of the command into body. `2>&1` and a plain `${NAME}`
# mean nothing else inside quotes either, and a quoted string is often the
# script of a `sh -c`, so those are rewritten everywhere.
#
# Text the stack does not balance on (a script cut off at 64 KB, another
# language's quoting) goes through a second time without quote tracking, where
# comments stay: dropping text the scan has misread could drop a command.
GUARD_NORMAL=''
guard_normalize() {
  GUARD_NORMAL="$1"
  case "$1" in
    *'\
'*|*'#'*|*'>&'*|*'<&'*|*'&>'*|*'|&'*|*'>|'*|*'${'*) ;;
    *) return 0 ;;
  esac
  GUARD_NORMAL=$(printf '%s\n' "$1" | LC_ALL=C awk "$GUARD_NORMALIZE_AWK") \
    || GUARD_NORMAL=$(printf '%s\n' "$1" | LC_ALL=C awk -v plain=1 "$GUARD_NORMALIZE_AWK") \
    || GUARD_NORMAL="$1"
}

# Contexts on the stack: N command line, P $( or (, B backtick, E ${ }, D and S
# double and single quotes, X $'…', A $((…)).
GUARD_NORMALIZE_AWK='
  { text = text $0 "\n" }

  function out(c) { chunk = chunk c; last = c; if (++fill >= 512) { O[++no] = chunk; chunk = ""; fill = 0 } }
  function push(x) { st[++sp] = x }
  function pop() { if (sp > 1) sp-- }
  function word_start() { return last == "" || index(" \t\n;&|()", last) }

  # The delimiter of the heredoc opened at C[i]; the same shapes the body
  # walkers of guard-lib.sh accept, so both see the same body.
  function heredoc(i,   dash, d, q) {
    if (C[i] == "-") { dash = 1; i++ }
    while (C[i] == " " || C[i] == "\t") i++
    q = C[i]
    if (q == "\"" || q == "\047") {
      for (i++; i <= n && C[i] != q && C[i] != "\n"; i++) d = d C[i]
    } else {
      if (q == "\\") i++
      if (C[i] !~ /[A-Za-z_]/) return
      for (; i <= n && C[i] ~ /[A-Za-z0-9_]/; i++) d = d C[i]
    }
    if (d != "") { np++; delim[np] = d; dashed[np] = dash }
  }

  # Copies the pending bodies that start at C[i]; returns the index after them.
  function bodies(i,   k, line, t) {
    for (k = 1; k <= np; k++) {
      while (i <= n) {
        line = ""
        for (; i <= n && C[i] != "\n"; i++) { line = line C[i]; out(C[i]) }
        out("\n"); i++
        t = line
        if (dashed[k]) sub(/^\t+/, "", t)
        if (t == delim[k]) break
      }
    }
    np = 0
    return i
  }

  # Length of a redirection onto another descriptor (`2>&1`, `>&-`) at C[i].
  function dup(i,   j) {
    j = i
    while (C[j] ~ /^[0-9]$/) j++
    if (j > i && !word_start()) return 0
    if (C[j] != ">" && C[j] != "<") return 0
    if (C[j + 1] != "&" || C[j + 2] !~ /^[0-9-]$/) return 0
    j += 2
    while (C[j] ~ /^[0-9-]$/) j++
    return (C[j] ~ /^[A-Za-z_\/.]$/) ? 0 : j - i
  }

  END {
    n = split(text, C, "")
    push(plain ? "S" : "N")
    for (i = 1; i <= n; i++) {
      c = C[i]; d = C[i + 1]; x = st[sp]
      cmd = (x == "N" || x == "P" || x == "B")

      if (x == "A") {
        if (c == "(") depth++
        if (c == ")" && --depth == 0) pop()
        out(c); continue
      }
      if (c == "\\") {
        if (d == "\n" && x != "X" && !(plain && index(text, "<<"))) { i++; continue }
        out(c); if (x != "S" && i < n) { out(d); i++ }
        continue
      }
      if (x == "X") { if (c == "\047") pop(); out(c); continue }

      if (c ~ /[0-9<>]/ && (len = dup(i))) { out(" "); i += len - 1; continue }
      if (c == "&" && d == ">") continue
      if (c == ">" && (d == "&" || d == "|") && C[i + 2] != ">") { out(c); i++; continue }
      if (c == "|" && d == "&") { out(c); i++; continue }
      if (c == "$" && d == "{" && C[i + 2] ~ /[A-Za-z_]/) {
        for (j = i + 2; C[j] ~ /^[A-Za-z0-9_]$/; j++) ;
        if (C[j] == "}" && C[j + 1] !~ /^[A-Za-z0-9_]$/) {
          out("$"); for (i += 2; i < j; i++) out(C[i])
          continue
        }
      }

      if (x == "S") { if (c == "\047" && !plain) pop(); out(c); continue }
      if (c == "\"") { if (x == "D") pop(); else push("D"); out(c); continue }
      if (c == "`")  { if (x == "B") pop(); else push("B"); out(c); continue }
      if (c == "$" && d == "{") { push("E"); out(c); out(d); i++; continue }
      if (c == "$" && d == "(") {
        out(c); out(d); i++
        if (C[i + 1] == "(") { push("A"); depth = 1 } else push("P")
        continue
      }
      if (x == "E" && c == "}") { pop(); out(c); continue }
      if (x == "D") { out(c); continue }
      if (c == "$" && d == "\047") { push("X"); out(c); out(d); i++; continue }
      if (c == "\047") { push("S"); out(c); continue }
      if (!cmd) { out(c); continue }

      if (c == "(") { push("P"); out(c); continue }
      if (c == ")") { if (x == "P") pop(); out(c); continue }
      if (c == "#" && word_start()) {
        # A provenance marker from guard_heredoc_bodies.
        if (last != "\n" && last != "" || substr(text, i, 11) != "#guard-src:")
          while (i < n && C[i + 1] != "\n") i++
        else
          for (; i <= n && C[i] != "\n"; i++) out(C[i])
        if (C[i] == "\n") i--
        continue
      }
      if (c == "<" && d == "<") {
        out(c); out(d); i++
        if (C[i + 1] == "<") { out("<"); i++ } else heredoc(i + 1)
        continue
      }
      out(c)
      if (c == "\n" && np) i = bodies(i + 1) - 1
    }
    if (sp > 1 && !plain) exit 1
    for (i = 1; i <= no; i++) printf "%s", O[i]
    printf "%s", chunk
  }'

# guard_text_segments <text> — the segments of a piece of shell script.
guard_text_segments() {
  guard_normalize "$1"
  guard_segments "$(guard_strip_heredocs "$GUARD_NORMAL")"
}

# guard_strip_heredocs <command> — the command with every heredoc *body*
# removed, keeping the line that opens it.
#
# A heredoc body is data being written somewhere, not a command being run.
# `cat > runbook.md <<'EOF' … kubectl --context production delete pod … EOF`
# documents a command; it does not execute one, and segmenting on newlines made
# every line of that body look like an invocation. Documenting a destructive
# command is the single most common way to trip a guard that has no idea the
# text is going into a file.
#
# The opening line is kept on purpose, because it can be a real command in its
# own right: `kubectl --context production apply -f - <<'EOF'` really does apply.
guard_strip_heredocs() {
  local line delim='' dashed=0 trimmed spec
  while IFS= read -r line; do
    if [ -n "$delim" ]; then
      trimmed="$line"
      # Only `<<-` permits an indented terminator, and only with tabs. Being
      # stricter than bash here would end the body early and hand the rest of
      # the document back to the classifier.
      if [ "$dashed" = 1 ]; then
        while [ "${trimmed#	}" != "$trimmed" ]; do trimmed="${trimmed#	}"; done
      fi
      [ "$trimmed" = "$delim" ] && delim=''
      continue
    fi
    printf '%s\n' "$line"
    # `<<<` is a herestring with no body, and `$((1<<3))` is a shift; neither
    # matches the delimiter pattern, so neither opens a body here.
    case "$line" in
      *'<<'*)
        spec=$(printf '%s' "$line" | sed -nE 's/.*<<(-?)[[:space:]]*("([^"]+)"|'"'"'([^'"'"']+)'"'"'|([A-Za-z_][A-Za-z0-9_]*)).*/\1\3\4\5/p')
        case "$spec" in
          '') ;;
          -*) dashed=1; delim="${spec#-}" ;;
          *)  dashed=0; delim="$spec" ;;
        esac ;;
    esac
  done <<EOF
$1
EOF
}

# Interpreter APIs that hand a string to a shell or exec a program, named the
# same way in whatever language they appear in. `$( )` is deliberately absent —
# that is the shell's own syntax, handled precisely by guard_heredoc_expansions,
# and inside a *quoted* heredoc the shell never evaluates it anyway. Syntax that
# only means "run this" in some languages lives in the per-language sets below,
# which guard_exec_re adds according to who consumes the body.
GUARD_EXEC_HINTS='os\.system|os\.popen|os\.exec|os\.spawn|subprocess|pty\.spawn|commands\.getoutput|shell_exec|proc_open|passthru|popen\(|system\(|system2|exec\(|Open3|IO\.popen|Process\.spawn|Kernel#?\.?(system|spawn)|child_process|execSync|spawnSync|execFileSync|execa|Bun\.spawn|Deno\.Command|plumbum|processx|do[[:space:]]+shell[[:space:]]+script'
# Two that need a boundary of their own rather than a bare name. `sh.kubectl(…)`
# is the python sh module calling a binary by attribute, and a plain `sh\.` would
# also read `deploy.sh.bak` as one. invoke and fabric run commands through a bare
# `run(…)` that is indistinguishable from any other function, so the import is
# the only text that says a shell is involved at all.
GUARD_EXEC_HINTS="$GUARD_EXEC_HINTS"'|(^|[^A-Za-z0-9_.])sh\.[A-Za-z_]|from[[:space:]]+(invoke|fabric)[[:space:]]+import|(invoke|fabric)\.(run|sudo)'
GUARD_EXEC_HINTS="$GUARD_EXEC_HINTS"'|(sh|bash|zsh|ash|dash)[[:space:]]+-c'
# Exec syntax that is exec syntax only in the language holding it. A backtick in
# a Ruby, Perl or PHP script runs a command; the same backtick in a python
# heredoc writing Markdown is a code span in prose, and reading that as an
# invocation is exactly the writing-vs-executing mistake. `%x[…]` belongs here
# too — and note the delimiter class: Ruby takes any bracket, and the old
# `%x[({]` left out the `[` form, so `%x[kubectl delete …]` matched nothing.
GUARD_EXEC_HINTS_BACKTICK='`|qx[[({/|!]|%x[[({/|!]|["'"'"']-\|["'"'"']'
# zx's $`…` runs a command; a template literal is otherwise just a string.
GUARD_EXEC_HINTS_TEMPLATE='\$`'
# expect's whole purpose is driving a program it spawns.
GUARD_EXEC_HINTS_SPAWN='(^|[^A-Za-z0-9_.])spawn[[:space:]]'
# Ways a program writes a file, for guard_inline_scripts: the question there is
# only whether the body creates the script it is about to run, never what the
# script says, so a name is enough and nothing needs parsing.
## Network reads in the languages whose bodies guard_inline_scripts looks at:
## python, node/deno/bun, ruby, perl, php.
GUARD_FETCH_HINTS='urlopen|urlretrieve|urllib|requests\.(get|post)|httpx|http\.client|aiohttp|fetch\(|https?\.get|axios|net/http|open-uri|Net::HTTP|LWP|HTTP::Tiny|file_get_contents\([^)]*https?:|curl_exec|socket'
GUARD_FILE_WRITE_HINTS='\.write|write_text|write_bytes|writelines|open\([^)]*[,(][[:space:]]*.[wa]'

# Who consumes a heredoc decides what the body *is*.
#
# A shell (or ssh, which is a shell on another machine) executes every line of
# it: the body is a script, and is classified as one. A non-shell interpreter
# executes it as code in another language, where the only thing we can spot is
# a call into an exec API. Everything else — `git commit -F -`, `cat > file`,
# `tee`, `jq`, `kubectl apply -f -` — is being handed data, and data that
# happens to contain the word `kubectl` is not an invocation. Which of the three
# it is comes from guard_heredoc_runs, not from these lists alone: a transport
# hands the body on to whatever it was told to run.
GUARD_HEREDOC_SHELL_HEADS='sh|bash|zsh|ksh|dash|ash|fish|pwsh|powershell|csh|tcsh|ssh'
# Matched with an optional version suffix (see guard_heredoc_is_interp), because
# `python3.12 - <<'PY'` is python and a list can only ever name the versions
# someone has already installed.
GUARD_HEREDOC_INTERP_HEADS='python|python2|python3|ruby|perl|node|php|lua|deno|bun|Rscript|osascript|julia|expect|tsx|ts-node|awk|gawk|mawk|nawk'
# awk takes its program from stdin only with `-f -`; every other `awk … <<EOF`
# is feeding it data, and reading a data body as code is the mistake in the
# other direction.
GUARD_HEREDOC_PROGRAM_FLAG='awk|gawk|mawk|nawk'
# Container runtimes are transport, not the consumer: `docker exec -i box bash
# <<EOF` runs the body in a shell. The word that runs it appears later on the
# line — and it need not be a shell, `docker exec -i box python3 -` is as real
# as the bash form. ssh is both: a shell by default, transport when the command
# it is given names an interpreter.
GUARD_HEREDOC_TRANSPORTS='docker|podman|nerdctl|lima|colima|kubectl|ssh'
# Every word that could make a heredoc body executable, as one word-bounded
# regex. A consumer that never appears anywhere in the command cannot appear on
# a heredoc's opening line either, so this is a sound necessary condition — and
# it is what keeps `cat > notes.md <<'EOF' … EOF`, far and away the most common
# heredoc there is, from walking its own body twice to learn that `cat` runs
# nothing. Word boundaries matter: a plain `*sh*` glob matches "should".
GUARD_HEREDOC_EXEC_RE='(^|[^A-Za-z0-9_./-])(sh|bash|zsh|ksh|dash|ash|fish|pwsh|powershell|csh|tcsh|ssh|python|python2|python3|ruby|perl|node|php|lua|deno|bun|Rscript|osascript|julia|expect|tsx|ts-node|awk|gawk|mawk|nawk|docker|podman|nerdctl|lima|colima|kubectl)([^A-Za-z0-9_-]|$)'

# guard_head_word <segment> — basename of the segment's command word, after env
# assignments and transparent wrappers, into $GUARD_HEAD_WORD. Non-zero when the
# segment has none.
#
# Sets a global rather than printing: every caller runs it per segment or per
# pipe stage, and `x=$(guard_head_word …)` is a fork each time — worth ~9ms on a
# command with a few segments, which is most of them.
GUARD_HEAD_WORD=''
guard_head_word() {
  local i=0 n
  GUARD_HEAD_WORD=''
  guard_tokenize "$1"
  n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    case "${GUARD_TOKENS[$i]}" in
      [A-Za-z_]*=*)                        i=$((i + 1)); continue ;;
      sudo|env|nohup|time|exec|stdbuf|doas) i=$((i + 1)); continue ;;
      # Compound-command keywords. A segment cut out of `for f in *; do bash x`
      # or `if ok; then bash x` still carries the keyword where the command
      # word should be, so a heredoc opened inside a loop body read as being
      # consumed by `do` — which runs nothing, so the body became data.
      do|then|else|elif)                   i=$((i + 1)); continue ;;
      # Runners that exist to launch someone else's command word: `uvx python -`
      # and `npx tsx -` really are python and tsx, and a heredoc behind one read
      # as being consumed by a program that runs nothing. Their own flags go
      # with them — and timeout's duration, which is the only bare word here
      # that is an argument rather than the command.
      timeout|xargs|uvx|npx|bunx|pnpx)
        i=$((i + 1))
        while [ $i -lt $n ]; do
          case "${GUARD_TOKENS[$i]}" in
            -*|[0-9]*|'{}') i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        continue ;;
      # These launch one only via `run`: `uv run python -` is python, while
      # `uv pip install …` and `poetry add …` are the tool's own commands.
      uv|poetry|pipenv|pdm|rye|hatch)
        if [ $((i + 1)) -lt $n ] && [ "${GUARD_TOKENS[$((i + 1))]}" = run ]; then
          i=$((i + 2)); continue
        fi
        break ;;
    esac
    break
  done
  [ $i -lt $n ] || return 1
  GUARD_HEAD_WORD="${GUARD_TOKENS[$i]##*/}"
  return 0
}

# guard_heredoc_consumer <opening-line> — the command that actually consumes
# the heredoc opened on this line, into $GUARD_HEAD_WORD. Non-zero when the
# line has no command word at all.
#
# Not the head word of the *line*: `cd /repo && bash <<'EOF'` is consumed by
# bash, not by cd. Reading the line head made every heredoc sitting behind a
# `cd …  &&`, a `;`, a pipe or a loop keyword look like it was handed to
# something that runs nothing — so a script arriving on stdin was filed as
# data and executed unguarded. One question, asked in three places
# (guard_heredoc_bodies for both execution modes, guard_inline_scripts for
# write-then-run), so all three had the same hole.
#
# The consumer is the last simple command before the operator. Both walkers
# resolve the *last* `<<` on the line — their spec regex is greedy — so the
# truncation matches, and they cannot disagree about which heredoc is opening.
# Everything else about the line (redirect targets, the shell word a transport
# runs) is still read from the whole line, because `cat <<'EOF' > out.sh` puts
# it on the far side of the operator.
#
# Pure parameter expansion: `${pre##*X}` is the text after the last X, so the
# shortest of those candidates is the text after the latest separator of any
# kind. No fork, and nothing that scales with the body — this runs per opening
# line, and `guard_segments` here would be a fork per heredoc in the command.
guard_heredoc_consumer() {
  local pre="${1%<<*}" cand tail sep
  tail="$pre"
  for sep in ';' '&' '|' '(' ')' '{' '}' '`'; do
    cand="${pre##*"$sep"}"
    [ ${#cand} -lt ${#tail} ] && tail="$cand"
  done
  guard_head_word "$tail"
}

# guard_heredoc_is_interp <word> [opening-line] — 0 when <word> runs a heredoc
# body as code in its own language.
guard_heredoc_is_interp() {
  local w="$1" line="${2:-}"
  [[ "$w" =~ ^($GUARD_HEREDOC_INTERP_HEADS)([0-9]+(\.[0-9]+)*)?$ ]] || return 1
  # The version suffix is matched rather than listed because a list can only
  # name the interpreters someone has already installed: `python3.12 - <<'PY'`
  # is python, and so is whatever the next machine ships.
  if [[ "$w" =~ ^($GUARD_HEREDOC_PROGRAM_FLAG)$ ]]; then
    case " $line " in *' -f'*) ;; *) return 1 ;; esac
  fi
  return 0
}

# guard_heredoc_runs <consumer> <opening-line> — how the body will be run, into
# $GUARD_HEREDOC_RUNS (`shell` or `interp`), and what to attribute it to, into
# $GUARD_HEREDOC_BY. Non-zero when nothing on the line runs it, i.e. the body is
# data.
#
# The consumer names a program, but not always the one that executes the body.
# `docker exec -i box python3 -` and `ssh buildhost python3 -` both hand it to
# python on the far side, and reading only the consumer made the first data and
# the second a shell *script* — the worse of the two, because python source read
# line by line as shell classifies as nothing at all and says so with confidence.
# So a transport is resolved to the first shell or interpreter word after it, and
# only falls back to "shell" when it names none. ssh is in both lists for exactly
# this: a shell by default, transport the moment it is handed a command.
GUARD_HEREDOC_RUNS=''
GUARD_HEREDOC_BY=''
guard_heredoc_runs() {
  local consumer="$1" line="$2" w i=0 n shell=0 transport=0
  GUARD_HEREDOC_RUNS=''
  GUARD_HEREDOC_BY="$consumer"
  if guard_heredoc_is_interp "$consumer" "$line"; then
    GUARD_HEREDOC_RUNS='interp'
    return 0
  fi
  [[ "$consumer" =~ ^($GUARD_HEREDOC_SHELL_HEADS)$ ]] && shell=1
  [[ "$consumer" =~ ^($GUARD_HEREDOC_TRANSPORTS)$ ]] && transport=1
  if [ $transport = 1 ]; then
    guard_tokenize "$line"
    n=${#GUARD_TOKENS[@]}
    # Past the consumer's own token first, or `ssh` answers for the `python3`
    # it was told to run.
    while [ $i -lt $n ]; do
      w="${GUARD_TOKENS[$i]##*/}"
      i=$((i + 1))
      [ "$w" = "$consumer" ] && break
    done
    while [ $i -lt $n ]; do
      w="${GUARD_TOKENS[$i]##*/}"
      i=$((i + 1))
      if [[ "$w" =~ ^($GUARD_HEREDOC_SHELL_HEADS)$ ]]; then
        GUARD_HEREDOC_RUNS='shell'
        return 0
      fi
      if guard_heredoc_is_interp "$w" "$line"; then
        # Attributed to the interpreter, not the transport: it is what decides
        # which syntax in the body is a call (see guard_exec_re).
        GUARD_HEREDOC_RUNS='interp'
        GUARD_HEREDOC_BY="$w"
        return 0
      fi
    done
  fi
  [ $shell = 1 ] || return 1
  GUARD_HEREDOC_RUNS='shell'
  return 0
}

# guard_heredoc_bodies <command> [all|unquoted|shell|interp]
# Prints heredoc bodies, one line each:
#
#   all       every body (what a caller wanting raw text asks for)
#   unquoted  only bodies whose delimiter was unquoted (`<<EOF`, not `<<'EOF'`),
#             i.e. the ones the shell still expands
#   shell     only bodies a shell or ssh executes
#   interp    only bodies another language's interpreter executes
#
# The two execution modes prefix each body with a `#guard-src:` provenance
# marker naming the consumer, so a prompt can say where the command came from.
# Markers are inert: guard_embedded_invocation already skips a `#`-headed
# segment and guard_invocation cannot match one.
#
# The walk mirrors guard_strip_heredocs; it runs only under the same `<<` glob,
# so the common command pays nothing for it.
guard_heredoc_bodies() {
  local want="${2:-all}"
  local line delim='' dashed=0 quoted=0 trimmed spec body emit=0 consumer=''
  while IFS= read -r line; do
    if [ -n "$delim" ]; then
      trimmed="$line"
      if [ "$dashed" = 1 ]; then
        while [ "${trimmed#	}" != "$trimmed" ]; do trimmed="${trimmed#	}"; done
      fi
      [ "$trimmed" = "$delim" ] && { delim=''; continue; }
      case "$line" in *'#guard-'*) line="${line//\#guard-/#guard_}" ;; esac
      [ "$emit" = 1 ] && printf '%s\n' "$line"
      continue
    fi
    case "$line" in
      *'<<'*)
        spec=$(printf '%s' "$line" | sed -nE 's/.*<<(-?)[[:space:]]*("[^"]+"|'"'"'[^'"'"']+'"'"'|\\[A-Za-z_][A-Za-z0-9_]*|[A-Za-z_][A-Za-z0-9_]*).*/\1 \2/p')
        [ -n "$spec" ] || continue
        case "$spec" in
          -*) dashed=1 ;;
          *)  dashed=0 ;;
        esac
        body="${spec#* }"
        case "$body" in
          \"*|\'*|\\*) quoted=1 ;;
          *)           quoted=0 ;;
        esac
        # Strip whichever wrapper marked it quoted.
        body="${body#[\"\'\\]}"; body="${body%[\"\']}"
        delim="$body"
        emit=0
        case "$want" in
          all)      emit=1 ;;
          unquoted) [ "$quoted" = 0 ] && emit=1 ;;
          shell|interp)
            guard_heredoc_consumer "$line" || GUARD_HEAD_WORD=''
            consumer="$GUARD_HEAD_WORD"
            if [ -n "$consumer" ] && guard_heredoc_runs "$consumer" "$line"; then
              [ "$GUARD_HEREDOC_RUNS" = "$want" ] && emit=1
            fi
            [ "$emit" = 1 ] && printf '#guard-src:heredoc into %s\n' "$GUARD_HEREDOC_BY" ;;
        esac ;;
    esac
  done <<EOF
$1
EOF
  return 0
}

# guard_heredoc_script_bodies <command> — the segments of every heredoc body a
# shell or ssh executes.
#
# `bash <<'EOF' … kubectl --context production delete pod api … EOF` is not a
# document, it is a script arriving on stdin, and stripping the body as data
# made it — and the `ssh host <<'EOF'` form, which runs on another machine
# entirely — completely silent. Classified like a script file, so the prompt
# names the real target rather than throwing up its hands at an opaque body.
guard_heredoc_script_bodies() {
  guard_text_segments "$(guard_heredoc_bodies "$1" shell)"
}

# guard_heredoc_expansions <command> — the command substitutions the shell would
# actually run while writing an unquoted heredoc, one per line.
#
# `cat > runbook.md <<EOF … kubectl delete … EOF` is documentation and must stay
# silent (guard_strip_heredocs drops the whole body for exactly that reason).
# But an *unquoted* delimiter still expands, so
#   python3 - <<EOF
#   x = "$(kubectl --context production delete pod api)"
#   EOF
# runs the delete before python3 ever sees a byte. Pulling just the substitution
# out gives the classifier a real invocation with a resolvable target, instead of
# either missing it or prompting on prose.
guard_heredoc_expansions() {
  guard_heredoc_bodies "$1" unquoted \
    | grep -oE '\$\([^()]*\)|`[^`]*`' 2>/dev/null \
    | sed -e 's/^\$(//' -e 's/^`//' -e 's/)$//' -e 's/`$//'
}

# guard_exec_re — the exec-API regex to read this body with, into
# $GUARD_EXEC_RE: the language-agnostic set, plus whatever counts as exec syntax
# in the languages that actually consume a body here. The consumer is already
# recorded in the body's `#guard-src:` marker, so this is a glob rather than a
# fork, and it is cached because guard_heredoc_shells_out runs once per guarded
# binary while the answer does not vary between them.
GUARD_EXEC_RE=''
guard_exec_re() {
  [ -n "$GUARD_EXEC_RE" ] && return 0
  GUARD_EXEC_RE="$GUARD_EXEC_HINTS"
  case "$GUARD_HEREDOC_BODY" in
    *'heredoc into ruby'*|*'heredoc into perl'*|*'heredoc into php'*|*'heredoc into julia'*)
      GUARD_EXEC_RE="$GUARD_EXEC_RE|$GUARD_EXEC_HINTS_BACKTICK" ;;
  esac
  case "$GUARD_HEREDOC_BODY" in
    *'heredoc into node'*|*'heredoc into deno'*|*'heredoc into bun'*|*'heredoc into tsx'*|*'heredoc into ts-node'*)
      GUARD_EXEC_RE="$GUARD_EXEC_RE|$GUARD_EXEC_HINTS_TEMPLATE" ;;
  esac
  case "$GUARD_HEREDOC_BODY" in
    *'heredoc into expect'*) GUARD_EXEC_RE="$GUARD_EXEC_RE|$GUARD_EXEC_HINTS_SPAWN" ;;
  esac
  return 0
}

# guard_heredoc_shells_out <binary>
# 0 when a heredoc body hands <binary> to an interpreter API that can run it —
# `python3 - <<'PY' … subprocess.run(['kubectl','delete',…]) … PY` — in a way
# that has to be asked about. GUARD_HEREDOC_ACTION names the verb when one was
# read. Writing chart YAML or a pipeline file trips none of it and stays quiet.
#
# The body is another language's source, so there is no argv to classify — but
# the *text of the call* names the verb, and reading it with the profile's own
# classifier is what keeps this in step with the guard it belongs to. Three
# outcomes per mention:
#
#   destructive verb   ask, naming it    subprocess.run(['git','push','--force',…])
#   read-only verb     mention is clear  subprocess.run(['git','grep',…])
#   no verb at all     ask               subprocess.run(['git'] + sys.argv[1:])
#
# Asking on every mention was the older rule, and it cost more than it bought:
# `git grep`, `kubectl get` and `terraform show` inside a python one-liner are
# routine analysis, and a guard that prompts on those gets approved by reflex —
# exactly where it then fails to protect the push that rewrites main. The third
# outcome is what keeps that from being a bypass: an argv assembled at runtime
# reads as unclassifiable, not as safe.
#
# Classification proper lives in env-guard.sh (guard_classify, and whatever
# guard_classify_extra the profile defines); this only turns the call text back
# into an argv for it. That is deliberate — `terraform state list` and
# `terraform state rm` differ by a word the profile already knows how to read,
# and a second vocabulary here would drift from the first one.
GUARD_HEREDOC_ACTION=''
GUARD_HEREDOC_MANY=0
guard_heredoc_shells_out() {
  local bin="$1" tails tail seg n=0
  GUARD_HEREDOC_ACTION=''
  GUARD_HEREDOC_MANY=0
  [ -n "${GUARD_HEREDOC_BODY:-}" ] || return 1
  guard_exec_re
  printf '%s' "$GUARD_HEREDOC_BODY" | grep -qE "$GUARD_EXEC_RE" || return 1
  # Every mention of the binary with the text that follows it on that line.
  # Bounded on purpose: this slice is what gets expanded and tokenized below,
  # and an unbounded one puts a 9 KB single-line payload through a quadratic
  # ${var//…} under bash 3.2 (the 44-second case in CLAUDE.md). 80 is past the
  # longest `--context … delete …` prefix worth reading; anything further is a
  # later call, and guard_subcommand takes the first verb regardless.
  #
  # A binary can be named by path — `subprocess.run(['/usr/local/bin/kubectl',
  # 'delete',…])` is the same call as the bare name, and guard_invocation below
  # already compares basenames — so a run of `dir/` components may precede it.
  # What must NOT precede it is a bare `.`, or `/repo/.git/config` would read as
  # an invocation of git. The tail is mandatory for the same reason: the name
  # has to *end* where the binary does, or `feature/gitignore` reads as a
  # mention of git with no verb, i.e. as a reason to ask. `sh.` is the one
  # attribute form allowed through, because the python sh module spells a call
  # `sh.kubectl('delete',…)`; it fails guard_invocation below and asks, which is
  # the right answer for a call whose verb is in a place argv never puts it.
  tails=$(printf '%s' "$GUARD_HEREDOC_BODY" \
    | grep -oE "(^|[^A-Za-z0-9_./-])(sh\.|[A-Za-z0-9_.~-]*/)*$bin([^A-Za-z0-9_-].{0,80}|\$)") || return 1
  [ -n "$tails" ] || return 1
  # A style whose verb never reaches argv cannot be cleared by reading the call
  # text: for mysql/psql the verb is a SQL keyword inside a payload, so every
  # mention stays unreadable and the old blanket behaviour is the right one.
  # Defensive, not load-bearing — the loop below has no `sql` arm either, so
  # the decision is the same without this line. What it buys is that the SQL
  # classifier is never entered with a $GUARD_SEG belonging to some other
  # segment, which is how it would come to name a verb that is not there.
  case "$GUARD_STYLE" in sql) return 0 ;; esac

  while IFS= read -r tail; do
    [ -n "$tail" ] || continue
    # Bounded, because clearing a mention costs a tokenize and a classify and
    # the old rule paid for neither — it asked on the first one and returned.
    # Forty calls to the same guarded binary is not the read-only analysis this
    # exemption exists for, and reading ten thousand of them is the "Bash call
    # that never returns" this file is otherwise careful about. Past the cap it
    # stops reading and asks, which is what an unread mention always means.
    n=$((n + 1))
    if [ $n -gt 40 ]; then
      GUARD_HEREDOC_MANY=1
      return 0
    fi
    # The call text as argv. Quotes, commas and brackets are what the language
    # uses where a shell would have used spaces; the window is short, so the
    # expansion is cheap. Anything the split leaves attached to the binary
    # (`sh.kubectl`, `BIN=kubectl`) fails guard_invocation below and asks.
    seg="${tail//[\'\"\`,()\[\]]/ }"
    guard_invocation "$bin" "$seg" || return 0
    if guard_classify; then
      GUARD_HEREDOC_ACTION="$GUARD_ACTION"
      return 0
    fi
    # Not destructive — but "no verb found" returns the same way, and the two
    # must not be confused here. Only a verb the profile recognises clears a
    # mention; silence on an unrecognised one is how a runtime-assembled
    # command would walk straight through.
    case "$GUARD_STYLE" in
      vocab)      [ -n "$GUARD_SUB" ] && continue ;;
      positional) guard_pos_match "${GUARD_DESTRUCTIVE}|${GUARD_READONLY}" >/dev/null && continue ;;
    esac
    return 0
  done <<EOF
$tails
EOF
  return 1
}

# --- executed scripts -------------------------------------------------------

# guard_script_path <segment> [nofs] — the script file this segment executes,
# into $GUARD_SCRIPT_PATH. Covers `bash deploy.sh`, `sh -e deploy.sh`,
# `source ./env.sh` and `./deploy.sh`. `bash -c "…"` names no file — its
# string is classified as segments of its own — and neither does a directory.
# Both used to come back as one: the -c string's first word (`.` in
# `sh -c '. lib.sh; …'`), and the lone `/` guard_segments leaves of `(a)/(b)`.
# guard_inline_scripts runs without the filesystem test, and there every heredoc
# body "names" `.` and `/`, so each asked as a script written and then run.
#
# Sets a global rather than printing, for the same reason guard_head_word does:
# both callers run it once per segment, and a command substitution there is a
# fork per segment of every command.
GUARD_SCRIPT_PATH=''
GUARD_SCRIPT_BARE=0
guard_script_path() {
  local n i=0 t nofs="${2:-}"
  GUARD_SCRIPT_PATH=''
  GUARD_SCRIPT_BARE=0
  guard_tokenize "$1"
  n=${#GUARD_TOKENS[@]}
  [ $n -gt 0 ] || return 1
  while [ $i -lt $n ]; do
    case "${GUARD_TOKENS[$i]}" in
      [A-Za-z_]*=*)                       i=$((i + 1)); continue ;;
      sudo|env|nohup|time|exec|stdbuf|doas) i=$((i + 1)); continue ;;
    esac
    break
  done
  [ $i -lt $n ] || return 1
  t="${GUARD_TOKENS[$i]}"
  case "${t##*/}" in
    bash|sh|zsh|ksh|dash|source|.)
      i=$((i + 1))
      while [ $i -lt $n ]; do
        case "${GUARD_TOKENS[$i]}" in
          --*)     i=$((i + 1)); continue ;;
          -*c*)    [ "$t" = source ] || [ "$t" = . ] || return 1
                   i=$((i + 1)); continue ;;
          -o|+o)   i=$((i + 2)); continue ;;
          -*)      i=$((i + 1)); continue ;;
          *)  [ -d "${GUARD_TOKENS[$i]}" ] && return 1
              GUARD_SCRIPT_PATH="${GUARD_TOKENS[$i]}"; return 0 ;;
        esac
      done
      return 1 ;;
    *)
      # A path, not a PATH lookup — `./deploy.sh`, `/tmp/deploy.sh`.
      #
      # The executable bit is required here and not for the interpreter form
      # above, where the head word already said "run this". guard_segments
      # splits on `(`, `)` and `|`, so a *data* path lands in head position all
      # the time — `json.load(open('/tmp/data.json'))` and `>| /tmp/out.json`
      # both produce a segment that is nothing but the path. Reading those and
      # classifying their contents prompted on text inside a JSON file.
      #
      # With "nofs" the bit is not consulted, for the one caller that must not:
      # guard_inline_scripts matches against a file this command is about to
      # *create*, which by definition is neither present nor executable yet.
      case "$t" in
        ./*|../*|/*)
          [ -d "$t" ] && return 1
          [ "$nofs" = nofs ] || [ -x "$t" ] || return 1
          GUARD_SCRIPT_PATH="$t"; GUARD_SCRIPT_BARE=1; return 0 ;;
      esac
      return 1 ;;
  esac
}

# guard_redirect_target <segment> — the file the segment redirects stdout into
# (`> f`, `>> f`, `>| f`, `1> f`, and the unspaced forms), or nothing.
guard_redirect_target() {
  local i=0 n t
  guard_tokenize "$1"
  n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    case "$t" in
      '>'|'>>'|'>|'|'1>'|'1>>'|'1>|')
        i=$((i + 1))
        [ $i -lt $n ] || return 1
        printf '%s' "${GUARD_TOKENS[$i]}"; return 0 ;;
      '>'*|'1>'*)
        t="${t#1}"; t="${t#>}"; t="${t#>}"; t="${t#|}"
        [ -n "$t" ] && { printf '%s' "$t"; return 0; } ;;
    esac
    i=$((i + 1))
  done
  return 1
}

# guard_tee_target <segment> — tee's first file operand (`tee deploy.sh`).
guard_tee_target() {
  local i=0 n t
  guard_tokenize "$1"
  n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    [ "${GUARD_TOKENS[$i]##*/}" = tee ] && { i=$((i + 1)); break; }
    i=$((i + 1))
  done
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    i=$((i + 1))
    case "$t" in -*|'<<'*) continue ;; esac
    printf '%s' "$t"; return 0
  done
  return 1
}

# guard_is_text <file> — 0 when the first 1 KiB is printable text, UTF-8
# included: bytes 0x80-0xFF count as text, since byte-wise every character
# of `⚠️` or `ü` is one, and a script with either in its first KiB used to be
# skipped unread. A binary still fails, on its NULs and control bytes.
#
# `/usr/bin/python3 - <<'PY'` puts an executable *binary* in head position, and
# `head -c 65536` on a Mach-O image yields garbage segments plus `tr: Illegal
# byte sequence` on stderr. LC_ALL=C is what makes tr byte-oriented rather than
# choking on invalid UTF-8; `wc -c` rather than testing `$(…)` for emptiness
# because command substitution silently drops NUL bytes, which is most of what
# distinguishes a binary in the first place.
guard_is_text() {
  local n
  n=$(LC_ALL=C head -c 1024 "$1" 2>/dev/null | LC_ALL=C tr -d '[:print:][:space:]\200-\377' | wc -c)
  [ "${n:-1}" -eq 0 ]
}

# guard_script_bodies <segments> — the segments of every script the command
# runs, so a destructive command is caught when it is *executed* from a file
# just as it is when typed inline. Writing the script stays free; running it
# does not.
#
# One level deep and bounded (4 scripts, 64 KiB each): a guard that recursed
# through an unbounded include graph on every Bash call would cost more than it
# is worth, and the wrapper safety net still covers what it misses.
guard_script_bodies() {
  local seg file n=0
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    guard_script_path "$seg" || continue
    file="$GUARD_SCRIPT_PATH"
    [ -n "$file" ] || continue
    case "$file" in "~/"*) file="$HOME/${file#\~/}" ;; esac
    [ -f "$file" ] && [ -r "$file" ] || continue
    guard_is_text "$file" || continue
    n=$((n + 1))
    [ $n -gt 4 ] && break
    printf '#guard-src:script %s\n' "${file##*/}"
    # Full-line comments never run, and a script that documents a command in
    # one (`# then \`argocd app sync\``) asked as though it had run it. Dropped
    # before the heredoc strip, too, so a commented-out `cat <<EOF` cannot open
    # a heredoc that swallows the real lines after it.
    guard_text_segments "$(head -c 65536 "$file" 2>/dev/null | sed '/^[[:space:]]*#/d')"
  done <<EOF
$1
EOF
}

# --- a script written and run in the same command ----------------------------

# guard_inline_scripts <raw-command> <segments> — the segments of a script this
# very command writes and then executes.
#
# guard_script_bodies reads from disk, which is right for a script that already
# exists and useless for `cat > deploy.sh <<'EOF' … EOF && bash deploy.sh`: the
# hook runs *before* the command, so at classification time the file is absent
# or still holds its old contents. That made write-then-run in a single Bash
# call the one shape that could route around every guard. The body is in the
# command line, though, so it is matched to the execution by path instead of by
# reading the file.
#
# Narrow on purpose, because the ways to get this wrong are the ones that have
# already cost us. The body only *is* the file when a pass-through consumer
# writes it — `cat >`, `tee`, `echo >`, `printf >`. `python3 - <<'PY' >| out.json`
# also pairs a heredoc with a redirect, but there the body is python source and
# out.json is python's *output*; treating one as the other is exactly how a JSON
# blob came to be read as a shell script. And nothing is emitted unless the
# command also executes that path: writing a runbook stays free.
guard_inline_scripts() {
  local raw="$1" segs="$2"
  local seg path targets='|' found=0 n=0 opaque=''
  local line delim='' dashed=0 trimmed spec dl body='' consumer wrote='' emit=0 interp=''
  local derived dir="${GUARD_CWD:-$PWD}"


  # Cheap pre-filter: a command that writes no file cannot write a script —
  # unless the writing happens inside an interpreter body, where the API call
  # does it and no redirection appears on the command line at all.
  # `tee` earns its own arm because it takes the file as an operand — there is
  # no `>` anywhere in `tee deploy.sh <<'EOF'`.
  case "$raw" in
    *'>'*|*tee*|*cp' '*) ;;
    *) [ -n "${GUARD_HEREDOC_BODY:-}" ] || return 0 ;;
  esac

  # What this command executes. The filesystem is deliberately not consulted —
  # the whole point is that the file is not there yet.
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    guard_script_path "$seg" nofs || continue
    path="$GUARD_SCRIPT_PATH"
    [ -n "$path" ] || continue
    # A bare path runs only if it is executable, and "nofs" skipped that test.
    # guard_segments cuts inside quotes, so `grep -E "(a|b)" /tmp/log.txt` leaves
    # a segment headed by the log file; paired with `… > /tmp/log.txt` earlier
    # in the same command, that read as a script written and then run. A file
    # this command creates can only become executable through a chmod in it.
    if [ "$GUARD_SCRIPT_BARE" = 1 ] && [ ! -x "$path" ]; then
      case "$raw" in *chmod*"${path#./}"*) ;; *) continue ;; esac
    fi
    targets="$targets${path#./}|"
    found=1
    # Written by the interpreter itself: `python3 - <<'PY' … open('/tmp/d.sh',
    # 'w').write(…) … PY` then `bash /tmp/d.sh`. Settled after this loop.
    if [ -z "$interp" ]; then
      case "${GUARD_HEREDOC_BODY:-}" in
        *"${path#./}"*) interp="${path#./}" ;;
      esac
    fi
  done <<EOF
$segs
EOF
  [ $found -eq 1 ] || return 0
  # Naming a path is not writing it: `print(open('deploy.sh').read())` next to a
  # `bash deploy.sh` is reading a script that already exists, and prompting on it
  # would spend the prompt where nothing is being created.
  #
  # Where the body does write it, the file ends up as what it holds now — which
  # guard_script_bodies reads from disk, since the command runs it — changed by
  # a program whose text is right here. So the body is classified as the
  # script's text: anything guarded in it asks with its real target, and an
  # edit that touches nothing guarded runs, as `cat > f` of the same text
  # would. A body that downloads what it writes is `curl … | bash` in another
  # language; that content is nowhere to be read, so it still asks.
  if [ -n "$interp" ] && printf '%s' "$GUARD_HEREDOC_BODY" | grep -qE "$GUARD_FILE_WRITE_HINTS"; then
    if printf '%s' "$GUARD_HEREDOC_BODY" | grep -qE "$GUARD_FETCH_HINTS"; then
      opaque="${GUARD_HEREDOC_CONSUMER:-an interpreter} $interp"
    else
      printf '#guard-src:script %s written by %s in this command\n' \
        "${interp##*/}" "${GUARD_HEREDOC_CONSUMER:-an interpreter}"
      guard_segments "$(printf '%s\n' "$GUARD_HEREDOC_BODY" | sed '/^#guard-src:/d')"
    fi
  fi

  # `echo "kubectl … delete …" > deploy.sh`, `printf … > deploy.sh`
  local k=-1 inbody=0
  GUARD_SEGL=(); GUARD_DIRL=(); GUARD_CP_KEY=(); GUARD_CP_SRC=()
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    k=$((k + 1)); GUARD_SEGL[$k]="$seg"; GUARD_DIRL[$k]="$dir"
    # Past the command's own segments are the bodies of scripts it runs, which
    # were read from elsewhere and run from their own directory.
    case "$seg" in '#guard-src:'*) inbody=1; continue ;; esac
    # Relative sources are read from where the command will be by then.
    guard_cd "$dir" "$seg" && { dir="$GUARD_CD_DIR"; continue; }
    guard_head_word "$seg" || continue
    consumer="$GUARD_HEAD_WORD"
    if [ "$consumer" = cp ] || [ "$consumer" = command ]; then
      [ $inbody -eq 0 ] && guard_cp_record "$seg" "$dir" "$targets" "$segs" "$raw"
      continue
    fi
    case "$seg" in *'>'*) ;; *) continue ;; esac
    # tee and the heredoc form of cat are the third loop's. A tool reading
    # files on disk is classified by what it reads (guard_derived_text); any
    # other producer redirecting into a script this command runs is one whose
    # output nobody can read — `curl … > deploy.sh && bash deploy.sh` is
    # `curl … | bash` with one more step, and that one already asks.
    case "$consumer" in
      echo|printf) ;;
      tee)         continue ;;
      *)
        wrote=$(guard_redirect_target "$seg") || continue
        wrote="${wrote#./}"
        case "$targets" in *"|$wrote|"*) ;; *) continue ;; esac
        if derived=$(guard_derived_at "$k"); then
          n=$((n + 1))
          [ $n -gt 4 ] && break
          printf '#guard-src:script %s written by %s in this command\n' "${wrote##*/}" "$consumer"
          guard_text_segments "$derived"
        elif [ "$consumer" != cat ] && [ -z "$opaque" ]; then
          opaque="$consumer $wrote"
        fi
        continue ;;
    esac
    wrote=$(guard_redirect_target "$seg") || continue
    wrote="${wrote#./}"
    case "$targets" in *"|$wrote|"*) ;; *) continue ;; esac
    n=$((n + 1))
    [ $n -gt 4 ] && break
    printf '#guard-src:script %s written in this command\n' "${wrote##*/}"
    guard_segments "$(guard_pipe_text "$seg" "$consumer")"
  done <<EOF
$segs
EOF
  [ -n "$opaque" ] && printf '#guard-opaque-write %s\n' "$opaque"

  # `cat > deploy.sh <<'EOF' … EOF`, `tee deploy.sh <<'EOF' … EOF`
  while IFS= read -r line; do
    if [ -n "$delim" ]; then
      trimmed="$line"
      if [ "$dashed" = 1 ]; then
        while [ "${trimmed#	}" != "$trimmed" ]; do trimmed="${trimmed#	}"; done
      fi
      if [ "$trimmed" = "$delim" ]; then
        delim=''
        if [ "$emit" = 1 ]; then
          printf '#guard-src:script %s written in this command\n' "${wrote##*/}"
          guard_text_segments "$body"
        fi
        emit=0; body=''
        continue
      fi
      [ "$emit" = 1 ] && body="$body$line
"
      continue
    fi
    case "$line" in
      *'<<'*)
        spec=$(printf '%s' "$line" | sed -nE 's/.*<<(-?)[[:space:]]*("[^"]+"|'"'"'[^'"'"']+'"'"'|\\[A-Za-z_][A-Za-z0-9_]*|[A-Za-z_][A-Za-z0-9_]*).*/\1 \2/p')
        [ -n "$spec" ] || continue
        case "$spec" in -*) dashed=1 ;; *) dashed=0 ;; esac
        dl="${spec#* }"
        dl="${dl#[\"\'\\]}"; dl="${dl%[\"\']}"
        delim="$dl"
        body=''; emit=0; wrote=''
        guard_heredoc_consumer "$line" || GUARD_HEAD_WORD=''
        consumer="$GUARD_HEAD_WORD"
        case "$consumer" in
          cat) wrote=$(guard_redirect_target "$line") || wrote='' ;;
          tee) wrote=$(guard_tee_target "$line")      || wrote='' ;;
        esac
        if [ -n "$wrote" ]; then
          wrote="${wrote#./}"
          case "$targets" in
            *"|$wrote|"*)
              n=$((n + 1))
              [ $n -le 4 ] && emit=1 ;;
          esac
        fi ;;
    esac
  done <<EOF
$raw
EOF
  return 0
}

# --- a pipeline whose sink is a shell ----------------------------------------

# guard_shell_pipes <raw-command> — the segments of whatever a pipeline feeds
# into a shell, plus a `#guard-src:` marker naming where it came from.
#
# `cat deploy.sh | bash` is `bash deploy.sh` and `echo "kubectl … delete …" |
# sh` is that delete, but guard_segments splits on `|`, so by the time a profile
# sees them the producer and the shell are unrelated fragments and neither is an
# invocation of anything. The relationship survives only in $GUARD_RAW_CMD —
# the same problem _sql.sh already solves for `cat migrate.sql | mysql`.
#
# A producer whose text we can read is read. An opaque one (`curl … | bash`)
# gets a `#guard-opaque-pipe` line so the caller can ask: a script nobody has
# read is not a thing to discover afterwards. It is a marker rather than a
# variable because this runs in a command substitution, where an assignment
# would never reach the caller.
guard_shell_pipes() {
  local raw="$1" prod sink shead phead
  # Both conditions are necessary and cost nothing: no pipe, no pipeline, and
  # every shell this cares about — sh, bash, zsh, ksh, dash, ash — contains the
  # substring "sh", so a command without one has no shell sink. Worth the two
  # globs: `cat a.txt | sort | uniq -c` would otherwise fork awk and tokenize
  # every stage to discover there is nothing here.
  case "$raw" in *'|'*) ;; *) return 0 ;; esac
  case "$raw" in *sh*)  ;; *) return 0 ;; esac
  while IFS='	' read -r prod sink; do
    [ -n "$prod" ] && [ -n "$sink" ] || continue
    guard_head_word "$sink" || continue
    shead="$GUARD_HEAD_WORD"
    case "$shead" in sh|bash|zsh|ksh|dash|ash) ;; *) continue ;; esac
    # A shell given a script operand (or -c) is not reading stdin, and both of
    # those forms are already classified elsewhere.
    guard_sink_reads_stdin "$sink" || continue
    guard_head_word "$prod" || continue
    phead="$GUARD_HEAD_WORD"
    case "$phead" in
      cat|echo|printf)
        printf '#guard-src:pipe into %s\n' "$shead"
        guard_text_segments "$(guard_pipe_text "$prod" "$phead")" ;;
      *) printf '#guard-opaque-pipe %s %s\n' "$phead" "$shead" ;;
    esac
  done <<EOF
$(printf '%s\n' "$raw" | awk -F'|' '
  # A field runs from one `|` to the next, so it also carries whatever else
  # shares the line: `curl … | bash; echo done` has the sink `bash; echo done`,
  # which read as bash given a script operand and let the pipe through. The
  # writer is what follows the last separator before the `|`, the reader what
  # precedes the first one after it. Redirections hold an `&` that separates
  # nothing, so they are masked while cutting.
  function mask(s) { gsub(/>&/, "\001", s); gsub(/&>/, "\002", s); gsub(/<&/, "\003", s); return s }
  function unmask(s) { gsub("\001", ">\\&", s); gsub("\002", "\\&>", s); gsub("\003", "<\\&", s); return s }
  function writer(s) { s = mask(s); while (match(s, /[;&(]/)) s = substr(s, RSTART + 1); return unmask(s) }
  function reader(s) { s = mask(s); sub(/[;&)].*/, "", s); return unmask(s) }
  {
    prev = ""
    for (i = 1; i <= NF; i++) {
      # An empty field is the gap inside `||`, which is a conditional, not a
      # pipe — reset so `cat f.sh || bash` is not read as `cat f.sh | bash`.
      if ($i == "") { prev = ""; continue }
      if (prev != "") print writer(prev) "\t" reader($i)
      prev = $i
    }
  }')
EOF
  return 0
}

# guard_sink_reads_stdin <segment> — 0 when this shell invocation runs a script
# it takes from stdin, rather than from a file operand or -c. -s reads stdin
# whatever follows it, since the words after are the script's arguments; -n
# and `-o noexec` parse the script and run none of it, in every shell listed.
guard_sink_reads_stdin() {
  local i n t
  guard_tokenize "$1"
  n=${#GUARD_TOKENS[@]}
  i=0
  while [ $i -lt $n ]; do
    case "${GUARD_TOKENS[$i]}" in
      [A-Za-z_]*=*)                        i=$((i + 1)); continue ;;
      sudo|env|nohup|time|exec|stdbuf|doas) i=$((i + 1)); continue ;;
    esac
    break
  done
  i=$((i + 1))
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    case "$t" in
      -c) return 1 ;;
      # Redirections are not operands: `bash 2>&1` still reads the pipe. A bare
      # operator takes the next word as its file.
      '>'|'>>'|[0-9]'>'|[0-9]'>>') i=$((i + 2)); continue ;;
      *'>'*) i=$((i + 1)); continue ;;
      -o|+o)
        [ "$t" = -o ] && [ "${GUARD_TOKENS[$((i + 1))]:-}" = noexec ] && return 1
        i=$((i + 2)); continue ;;
      --*) i=$((i + 1)); continue ;;
      -*n*) return 1 ;;
      -*s*) return 0 ;;
      -*) i=$((i + 1)); continue ;;
      *)  return 1 ;;
    esac
  done
  return 0
}

# guard_pipe_text <producer-segment> <producer-head> — the text the producer
# writes to the pipe: the contents of the files `cat` names, or the words
# `echo`/`printf` were given.
guard_pipe_text() {
  local prod="$1" phead="$2" i=0 n t out=''
  guard_tokenize "$prod"
  n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    [ "${GUARD_TOKENS[$i]##*/}" = "$phead" ] && { i=$((i + 1)); break; }
    i=$((i + 1))
  done
  if [ "$phead" = cat ]; then
    while [ $i -lt $n ]; do
      t="${GUARD_TOKENS[$i]}"
      i=$((i + 1))
      case "$t" in -*) continue ;; esac                    # cat -n, cat -v
      case "$t" in "~/"*) t="$HOME/${t#\~/}" ;; esac
      [ -f "$t" ] && [ -r "$t" ] || continue
      guard_is_text "$t" || continue
      head -c 65536 "$t" 2>/dev/null
    done
    return 0
  fi
  # echo/printf: only the *leading* flags belong to the producer (`echo -n`,
  # `printf -v`). Everything from the first non-flag word on is the payload and
  # is kept verbatim — dropping flags there ate the `--context` out of
  # `echo "kubectl --context wonka-factory delete pod x" | sh`, and a prompt
  # that then falls back to the ambient context names the wrong cluster.
  while [ $i -lt $n ]; do
    case "${GUARD_TOKENS[$i]}" in -*) i=$((i + 1)); continue ;; esac
    break
  done
  while [ $i -lt $n ]; do
    out="$out ${GUARD_TOKENS[$i]}"
    i=$((i + 1))
  done
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

# guard_cd <dir> <segment> — the directory a `cd` segment leaves the shell in,
# resolved against <dir>, into $GUARD_CD_DIR; empty when it cannot be known
# (`cd "$X"`, `cd -`, or a relative cd from an unknown directory). Returns 1
# when the segment is not a cd at all.
GUARD_CD_DIR=''
guard_cd() {
  local dir="$1" t
  guard_head_word "$2" || return 1
  [ "$GUARD_HEAD_WORD" = cd ] || return 1
  guard_tokenize "$2"
  t=''
  local i=0 n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    [ "${GUARD_TOKENS[$i]}" = cd ] && { t="${GUARD_TOKENS[$((i + 1))]:-}"; break; }
    i=$((i + 1))
  done
  case "$t" in
    ''|'~')                  GUARD_CD_DIR="$HOME" ;;
    '~/'*)                   GUARD_CD_DIR="$HOME/${t#\~/}" ;;
    '$HOME'/*|'${HOME}'/*)   GUARD_CD_DIR="$HOME/${t#*/}" ;;
    *'$'*|*'`'*|-*)          GUARD_CD_DIR='' ;;
    /*)                      GUARD_CD_DIR="$t" ;;
    *)                       GUARD_CD_DIR="${dir:+$dir/$t}" ;;
  esac
  return 0
}

# guard_derived_text <segment> <tool> <dir> — the text a file-reading tool
# writes, as far as it can be known: the files it reads plus its own program
# text. Returns 1 when any of that cannot be read.
#
# `sed '$d' bootstrap.sh > fns.sh; source fns.sh` loads a script's functions
# without running its main line, and `git show HEAD:x.sh > old.sh; bash old.sh`
# runs the committed version of a script. Both used to ask as an opaque write,
# though what they produce is a subset of files on disk plus text on this very
# command line. Classifying the sources is a superset of the output: a guarded
# command the tool drops still asks, one it keeps is never missed. The program
# text is included with `/`, `|` and `#` read as line breaks, so a line that
# `s/^/…/` or `a\` puts into the script is classified as a line of it.
#
# Strict about operands, since a source silently left unread is a prompt
# silently skipped: every operand must be a readable text file, relative paths
# need a known <dir>, and a tool reading standard input — the tail of a pipe,
# or `-` — returns 1, because the producer is out of view.
#
# guard_tokenize drops quotes, which would split `'s/foo bar/baz/'` into two
# words and read the second as a file operand, so each quoted string is first
# swapped for one placeholder word (\001<k>) and kept whole in `quoted`. A fork,
# but this only runs for a writer whose output the same command executes.
guard_derived_text() {
  local seg="$1" tool="$2" dir="$3" i=0 n t f prog='' progset=0 files=0 valopts spec='' sub=''
  local q qn=0
  local -a quoted=()
  [ -n "$dir" ] || return 1
  while IFS= read -r q; do
    if [ $qn -eq 0 ]; then seg="$q"; else quoted[$qn]="$q"; fi
    qn=$((qn + 1))
  done <<EOF
$(printf '%s' "$seg" | LC_ALL=C awk '
  { s = s (NR > 1 ? " " : "") $0 }
  END {
    out = ""; k = 0; n = length(s); i = 1
    while (i <= n) {
      c = substr(s, i, 1)
      if (c == "\047" || c == "\"") {
        j = i + 1
        while (j <= n && substr(s, j, 1) != c) j++
        q[++k] = substr(s, i + 1, j - i - 1)
        out = out " \001" k " "
        i = j + 1
        continue
      }
      out = out c; i++
    }
    print out
    for (m = 1; m <= k; m++) print q[m]
  }')
EOF
  guard_tokenize "$seg"
  n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    [ "${GUARD_TOKENS[$i]##*/}" = "$tool" ] && { i=$((i + 1)); break; }
    i=$((i + 1))
  done
  case "$tool" in
    git)
      while [ $i -lt $n ]; do
        t="${GUARD_TOKENS[$i]}"
        i=$((i + 1))
        case "$t" in
          -C) t="${GUARD_TOKENS[$i]:-}"; i=$((i + 1))
              case "$t" in /*) dir="$t" ;; *'$'*|'') return 1 ;; *) dir="$dir/$t" ;; esac ;;
          -c) i=$((i + 1)) ;;
          '>'*|[0-9]'>'*) ;;
          -*) ;;
          *) if [ -z "$sub" ]; then sub="$t"
             else case "$t" in *:*) spec="$t" ;; esac
             fi ;;
        esac
      done
      case "$sub" in show|cat-file) ;; *) return 1 ;; esac
      [ -n "$spec" ] || return 1
      git -C "$dir" cat-file -e "$spec" 2>/dev/null || return 1
      git -C "$dir" show "$spec" 2>/dev/null | head -c 65536
      return 0 ;;
    sed|gsed)             valopts='|-e|-f|-l|--expression|--file|' ;;
    awk|gawk|mawk|nawk)   valopts='|-F|-v|-f|' ;;
    grep|egrep|fgrep)     valopts='|-e|-f|-m|-A|-B|-C|--regexp|--file|--max-count|' ;;
    head|tail)            valopts='|-n|-c|'; progset=1 ;;
    cut)                  valopts='|-d|-f|-c|-b|'; progset=1 ;;
    sort)                 valopts='|-k|-t|-T|-S|'; progset=1 ;;
    uniq)                 valopts='|-f|-s|'; progset=1 ;;
    cat)                  valopts='|'; progset=1 ;;
    *) return 1 ;;
  esac
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    i=$((i + 1))
    case "$t" in
      '>'|'>>'|'>|'|[0-9]'>'|[0-9]'>>'|[0-9]'>|'|'&>') i=$((i + 1)); continue ;;
      '>'*|[0-9]'>'*|'&>'*) continue ;;
      '<') continue ;;
      -) [ "${GUARD_DERIVED_PIPED:-0}" = 1 ] || return 1
         printf '%s\n' "$GUARD_DERIVED_STDIN"; files=$((files + 1)); continue ;;
    esac
    case "$valopts" in
      *"|$t|"*)
        f="${GUARD_TOKENS[$i]:-}"
        case "$f" in $'\001'*) f="${quoted[${f#?}]}" ;; esac
        i=$((i + 1))
        case "$t" in
          -e|--expression|--regexp) prog="$prog $f"; progset=1 ;;
          -f|--file)
            [ "$tool" = cut ] || [ "$tool" = uniq ] && continue
            case "$f" in /*) ;; *) f="$dir/$f" ;; esac
            [ -f "$f" ] && [ -r "$f" ] && guard_is_text "$f" || return 1
            progset=1
            head -c 65536 "$f" 2>/dev/null; printf '\n' ;;
        esac
        continue ;;
    esac
    case "$t" in -?*) continue ;; $'\001'*) t="${quoted[${t#?}]}" ;; esac
    if [ $progset -eq 0 ]; then
      prog="$prog $t"; progset=1
      continue
    fi
    case "$t" in
      "~/"*) f="$HOME/${t#\~/}" ;;
      /*)    f="$t" ;;
      *'$'*|*'`'*) f='' ;;
      *)     f="$dir/$t" ;;
    esac
    # A file this command copies into place first is read at its source: at
    # classification time the copy is missing, or still an older one.
    guard_copy_source "${f:-$t}" && f="$GUARD_COPY_SRC"
    [ -n "$f" ] || return 1
    [ -f "$f" ] && [ -r "$f" ] && guard_is_text "$f" || return 1
    files=$((files + 1))
    [ $files -gt 4 ] && return 1
    head -c 65536 "$f" 2>/dev/null; printf '\n'
  done
  # Standard input is readable only when guard_derived_at found the stage
  # feeding it; a tool given files ignores it.
  if [ $files -eq 0 ]; then
    [ "${GUARD_DERIVED_PIPED:-0}" = 1 ] || return 1
    printf '%s\n' "$GUARD_DERIVED_STDIN"
  fi
  [ -n "$prog" ] && printf '%s\n' "$prog" | tr '/|#' '\n\n\n'
  return 0
}

# guard_derived_at <k> [depth] — guard_derived_text for segment <k> of
# guard_inline_scripts' walk (GUARD_SEGL/GUARD_DIRL), with its standard input
# read too when a readable stage pipes into it:
# `sed '$d' lib.sh | sed 's#^DIR=.*#DIR=/x#' > fns.sh` writes lib.sh minus a
# line, edited. Three stages back at most; a stage that cannot be read makes
# the whole chain unreadable, as `curl … | sed … > x.sh` must be.
GUARD_SEGL=()
GUARD_DIRL=()
guard_derived_at() {
  local k="$1" depth="${2:-0}" seg up
  local GUARD_DERIVED_PIPED=0 GUARD_DERIVED_STDIN=''
  seg="${GUARD_SEGL[$k]}"
  guard_head_word "$seg" || return 1
  local tool="$GUARD_HEAD_WORD"
  if [ "$k" -gt 0 ] && guard_piped_from "${GUARD_SEGL[$((k - 1))]}" "$seg"; then
    [ "$depth" -lt 3 ] || return 1
    up=$(guard_derived_at $((k - 1)) $((depth + 1))) || return 1
    GUARD_DERIVED_PIPED=1
    GUARD_DERIVED_STDIN="$up"
  fi
  guard_derived_text "$seg" "$tool" "${GUARD_DIRL[$k]}"
}

# guard_piped_from <prev> <cur> — 0 when the raw command has segment <prev>
# piped (`|`, not `||`) straight into <cur>. guard_segments splits on `|`, so
# only $GUARD_RAW_CMD still says which segments were one pipeline. A <prev>
# that occurs twice in it is ambiguous and answers no.
guard_piped_from() {
  local prev="$1" cur="$2" raw="${GUARD_RAW_CMD:-}" rest
  prev="${prev#"${prev%%[![:space:]]*}"}"; prev="${prev%"${prev##*[![:space:]]}"}"
  cur="${cur#"${cur%%[![:space:]]*}"}"; cur="${cur%"${cur##*[![:space:]]}"}"
  [ -n "$prev" ] && [ -n "$cur" ] || return 1
  rest="${raw#*"$prev"}"
  [ "$rest" != "$raw" ] || return 1
  case "$rest" in *"$prev"*) return 1 ;; esac
  rest="${rest#"${rest%%[![:space:]]*}"}"
  case "$rest" in '||'*) return 1 ;; '|'*) ;; *) return 1 ;; esac
  rest="${rest#|}"
  rest="${rest#"${rest%%[![:space:]]*}"}"
  case "$rest" in "$cur"*) return 0 ;; esac
  return 1
}

# --- files this command copies into place ----------------------------------

# `cp scripts/setup/bootstrap.sh "$T/repo/scripts/setup/"` followed by
# `sed '$d' "$T/repo/scripts/setup/bootstrap.sh" > "$T/lib.sh"; source
# "$T/lib.sh"` builds a scratch copy of a checkout and runs part of it. The
# copy does not exist yet when the hook runs, and `$T` cannot be expanded: the
# hook's environment is not the Bash tool's (its TMPDIR differs), so an
# expanded path would name a file other than the one that runs. Matching the
# *text* needs no value — `$T/…/bootstrap.sh` names the same file in both
# places — as long as that text keeps meaning one file for the whole command,
# which guard_cp_key_stable checks.
#
# Recorded only for a copy that certainly happens (guard_cp_overwrites), since
# a copy that is silently skipped leaves an older file behind, and the older
# file is what runs.
GUARD_CP_KEY=()
GUARD_CP_SRC=()
GUARD_COPY_SRC=''
guard_copy_source() {
  local i=0 n=${#GUARD_CP_KEY[@]}
  GUARD_COPY_SRC=''
  while [ $i -lt $n ]; do
    if [ "${GUARD_CP_KEY[$i]}" = "$1" ]; then
      GUARD_COPY_SRC="${GUARD_CP_SRC[$i]}"; return 0
    fi
    i=$((i + 1))
  done
  return 1
}

# guard_cp_alias_free — 0 when `cp` in Claude Code's Bash tool is the plain
# command. prezto aliases it to `cp -i` for an interactive shell, and in the
# tool nobody can answer the prompt, so an overwrite reads "no" and is skipped
# with the command carrying on. zpreztorc turns the alias off when CLAUDECODE is
# set, but the tool's shell is a snapshot taken at session start, so a session
# begun before that still has it. Each live session keeps one snapshot file and
# it is removed when the session ends, so no snapshot defining the alias means
# no session has it. Unknown — no snapshot at all, not Claude Code — is no.
guard_cp_alias_free() {
  local d="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/shell-snapshots" f any=0
  [ -n "${CLAUDECODE:-}" ] || return 1
  # Globbing is off for the whole guard (set -f above); this one is a path.
  set +f
  set -- "$d"/snapshot-*
  set -f
  for f in "$@"; do
    [ -f "$f" ] || continue
    any=1
    grep -qE "^alias (-- )?cp=.*[[:space:]]-[[:alnum:]]*[inu]" "$f" 2>/dev/null && return 1
  done
  [ $any -eq 1 ]
}

# guard_cp_key_stable <key> <cp-segment> <segments> <raw> — 0 when <key>, the
# destination text of a copy, names that copy for the whole command:
#
# - Nothing else mentions the file except to read or run it. Order is not
#   consulted, because a function defined before the copy can run after it; so
#   any other writer anywhere, a script body the guard read included, voids it.
#   A program that writes the file without naming it is not seen — the same
#   limit as reading any source from disk before the command has run.
# - Every variable in the path, and in the values it is built from, is set at
#   most once, before the copy, in the straight-line start of the command —
#   not inside a function, a subshell, a loop or a condition, where it could
#   take its value after the copy did. Nor by `read`/`for`/`unset`/`printf -v`.
#   `eval` could do anything and voids every key.
guard_cp_key_stable() {
  local key="$1" cpseg="$2" segs="$3" raw="$4" base="${1##*/}" seg w
  local names='' seen='|' nm rest t i n cnt pre p b cppos
  [ -n "$base" ] || return 1
  case "$raw" in *eval*) return 1 ;; esac
  while IFS= read -r seg; do
    [ -n "$seg" ] && [ "$seg" != "$cpseg" ] || continue
    case "$seg" in *"$base"*) ;; *) continue ;; esac
    case "$seg" in '#guard-src:'*) continue ;; esac
    guard_head_word "$seg" || return 1
    case "$GUARD_HEAD_WORD" in
      sed|gsed)  case "$seg" in *' -i'*|*--in-place*) return 1 ;; esac ;;
      awk|gawk)  case "$seg" in *inplace*) return 1 ;; esac ;;
      grep|egrep|fgrep|head|tail|cut|cat|chmod|ls|test|'['|wc|diff|cmp|file|stat|source|.|bash|sh|zsh) ;;
      *) return 1 ;;
    esac
    case "$seg" in
      *'>'*) if w=$(guard_redirect_target "$seg"); then
               case "$w" in *"$base"*) return 1 ;; esac
             fi ;;
    esac
  done <<EOF
$segs
EOF
  case "${GUARD_HEREDOC_BODY:-}" in *"$base"*) return 1 ;; esac

  rest="$key"
  while :; do
    case "$rest" in *'$'*) ;; *) break ;; esac
    rest="${rest#*\$}"; rest="${rest#\{}"
    nm="${rest%%[!A-Za-z0-9_]*}"
    case "$nm" in ''|[0-9]*) return 1 ;; esac
    names="$names $nm"
  done
  cppos="${cpseg#"${cpseg%%[![:space:]]*}"}"
  cppos="${raw%%"$cppos"*}"
  # A worklist, since checking an assignment adds the names in its value.
  while :; do
    names="${names# }"
    [ -n "$names" ] || break
    nm="${names%% *}"
    case "$names" in *' '*) names="${names#* }" ;; *) names='' ;; esac
    case "$seen" in *"|$nm|"*) continue ;; esac
    seen="$seen$nm|"
    cnt=0
    while IFS= read -r seg; do
      [ -n "$seg" ] || continue
      case "$seg" in *"$nm"*) ;; *) continue ;; esac
      guard_tokenize "$seg"
      n=${#GUARD_TOKENS[@]}; i=0
      while [ $i -lt $n ]; do
        t="${GUARD_TOKENS[$i]}"
        case "$t" in
          "$nm="*)
            cnt=$((cnt + 1))
            # The value's own variables have to hold still as well.
            rest="${t#*=}"
            while :; do
              case "$rest" in *'$'*) ;; *) break ;; esac
              rest="${rest#*\$}"; rest="${rest#\{}"
              w="${rest%%[!A-Za-z0-9_]*}"
              case "$w" in ''|[0-9]*) return 1 ;; esac
              names="$names $w"
            done ;;
          "$nm")
            case "${GUARD_TOKENS[0]}" in
              read|unset|for|select|getopts|mapfile|readarray|printf|export|local|declare|typeset|readonly) return 1 ;;
            esac ;;
        esac
        i=$((i + 1))
      done
    done <<EOF
$segs
EOF
    [ $cnt -le 1 ] || return 1
    [ $cnt -eq 1 ] || continue
    # Where the assignment is: the earliest `NAME=` at a word start, and all
    # of the command before it.
    case "$raw" in
      "$nm="*) pre='' ;;
      *)
        pre="$raw"
        for b in ' ' ';' '&' '|' '	' '
'; do
          case "$raw" in *"$b$nm="*) ;; *) continue ;; esac
          p="${raw%%"$b$nm="*}"
          [ ${#p} -lt ${#pre} ] && pre="$p"
        done
        [ "$pre" != "$raw" ] || return 1 ;;
    esac
    [ ${#pre} -lt ${#cppos} ] || return 1
    case "$pre" in
      *'('*|*'{'*|*'`'*|*'for '*|*'while '*|*'until '*|*'if '*|*'case '*|*'select '*) return 1 ;;
    esac
  done
  return 0
}

# guard_cp_overwrites <segment> — 0 when this cp replaces its destination for
# certain: `-f` given last (it overrides the alias's `-i`), the alias bypassed
# (`command cp`, `/bin/cp`), or no alias to bypass (guard_cp_alias_free).
# `-n`/`-u` may keep the old file; `-i` does in the Bash tool.
guard_cp_overwrites() {
  local last="$1" noalias="$2"
  [ "$last" = f ] && return 0
  [ -z "$last" ] || return 1
  [ "$noalias" = 1 ] && return 0
  guard_cp_alias_free
}

# guard_cp_record <segment> <dir> <targets> <segments> <raw> — records what a
# `cp` segment copies where (GUARD_CP_KEY → GUARD_CP_SRC), and prints the
# source's segments for a copy the command then runs: `cp -f deploy.sh
# "$T/d.sh"; bash "$T/d.sh"` runs deploy.sh, and the copy used to be read as a
# path that is not there, i.e. not at all. That part holds for any cp: an older
# file left in place is no more readable than a missing one was.
guard_cp_record() {
  local seg="$1" dir="$2" targets="$3" segs="$4" raw="$5"
  local i=0 n t noalias=0 last='' flags c endopts=0 d dk nops s sp tk key keys dirmode=0
  local -a ops=()
  guard_tokenize "$seg"
  n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    case "$t" in
      command) noalias=1 ;;
      cp) break ;;
      */cp) noalias=1; break ;;
    esac
    i=$((i + 1))
  done
  [ $i -lt $n ] || return 0
  i=$((i + 1))
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    i=$((i + 1))
    case "$t" in '>'*|[0-9]'>'*|'<'*|'&'*) break ;; esac
    if [ $endopts -eq 0 ]; then
      case "$t" in
        --) endopts=1; continue ;;
        --force) last=f; continue ;;
        --interactive) last=i; continue ;;
        --no-clobber|--update*) last=n; continue ;;
        --target-directory*|--symbolic-link|--link) return 0 ;;
        --*) continue ;;
        -?*)
          flags="${t#-}"
          while [ -n "$flags" ]; do
            c="${flags%"${flags#?}"}"; flags="${flags#?}"
            case "$c" in
              f) last=f ;; i) last=i ;; n|u) last=n ;;
              t|s|l) return 0 ;;
            esac
          done
          continue ;;
      esac
    fi
    ops[${#ops[@]}]="$t"
  done
  nops=${#ops[@]}
  [ $nops -ge 2 ] || return 0
  d="${ops[$((nops - 1))]}"
  case "$d" in
    '$'*)  dk="$d" ;;
    "~/"*) dk="$HOME/${d#\~/}" ;;
    /*)    dk="$d" ;;
    *'$'*) return 0 ;;
    *)     [ -n "$dir" ] || return 0; dk="$dir/$d" ;;
  esac
  case "$dk" in *'`'*|*'*'*|*'?'*|*'['*|*'$('*) return 0 ;; esac
  if [ $nops -gt 2 ]; then dirmode=1
  else
    case "$d" in */) dirmode=1 ;; *'$'*) ;; *) [ -d "$dk" ] && dirmode=1 ;; esac
  fi
  i=0
  while [ $i -lt $((nops - 1)) ]; do
    s="${ops[$i]}"
    i=$((i + 1))
    case "$s" in
      *'$'*|*'`'*|*'*'*|*'?'*|*'['*) continue ;;
      "~/"*) sp="$HOME/${s#\~/}" ;;
      /*)    sp="$s" ;;
      *)     [ -n "$dir" ] || continue; sp="$dir/$s" ;;
    esac
    [ -f "$sp" ] && [ -r "$sp" ] || continue
    # A destination that is a directory takes the source's name. Whether
    # `$T/x` is one cannot be looked up, so it stands for both.
    if [ $dirmode -eq 1 ]; then keys="${dk%/}/${s##*/}"
    else
      case "$d" in *'$'*) keys="$dk
$dk/${s##*/}" ;; *) keys="$dk" ;; esac
    fi
    while IFS= read -r key; do
      tk="${d%/}${key#"${dk%/}"}"; tk="${tk#./}"
      case "$targets" in
        *"|$tk|"*)
          if guard_is_text "$sp"; then
            printf '#guard-src:script %s copied from %s in this command\n' "${tk##*/}" "$s"
            guard_text_segments "$(head -c 65536 "$sp" 2>/dev/null | sed '/^[[:space:]]*#/d')"
          fi ;;
      esac
      [ ${#GUARD_CP_KEY[@]} -lt 8 ] || continue
      guard_cp_overwrites "$last" "$noalias" || continue
      guard_cp_key_stable "$key" "$seg" "$segs" "$raw" || continue
      GUARD_CP_KEY[${#GUARD_CP_KEY[@]}]="$key"
      GUARD_CP_SRC[${#GUARD_CP_SRC[@]}]="$sp"
    done <<EOF
$keys
EOF
  done
  return 0
}

# guard_make_recipes <segments> — the segments of the recipe behind every
# `make <target>` the command runs.
#
# Same principle as guard_script_bodies: a Makefile target is a file full of
# commands, and running it is running them. Without this, `make deploy` is
# opaque and the only options are prompting on the name — which says nothing
# about what the target does — or missing a production `helm upgrade` entirely.
# With it, `make test` that tears down a namespace is caught and `make deploy`
# that only rsyncs is not.
#
# Bounded to 4 targets, one level deep, and no variable expansion: a recipe of
# `$(KUBECTL) delete …` is not classified, which is what the `make` entries in
# settings.json `permissions.ask` remain the backstop for.
guard_make_recipes() {
  local seg file target n=0 i tn found
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    # Cheap pre-filter first: tokenizing every segment of every command to look
    # for a word that is almost never there is not worth the cycles.
    case "$seg" in *make*) ;; *) continue ;; esac

    guard_tokenize "$seg"
    tn=${#GUARD_TOKENS[@]}
    i=0
    while [ $i -lt $tn ]; do
      case "${GUARD_TOKENS[$i]}" in
        [A-Za-z_]*=*)                        i=$((i + 1)); continue ;;
        sudo|env|nohup|time|exec|stdbuf|doas) i=$((i + 1)); continue ;;
      esac
      break
    done
    [ $i -lt $tn ] || continue
    [ "${GUARD_TOKENS[$i]##*/}" = 'make' ] || continue

    # -f/--file/--makefile wins; otherwise the names make itself looks for.
    file=''
    found=$i
    i=$((i + 1))
    while [ $i -lt $tn ]; do
      case "${GUARD_TOKENS[$i]}" in
        -f|--file|--makefile)
          file="${GUARD_TOKENS[$((i + 1))]-}"; i=$((i + 2)); continue ;;
        --file=*|--makefile=*) file="${GUARD_TOKENS[$i]#*=}"; i=$((i + 1)); continue ;;
      esac
      i=$((i + 1))
    done
    if [ -z "$file" ]; then
      for target in GNUmakefile makefile Makefile; do
        [ -f "$target" ] && file="$target"
      done
    fi
    [ -n "$file" ] && [ -f "$file" ] && [ -r "$file" ] || continue

    # Everything after `make` that is not a flag, a flag value or a command-line
    # variable assignment is a goal.
    i=$((found + 1))
    while [ $i -lt $tn ]; do
      target="${GUARD_TOKENS[$i]}"
      case "$target" in
        -f|--file|--makefile) i=$((i + 2)); continue ;;
        -*|*=*)               i=$((i + 1)); continue ;;
      esac
      i=$((i + 1))
      n=$((n + 1))
      [ $n -gt 4 ] && break 2
      printf '#guard-src:make target %s\n' "$target"
      guard_text_segments "$(guard_make_recipe_of "$file" "$target")"
    done
  done <<EOF
$1
EOF
}

# guard_make_recipe_of <makefile> <target> — the recipe lines of one target.
# Recipe lines are the tab-indented block after `target:`; `@`, `-` and `+`
# prefixes are stripped because they change how make reports the command, not
# what runs. A `VAR := value` line is not a target, hence the `=` check.
guard_make_recipe_of() {
  awk -v t="$2" '
    !inrecipe {
      p = index($0, ":")
      if (p > 1) {
        head = substr($0, 1, p - 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", head)
        if (head == t && substr($0, p + 1, 1) != "=") inrecipe = 1
      }
      next
    }
    substr($0, 1, 1) == "\t" {
      line = substr($0, 2)
      sub(/^[@+-]+/, "", line)
      print line
      next
    }
    NF { inrecipe = 0 }
  ' "$1" 2>/dev/null
}

# GUARD_TOKENS[] = the segment's words, surrounding quotes stripped.
#
# Quote stripping is pure parameter substitution on purpose. Forking
# `printf | tr` per token made this the single most expensive thing the guards
# did — it runs for every segment of every command, times every profile.
guard_tokenize() {
  local seg="$1" t
  local raw
  GUARD_TOKENS=()
  for raw in $seg; do
    t="${raw//\"/}"
    t="${t//\'/}"
    # Backslashes go too. A nested quote is routinely written escaped —
    # `sh -c "kubectl --context prod \"delete\" pod x"` — and stripping only the
    # quote characters leaves `\kubectl` / `\delete`, which match neither the
    # binary nor any subcommand vocabulary, so the whole invocation slips past.
    # Parameter expansion, not `tr`: this runs per token of every segment of
    # every command, and a fork here costs ~8ms per call.
    t="${t//\\/}"
    [ -n "$t" ] && GUARD_TOKENS[${#GUARD_TOKENS[@]}]="$t"
  done
}

# guard_invocation <binary> <segment>
# 0 if the segment's command word is <binary>, after skipping leading env
# assignments (FOO=bar) and transparent wrappers (sudo/env/xargs/...).
# On success GUARD_ARGS[] holds everything after the binary.
guard_invocation() {
  local bin="$1" seg="$2" t i=0 n
  guard_tokenize "$seg"
  n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    case "$t" in
      -*) break ;;
      [A-Za-z_]*=*) i=$((i + 1)); continue ;;                # FOO=bar prefix
      sudo|env|nohup|time|exec|stdbuf|xargs|doas|command)
        # Transparent only when followed by a plain word: `command -v helm`
        # and `xargs -n1 kubectl` keep their own command word.
        #
        # `command` belongs here, not only in guard_embedded_invocation's skip
        # list: `command kubectl delete pod x` really does run kubectl, and
        # being treated as a lookup made it a free bypass. The `-*` break below
        # is what still keeps `command -v helm` quiet.
        if [ $((i + 1)) -lt $n ]; then
          case "${GUARD_TOKENS[$((i + 1))]}" in
            -*) break ;;
            *) i=$((i + 1)); continue ;;
          esac
        fi
        break ;;
    esac
    break
  done
  [ $i -lt $n ] || return 1
  t="${GUARD_TOKENS[$i]}"
  [ "${t##*/}" = "$bin" ] || return 1
  guard_set_args $((i + 1))
  return 0
}

# guard_set_args <index> — GUARD_ARGS[] = the tokens from <index> on that the
# tool itself gets to see: a redirection is the shell's, and `> push.log` read
# as an operand made the log file the branch being pushed. A lone `#` starts a
# comment inside a quoted `sh -c` script, which guard_normalize leaves alone.
guard_set_args() {
  local i="$1" n=${#GUARD_TOKENS[@]} t
  GUARD_ARGS=()
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    i=$((i + 1))
    case "$t" in
      '#') break ;;
      *[\<\>]*)
        if [[ "$t" =~ ^[0-9]*(\<|\<\<|\<\<-|\<\<\<|\<\>|\>|\>\>)$ ]]; then i=$((i + 1)); continue; fi
        [[ "$t" =~ ^[0-9]*[\<\>] ]] && continue
        t="${t%%[<>]*}" ;;
    esac
    GUARD_ARGS[${#GUARD_ARGS[@]}]="$t"
  done
}

# guard_subcommand <vocab-alternation> <value-flag-alternation>
# First GUARD_ARGS token that exactly matches the tool's known subcommand
# vocabulary, skipping the values of value-taking flags. Sets GUARD_SUB /
# GUARD_SUB_IDX. Exact matching is what keeps `values-template.yaml` from
# reading as `template` and `my-app-set` from reading as `set`.
guard_subcommand() {
  local vocab="$1" valflags="$2" i=0 n t prev=""
  GUARD_SUB=""; GUARD_SUB_IDX=-1
  n=${#GUARD_ARGS[@]}
  while [ $i -lt $n ]; do
    t="${GUARD_ARGS[$i]}"
    case "$t" in
      -*) prev="$t"; i=$((i + 1)); continue ;;
    esac
    if [ -n "$prev" ] && [[ "$prev" =~ ^($valflags)$ ]]; then
      prev=""; i=$((i + 1)); continue                        # flag value
    fi
    prev=""
    if [[ "$t" =~ ^($vocab)$ ]]; then
      GUARD_SUB="$t"; GUARD_SUB_IDX=$i; return 0
    fi
    i=$((i + 1))
  done
  return 1
}

# guard_positionals [boolean-flag-alternation]
# GUARD_POS[] = positional args, using a generic heuristic for tools with an
# open-ended flag set (openstack, argocd): `--flag value` / `-f value` consume
# the next word unless it is itself a flag or the flag is a known boolean.
# Safe for those tools because their verb precedes the flags.
guard_positionals() {
  local bools="${1:-}" i=0 n t
  GUARD_POS=()
  n=${#GUARD_ARGS[@]}
  while [ $i -lt $n ]; do
    t="${GUARD_ARGS[$i]}"
    case "$t" in
      -*)
        if [ -n "$bools" ] && [[ "$t" =~ ^($bools)$ ]]; then
          i=$((i + 1)); continue
        fi
        case "$t" in *=*) i=$((i + 1)); continue ;; esac
        if [ $((i + 1)) -lt $n ]; then
          case "${GUARD_ARGS[$((i + 1))]}" in
            -*) ;;
            *) i=$((i + 2)); continue ;;
          esac
        fi
        i=$((i + 1)); continue ;;
    esac
    GUARD_POS[${#GUARD_POS[@]}]="$t"
    i=$((i + 1))
  done
}

# guard_pos_match <alternation> — print the first GUARD_POS entry matching it.
guard_pos_match() {
  local re="$1" p
  for p in ${GUARD_POS[@]+"${GUARD_POS[@]}"}; do
    if [[ "$p" =~ ^($re)$ ]]; then printf '%s' "$p"; return 0; fi
  done
  return 1
}

# guard_arg_at <n> — Nth positional after the subcommand (1-based), "" if none.
# Uses the same value-flag skipping as guard_subcommand.
guard_arg_at() {
  local want="$1" valflags="${2:-}" i seen=0 n t prev=""
  n=${#GUARD_ARGS[@]}
  i=$((GUARD_SUB_IDX + 1))
  while [ $i -lt $n ]; do
    t="${GUARD_ARGS[$i]}"
    case "$t" in
      -*) prev="$t"; i=$((i + 1)); continue ;;
    esac
    if [ -n "$prev" ] && [ -n "$valflags" ] && [[ "$prev" =~ ^($valflags)$ ]]; then
      prev=""; i=$((i + 1)); continue
    fi
    prev=""
    seen=$((seen + 1))
    if [ "$seen" -eq "$want" ]; then printf '%s' "$t"; return 0; fi
    i=$((i + 1))
  done
  return 1
}

# guard_has_token <alternation> — 0 if any GUARD_ARGS token matches exactly.
guard_has_token() {
  local re="$1" t
  for t in ${GUARD_ARGS[@]+"${GUARD_ARGS[@]}"}; do
    [[ "$t" =~ ^($re)$ ]] && return 0
  done
  return 1
}

# guard_has_flag <alternation> — like guard_has_token, but a flag written in
# assignment form counts as the flag: `date --set=2026-01-01` is `--set`, and
# a guard that only matched the bare token would read it as a clock read.
guard_has_flag() {
  local re="$1" t
  for t in ${GUARD_ARGS[@]+"${GUARD_ARGS[@]}"}; do
    [[ "${t%%=*}" =~ ^($re)$ ]] && return 0
  done
  return 1
}

# guard_dry_run <alternation> — 0 when this invocation carries a dry-run flag
# that cannot persist anything. Scoped to GUARD_ARGS, i.e. to the segment being
# classified: in `argocd app sync app --dry-run && argocd app sync app` only the
# first invocation is a dry run, and a whole-command grep would wave both past.
# Stops at `--` for the same reason guard_is_help does.
guard_dry_run() {
  local re="$1" t
  for t in ${GUARD_ARGS[@]+"${GUARD_ARGS[@]}"}; do
    [ "$t" = "--" ] && return 1
    [[ "$t" =~ ^($re)$ ]] && return 0
  done
  return 1
}

# guard_is_help — 0 when the invocation is a help/version request. Flags only:
# bare `help`/`version` would also match a resource literally named that.
# Scanning stops at `--`: everything after it belongs to the *inner* command
# (`kubectl exec pod -- sh --version` runs a shell, it does not print help).
#
# `--version` counts only as the *first* argument. Every tool guarded here also
# uses it as a value-taking flag further along, where it selects what to ship
# rather than asking for the CLI version: `helm --kube-context production
# upgrade app chart --version 1.2.3` is a production upgrade, not a help
# request, and treating it as one skipped classification entirely.
#
# The token set is $GUARD_HELP_TOKENS, not a hardcoded pattern: bare `-h` is
# help for every tool guarded here except mysql/psql, where `-h` is `--host`.
# A profile whose short help flag differs (or collides, as those two do)
# overrides GUARD_HELP_TOKENS; guard_profile_reset supplies the common default.
guard_is_help() {
  local t i=0
  for t in ${GUARD_ARGS[@]+"${GUARD_ARGS[@]}"}; do
    [ "$t" = "--" ] && return 1
    case "$t" in
      --version) [ $i -eq 0 ] && return 0 ;;
    esac
    [[ "$t" =~ ^($GUARD_HELP_TOKENS)$ ]] && return 0
    i=$((i + 1))
  done
  return 1
}

# --- misc string helpers -----------------------------------------------------

# guard_where — ` Command: \`<segment>\` (from <source>).` for the prompt.
#
# The reason used to name the binary, the verb and the target but never the
# command, which is the one thing a human can check at a glance. It matters most
# for a segment that is not in what was typed at all: a line out of a script
# body, a make recipe, a heredoc a shell is about to execute, or a pipe — hence
# $GUARD_SRC, set from the `#guard-src:` markers the expanders emit.
#
# Truncating *before* substituting is load-bearing, not cosmetic. Under
# /bin/bash 3.2 (the shebang this runs with) `${var//…}` is quadratic, and a
# segment can be a 9 KB `-e "…"` value — substituting first is a 44-second hang,
# which is what the "does not hang" test exists to catch.
guard_where() {
  local s="${GUARD_SEG:-}"
  [ -n "$s" ] || return 0
  s="${s:0:200}"
  s="${s//$'\n'/ }"
  s="$(guard_trim "$s")"
  [ ${#s} -gt 160 ] && s="${s:0:157}..."
  if [ -n "${GUARD_SRC:-}" ]; then
    printf ' Command: `%s` (from %s).' "$s" "$GUARD_SRC"
  else
    printf ' Command: `%s`.' "$s"
  fi
}

# guard_trim — leading/trailing whitespace stripped, pure parameter expansion
# (no fork), for comparing a segment against a raw command-line fragment.
guard_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# guard_heredoc_body_for <raw-command> <opening-line> — the body text of the
# heredoc opened by the first raw-command line containing <opening-line> as a
# substring, or nothing.
#
# Exists because env-guard.sh strips every heredoc body before any profile
# runs (see guard_strip_heredocs) — correct for tools whose payload is data
# (kubectl YAML, helm values), wrong for a tool whose payload IS the command
# (`mysql -h prod <<'SQL' … SQL` — the DROP is only in the body). A profile
# that needs the body reconstructs it from $GUARD_RAW_CMD, the pre-strip
# command env-guard.sh sets aside for exactly this.
#
# Substring match, not exact-line match, on purpose: <opening-line> is a
# post-segmentation fragment (`guard_segments` may have split its source line
# on `&&`/`;`), so it can be shorter than the raw line that contains it. First
# match wins — two byte-identical heredoc-opening invocations in one command
# is a corner case this does not chase.
guard_heredoc_body_for() {
  local cmd="$1" open="$2" line delim='' dashed=0 trimmed spec found=0 body=''
  open="$(guard_trim "$open")"
  [ -n "$open" ] || return 1
  while IFS= read -r line; do
    if [ -n "$delim" ]; then
      trimmed="$line"
      if [ "$dashed" = 1 ]; then
        while [ "${trimmed#	}" != "$trimmed" ]; do trimmed="${trimmed#	}"; done
      fi
      if [ "$trimmed" = "$delim" ]; then
        delim=''
        if [ "$found" = 1 ]; then printf '%s' "$body"; return 0; fi
        continue
      fi
      [ "$found" = 1 ] && body="${body}${line}
"
      continue
    fi
    case "$line" in
      *'<<'*)
        spec=$(printf '%s' "$line" | sed -nE 's/.*<<(-?)[[:space:]]*("([^"]+)"|'"'"'([^'"'"']+)'"'"'|([A-Za-z_][A-Za-z0-9_]*)).*/\1\3\4\5/p')
        case "$spec" in
          '') ;;
          -*) dashed=1; delim="${spec#-}" ;;
          *)  dashed=0; delim="$spec" ;;
        esac
        if [ -n "$delim" ] && [ "$found" = 0 ]; then
          case "$line" in *"$open"*) found=1 ;; esac
        fi
        ;;
    esac
  done <<EOF
$cmd
EOF
  return 1
}

# --- wrapper / eval safety net ----------------------------------------------

# guard_embedded_invocation <binary> <segment>
# For segments where the binary is not the command word but appears later:
# `timeout 300 kubectl …`, `nice -n 10 helm …`, `xargs -I{} kubectl …`,
# `sh -c "kubectl …"`, `eval "…"`, `for ns in …; do kubectl … ; done`,
# `docker run … bitnami/kubectl …`.
#
# GUARD_ARGS is set from the binary token onwards so the caller can run the
# *same* precise classifier it uses for a direct invocation — a wrapper must
# not turn a read-only command into a prompt, nor a mutation into a pass.
#
# Segments headed by a command that only prints or searches text are skipped:
# `echo "kubectl delete …"` is documentation, not an invocation.
#
# `find`, `sed` and `awk` are deliberately NOT in that list — each can run a
# command built from its own arguments (`find … -exec`, GNU `sed '1e cmd'` and
# `s///e`, `awk '{system(…)}'`), so a segment headed by one of them still needs
# classifying. They cost nothing in false positives: a search pattern like
# `sed -n "/kubectl delete/p"` tokenizes to `delete/p`, which is not an exact
# match in any subcommand vocabulary. `fd` and `xargs` are likewise absent
# because `fd -x` and `xargs` exec by design.
guard_embedded_invocation() {
  local bin="$1" seg="$2" head t i n hi=0
  guard_tokenize "$seg"
  n=${#GUARD_TOKENS[@]}
  [ $n -gt 0 ] || return 1
  # The head is what the segment is *run by*, so leading env assignments and
  # transparent wrappers are skipped before reading it. Taking token 0 blindly
  # meant `DOCKER_HOST=tcp://prod:2375 docker exec … mysql -e "drop …"` reported
  # a head of `prod:2375` (`${t##*/}` of the assignment) and `FOO=bar ssh host …`
  # a head of `FOO=bar` — so guard_is_remote_wrapper saw neither as remote, the
  # mutation resolved against the *local* default, and it ran in silence. Any
  # env prefix at all was a bypass of every remote-wrapper check.
  while [ $hi -lt $n ]; do
    case "${GUARD_TOKENS[$hi]}" in
      [A-Za-z_]*=*)                        hi=$((hi + 1)); continue ;;
      sudo|env|nohup|time|exec|stdbuf|doas) hi=$((hi + 1)); continue ;;
    esac
    break
  done
  [ $hi -lt $n ] || return 1
  head="${GUARD_TOKENS[$hi]##*/}"
  case "$head" in
    echo|printf|cat|grep|egrep|fgrep|rg|ag|command|which|type|whereis|man|\
    head|tail|less|more|jq|yq|ls|history|comm|diff|wc|sort|uniq|tee|column|\
    \#*) return 1 ;;
    # `git grep` and `git log -S` search text like the tools above; every other
    # git subcommand is left to be classified, since `git` is not blanket-inert.
    git)
      if [ $((hi + 1)) -lt $n ]; then
        case "${GUARD_TOKENS[$((hi + 1))]}" in
          grep|log|show|blame|diff|config|ls-files) return 1 ;;
        esac
      fi ;;
  esac
  i=0
  while [ $i -lt $n ]; do
    # Match `helm`, `/usr/bin/helm`, `bitnami/helm` and `cmd=helm` alike: a
    # wrapper that takes the command as a variable still runs the command.
    t="${GUARD_TOKENS[$i]##*/}"
    if [ "${t##*=}" = "$bin" ]; then
      GUARD_HEAD="$head"
      guard_set_args $((i + 1))
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

# guard_reaches <binary> <segment> — the segment invokes the binary, directly
# or through a wrapper. Sets GUARD_ARGS either way.
guard_reaches() {
  GUARD_HEAD=""
  guard_invocation "$1" "$2" || guard_embedded_invocation "$1" "$2"
}

# Container runtimes whose daemon may or may not be on this machine, so the
# endpoint has to be resolved rather than assumed either way.
GUARD_CONTAINER_HEADS='docker|podman|nerdctl'
# Local-VM managers with no remote mode at all: colima and lima provision a VM
# on this machine and nothing else, so `colima ssh -- …` is always local.
GUARD_LOCAL_VM_HEADS='colima|lima'
# Docker contexts that are a local runtime. colima and OrbStack create one
# context per profile (colima-gravity, php-8.1), hence the suffix patterns; an
# unrecognised name is not assumed local, it is looked up.
GUARD_DOCKER_LOCAL_CONTEXTS='^(default|desktop-linux|orbstack.*|colima.*|rancher-desktop|minikube|lima.*|podman.*)$'

# guard_docker_is_local — 0 when the container runtime this segment talks to
# runs on this machine.
#
# Only the runtime's *own* flags count, and they precede its subcommand: in
# `docker exec -i tools kubectl --context production …` the `--context` belongs
# to kubectl, and reading it as a docker context would resolve the wrong target
# entirely. Explicit endpoint wins, then an env prefix, then the selected
# context — the same precedence docker itself uses.
guard_docker_is_local() {
  local i=0 n t ep='' ctx='' dbin
  guard_tokenize "$GUARD_SEG"
  n=${#GUARD_TOKENS[@]}
  while [ $i -lt $n ]; do
    case "${GUARD_TOKENS[$i]}" in
      DOCKER_HOST=*)    ep="${GUARD_TOKENS[$i]#DOCKER_HOST=}";     i=$((i + 1)); continue ;;
      CONTAINER_HOST=*) ep="${GUARD_TOKENS[$i]#CONTAINER_HOST=}";  i=$((i + 1)); continue ;;
      DOCKER_CONTEXT=*) ctx="${GUARD_TOKENS[$i]#DOCKER_CONTEXT=}"; i=$((i + 1)); continue ;;
      [A-Za-z_]*=*)                        i=$((i + 1)); continue ;;
      sudo|env|nohup|time|exec|stdbuf|doas) i=$((i + 1)); continue ;;
    esac
    break
  done
  i=$((i + 1))                                   # past the runtime word itself
  while [ $i -lt $n ]; do
    t="${GUARD_TOKENS[$i]}"
    case "$t" in
      -H|--host)    ep="${GUARD_TOKENS[$((i + 1))]-}";  i=$((i + 2)); continue ;;
      --host=*)     ep="${t#--host=}";                  i=$((i + 1)); continue ;;
      -c|--context) ctx="${GUARD_TOKENS[$((i + 1))]-}"; i=$((i + 2)); continue ;;
      --context=*)  ctx="${t#--context=}";              i=$((i + 1)); continue ;;
      -*)           i=$((i + 1)); continue ;;
      *)            break ;;                     # the subcommand; the rest is not ours
    esac
  done
  [ -n "$ep" ]  || ep="${DOCKER_HOST:-}"
  [ -n "$ctx" ] || ctx="${DOCKER_CONTEXT:-}"
  # An endpoint is conclusive on its own: a unix socket or a file descriptor is
  # this machine, tcp:// and ssh:// are not.
  if [ -n "$ep" ]; then
    case "$ep" in unix://*|fd://*|/*) return 0 ;; *) return 1 ;; esac
  fi
  if [ -z "$ctx" ]; then
    [ "$GUARD_HEAD" = docker ] || return 0       # podman/nerdctl default to local
    dbin="$(command -v docker 2>/dev/null)" || return 1
    ctx=$("$dbin" context show 2>/dev/null) || ctx=''
    [ -n "$ctx" ] || return 1
  fi
  [[ "$ctx" =~ $GUARD_DOCKER_LOCAL_CONTEXTS ]] && return 0
  # An unfamiliar name may still be a local socket — ask docker rather than
  # guess from the name.
  dbin="$(command -v docker 2>/dev/null)" || return 1
  ep=$("$dbin" context inspect "$ctx" --format '{{.Endpoints.docker.Host}}' 2>/dev/null) || ep=''
  case "$ep" in unix://*|fd://*|/*) return 0 ;; *) return 1 ;; esac
}

# guard_is_remote_wrapper — 0 when the binary was reached through something that
# runs it on another machine or in another container.
#
# A container runtime is only "somewhere else" if its daemon is, and on a laptop
# it usually is not: colima, OrbStack and Docker Desktop all expose a unix
# socket here. Prompting on every `docker exec -i db mysql` against a throwaway
# dev container is the reflexive-approval failure mode rule 1 warns about, and
# the inner command still carries its own target and is still classified — so
# `docker exec -i tools kubectl --context production delete …` asks on the
# strength of *production*, which is the honest reason.
guard_is_remote_wrapper() {
  [ -n "$GUARD_HEAD" ] || return 1
  [[ "$GUARD_HEAD" =~ ^($GUARD_REMOTE_HEADS)$ ]] || return 1
  [[ "$GUARD_HEAD" =~ ^($GUARD_LOCAL_VM_HEADS)$ ]] && return 1
  if [[ "$GUARD_HEAD" =~ ^($GUARD_CONTAINER_HEADS)$ ]] && guard_docker_is_local; then
    return 1
  fi
  return 0
}

# guard_flag_values <flag-alternation> — every value the invocation gives any of
# these flags, into GUARD_VALUES[]: `--host x`, `--host=x`, `-h x`, and for a
# one-letter flag the attached `-hx`. Read off GUARD_ARGS, so a flag that
# belongs to a wrapper, or follows `--`, does not count.
GUARD_VALUES=()
guard_flag_values() {
  local i=0 n=${#GUARD_ARGS[@]} t
  GUARD_VALUES=()
  while [ $i -lt $n ]; do
    t="${GUARD_ARGS[$i]}"
    i=$((i + 1))
    case "$t" in
      --) break ;;
      --*=*) [[ "${t%%=*}" =~ ^($1)$ ]] && GUARD_VALUES[${#GUARD_VALUES[@]}]="${t#*=}" ;;
      -*)
        if [[ "$t" =~ ^($1)$ ]]; then
          [ $i -lt $n ] && GUARD_VALUES[${#GUARD_VALUES[@]}]="${GUARD_ARGS[$i]}"
          i=$((i + 1))
        elif [[ "$t" != --* && "${t:0:2}" =~ ^($1)$ ]]; then
          t="${t:2}"
          GUARD_VALUES[${#GUARD_VALUES[@]}]="${t#=}"
        elif [[ "$t" == *=* && "${t%%=*}" =~ ^($1)$ ]]; then
          GUARD_VALUES[${#GUARD_VALUES[@]}]="${t#*=}"          # terraform's -chdir=x
        fi ;;
    esac
  done
}

# guard_flag_value <flag-alternation> — the value that takes effect, or nothing.
# The last one: every tool guarded here lets a repeated flag override itself,
# and naming the first in a prompt is how the second gets approved.
guard_flag_value() {
  guard_flag_values "$1"
  [ ${#GUARD_VALUES[@]} -gt 0 ] && printf '%s' "${GUARD_VALUES[$((${#GUARD_VALUES[@]} - 1))]}"
}

# guard_first_unsafe <safe-regex> — the first of GUARD_VALUES[] that does not
# match, else the last of them. For a target flag given more than once: which
# occurrence wins is the tool's business, one of them being remote is reason
# enough to ask.
guard_first_unsafe() {
  local v
  for v in ${GUARD_VALUES[@]+"${GUARD_VALUES[@]}"}; do
    [[ "$v" =~ $1 ]] || break
  done
  printf '%s' "${v:-}"
}

# guard_target_assignments <segments> — every `NAME=value` in them that points a
# guarded tool somewhere else, one per line. Anywhere in the command, because
# `export PGHOST=…` three lines up aims a psql as much as a prefix does; which
# of them reaches which invocation is not worth guessing at. Text a command
# only prints or searches is left out.
GUARD_PRINTERS='echo|printf|grep|egrep|fgrep|rg|ag'
guard_target_assignments() {
  printf '%s\n' "$1" \
    | grep -vE "^[[:space:]]*(#|($GUARD_PRINTERS)([[:space:]]|\$))" \
    | grep -oE '(^|[^A-Za-z0-9_])(KUBECONFIG|HELM_KUBE[A-Z_]*|PGHOST|PGHOSTADDR|PGSERVICE|MYSQL_HOST|TF_WORKSPACE)=[^[:space:]]*' \
    | sed -E 's/^[^A-Z]//' | tr -d "\"'\\\\"
}

# guard_assigned <name-regex> — the values assigned to matching variables in
# this command, into GUARD_VALUES[]; non-zero when there are none.
GUARD_ASSIGNED=''
guard_assigned() {
  local line
  GUARD_VALUES=()
  [ -n "$GUARD_ASSIGNED" ] || return 1
  while IFS= read -r line; do
    [[ "${line%%=*}" =~ ^($1)$ ]] && GUARD_VALUES[${#GUARD_VALUES[@]}]="${line#*=}"
  done <<EOF
$GUARD_ASSIGNED
EOF
  [ ${#GUARD_VALUES[@]} -gt 0 ]
}

# guard_env_value <var-name> — value of `VAR=…` prefixed onto the current
# segment, or nothing. An inherited value is the caller's job to fall back to.
guard_env_value() {
  printf '%s' "$GUARD_SEG" \
    | grep -oE "(^|[;&|[:space:]])$1=[^[:space:]]+" \
    | head -n1 \
    | sed -E "s/.*$1=//" \
    | tr -d '"'"'"''
}
