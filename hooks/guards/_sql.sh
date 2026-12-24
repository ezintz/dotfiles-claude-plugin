# Shared SQL-classification helpers for the mysql and psql profiles. Not a
# profile itself (the dispatcher only globs *.guard), sourced by both.
#
# Neither tool has a subcommand argv the way kubectl/helm do — the verb lives
# inside SQL text, and that text reaches the client through one of five
# channels: an -e/-c flag value, a herestring, a heredoc body, a file (`-f` or
# `<`), or standard input from a pipe. Both profiles use GUARD_STYLE='sql' and
# do all of their classification in guard_classify_extra by finding whichever
# channel is in play and scanning it, rather than matching an argv position.
#
# guard_segments (guard-lib.sh) treats `;`/`&`/`|`/`(` as shell separators
# unconditionally, quoting blind — correct for real shell syntax, wrong for
# those same characters sitting inside a quoted -e/-c value: `mysql -e "select
# 1; drop table x;"` gets truncated to "select 1" before any profile ever sees
# it. guard_sql_locate repairs this by reattaching what the segmenter cut off,
# read from $GUARD_RAW_CMD (the pre-split original env-guard.sh sets aside),
# and guard_sql_parse reads that text the way a shell and then the client's own
# option parser would, stopping where *this* invocation ends — without which
# the repair overshoots into the next command and reads its payload as this
# one's.
#
# Quoting discipline: only the shell's own quotes are removed. The ones inside
# the SQL stay, because removing them turns a string literal into a verb —
# `-e "select … where state = 'delete'"` is a read, and a guard that prompts on
# it gets approved reflexively.

# Verbs that mutate data, schema or permissions in a way that cannot be
# trivially walked back. Deliberately excludes CREATE/INSERT/SELECT — the
# first two are reversible (drop/delete what you created), the third reads.
GUARD_SQL_DESTRUCTIVE='drop|truncate|delete|update|alter|rename|grant|revoke|replace|lock|kill|shutdown|merge'

# Commands that produce SQL text this file can read for itself. Anything else
# upstream of a pipe into the client is opaque — see guard_sql_pipe_classify.
GUARD_SQL_TRANSPARENT_PIPE='echo|printf|cat'

# awk source shared by the two functions below. sql_verb(s) returns the first
# word of <s> that is a destructive keyword, or "". Exact match only, same
# discipline as guard_has_token elsewhere in this repo: a column or table named
# "deleted_at" is one token and never equals the bare keyword, and a quoted
# literal 'update' keeps its quotes and so does not match either.
#
# awk and not bash because an id list is one 9 KB word, and bash 3.2 — the
# /bin/bash this hook runs under — needs 44 *seconds* to apply a bracket-class
# substitution to it.
GUARD_SQL_AWK_VERB='
  function sql_verb(s,   w, n, i, t) {
    if (!sql_ready) {
      n = split(verbs, w, "|")
      for (i = 1; i <= n; i++) is_verb[w[i]] = 1
      sql_ready = 1
    }
    # DROP/**/TABLE is two words, and MySQL runs what /*! … */ holds.
    gsub(/\/\*!?[0-9]*|\*\/|;/, " ", s)
    n = split(s, w, /[ \t\r\n]+/)
    for (i = 1; i <= n; i++) {
      if (length(w[i]) > 64) continue
      t = w[i]
      gsub(/[(),]/, "", t)
      if (tolower(t) in is_verb) return t
    }
    return ""
  }
'

# guard_sql_destructive_word — sql_verb of standard input, or non-zero.
guard_sql_destructive_word() {
  LC_ALL=C awk -v verbs="$GUARD_SQL_DESTRUCTIVE" "$GUARD_SQL_AWK_VERB"'
    { v = sql_verb($0); if (v != "") { print v; found = 1; exit } }
    END { exit !found }'
}

# guard_sql_locate — the text of the current invocation from its start to the
# end of the command, into $GUARD_SQL_TEXT, and what precedes it, into
# $GUARD_SQL_BEFORE. guard_segments never rewrites what it cuts, so a segment
# is a literal piece of $GUARD_RAW_CMD.
#
# The search resumes after the previous hit. Two invocations that differ only
# behind a `;` in their SQL are cut to the same segment, and searching from the
# start would read the first one twice and the second never. env-guard.sh
# resets the position for each profile.
GUARD_SQL_REST=''
GUARD_SQL_TEXT=''
GUARD_SQL_BEFORE=''
guard_sql_locate() {
  local seg="$GUARD_SEG" rest
  seg="${seg#"${seg%%[![:space:]]*}"}"
  seg="${seg%"${seg##*[![:space:]]}"}"
  GUARD_SQL_TEXT="$seg"
  GUARD_SQL_BEFORE=''
  [ -n "$seg" ] || return 0
  [ -n "$GUARD_SQL_REST" ] || GUARD_SQL_REST="$GUARD_RAW_CMD"
  rest="${GUARD_SQL_REST#*"$seg"}"
  if [ ${#rest} -eq ${#GUARD_SQL_REST} ]; then
    # Not from the command line: a script body, a recipe, a heredoc.
    return 0
  fi
  GUARD_SQL_BEFORE="${GUARD_SQL_REST:0:$((${#GUARD_SQL_REST} - ${#rest} - ${#seg}))}"
  GUARD_SQL_TEXT="$seg$rest"
  GUARD_SQL_REST="$rest"
}

# guard_sql_parse — reads $GUARD_SQL_TEXT as an invocation of $GUARD_BIN and
# fills the GUARD_SQL_* results below. The profile describes the client:
#
#   GUARD_SQL_SHORT  one-letter options that take a value, as <letter><role>…
#   GUARD_SQL_LONG   long options that take a value: <name>:<role>:<shortest
#                    unambiguous length>, space-separated
#
# Roles: h host, o port, s socket, q statement, f SQL file, d connection
# (dbname, conninfo or URI), x a named credential source, `.` anything else.
# Upper-case P marks a value that is only ever attached (mysql's -p<password>).
#
# One awk per invocation, because a fork costs milliseconds here and a script
# can hold hundreds of these. Records come back one per line, `<role> <value>`.
GUARD_SQL_SHORT=''
GUARD_SQL_LONG=''
guard_sql_reset() {
  GUARD_SQL_VERB=''; GUARD_SQL_HEREVERB=''; GUARD_SQL_LOOSE=''
  GUARD_SQL_PAYLOAD=0; GUARD_SQL_HEREDOC=0; GUARD_SQL_FLAGS=''
  GUARD_SQL_PORT=''; GUARD_SQL_SOCKET=''; GUARD_SQL_CREDS=''
  GUARD_SQL_HOSTS=(); GUARD_SQL_CONNS=(); GUARD_SQL_FILES=()
}
guard_sql_reset
guard_sql_parse() {
  local role val out
  guard_sql_reset
  out=$(printf '%s\n' "$GUARD_SQL_TEXT" | LC_ALL=C awk \
    -v bin="$GUARD_BIN" -v verbs="$GUARD_SQL_DESTRUCTIVE" \
    -v shorts="$GUARD_SQL_SHORT" -v longs="$GUARD_SQL_LONG" "$GUARD_SQL_AWK_VERB"'
    { text = text $0 "\n" }

    # Appending to one long string a character at a time is quadratic, so the
    # current word grows in chunks.
    function put(c) { chunk = chunk c; has = 1; if (++fill >= 256) flush() }
    function flush() { word = word chunk; chunk = ""; fill = 0 }
    function endword() { flush(); if (has) { nw++; W[nw] = word; K[nw] = "w" }; word = ""; has = 0 }
    function op(k) { endword(); nw++; W[nw] = ""; K[nw] = k }

    # $( … ) belongs to the word it stands in, separators included.
    function subst(i, n,   depth, q, c) {
      for (; i <= n; i++) {
        c = C[i]; put(c)
        if (c == "\\") { i++; put(C[i]); continue }
        if (q != "") { if (c == q) q = ""; continue }
        if (c == "\"" || c == "\047") { q = c; continue }
        if (c == "(") depth++
        if (c == ")" && --depth == 0) return i
      }
      return n
    }

    # Words of one simple command into W[1..nw]; stops at what ends it.
    function lex(s,   n, i, c, d, q) {
      n = split(s, C, ""); nw = 0; word = chunk = ""; has = fill = 0; escaped = 0
      for (i = 1; i <= n; i++) {
        c = C[i]; d = (i < n) ? C[i + 1] : ""
        if (q == "\047") { if (c == q) q = ""; else put(c); continue }
        if (q == "\"" && c == q) { q = ""; continue }
        if (c == "\\") {
          i++
          if (d == "\n") continue
          if (q != "" && d !~ /["\\$`]/) put(c)
          if (q == "" && (d == "\"" || d == "\047")) escaped = 1
          put(d); continue
        }
        if (c == "$" && d == "(") { put(c); i = subst(i + 1, n); continue }
        if (c == "`") { put(c); while (++i <= n && C[i] != "`") put(C[i]); put("`"); continue }
        if (q != "") { put(c); continue }
        if (c == "\"" || c == "\047") { q = c; has = 1; continue }
        if (c ~ /[ \t\r]/ || c == "(") { endword(); continue }
        if (c ~ /[;&|)\n]/) break
        if (c == "<") {
          if (d == "<" && C[i + 2] == "<") { op("<<<"); i += 2 }
          else if (d == "<") { op("<<"); i++ }
          else op("<")
          continue
        }
        if (c == ">") {
          flush(); if (word ~ /^[0-9]+$/) { word = ""; has = 0 }
          op(">"); while (C[i + 1] == ">" || C[i + 1] == "|") i++
          continue
        }
        put(c)
      }
      endword()
    }

    function find(   i, w) {
      for (i = 1; i <= nw; i++) {
        w = W[i]; sub(/^.*\//, "", w); sub(/^.*=/, "", w)
        if (K[i] == "w" && w == bin) return i
      }
      return 0
    }

    # The invocation may itself be an argument: `ssh db "mysql -e …"`.
    function locate(s, depth,   i, n, at, inner) {
      lex(s)
      at = find()
      if (at) {
        # A segment cut out of the middle of a quoted command starts inside
        # its quotes, so the escapes meant for the outer shell are still there.
        if (escaped && depth == 0) {
          gsub(/\\"/, "\"", s); gsub(/\\\047/, "\047", s)
          lex(s); at = find()
        }
        return at
      }
      if (depth >= 3) return 0
      n = 0
      for (i = 1; i <= nw; i++) if (W[i] ~ /[ \t\n]/ && index(W[i], bin)) inner[++n] = W[i]
      for (i = 1; i <= n; i++) { at = locate(inner[i], depth + 1); if (at) return at }
      return 0
    }

    function emit(role, v) { gsub(/[\n\t\r]+/, " ", v); print role " " substr(v, 1, 300) }
    function statement(v,   k) { print "payload 1"; k = sql_verb(v); if (k != "") print "verb " k }
    function value(role, v) {
      if (role == "q") statement(v)
      else if (role != "." && role != "P") emit(role, v)
    }

    END {
      at = locate(text, 0)
      if (!at) { print "loose " sql_verb(text); exit }
      n = length(shorts)
      for (i = 1; i < n; i += 2) S[substr(shorts, i, 1)] = substr(shorts, i + 1, 1)
      nl = split(longs, L, " ")
      for (i = at + 1; i <= nw; i++) {
        w = W[i]; k = K[i]
        if (k == "<")   { i++; emit("f", W[i]); continue }
        if (k == ">")   { i++; continue }
        if (k == "<<")  { i++; print "heredoc 1"; continue }
        if (k == "<<<") { i++; print "payload 1"; v = sql_verb(W[i]); if (v != "") print "hereverb " v; continue }
        if (w == "--") { plain = 1; continue }
        if (!plain && w ~ /^--/) {
          name = substr(w, 3); v = ""; eq = index(name, "=")
          if (eq) { v = substr(name, eq + 1); name = substr(name, 1, eq - 1) }
          gsub(/_/, "-", name)
          print "flag --" name
          for (j = 1; j <= nl; j++) {
            split(L[j], e, ":")
            if (length(name) >= e[3] && index(e[1], name) == 1) {
              if (!eq) { i++; v = W[i] }
              value(e[2], v)
              break
            }
          }
          continue
        }
        if (!plain && w ~ /^-./) {
          m = length(w)
          for (j = 2; j <= m; j++) {
            c = substr(w, j, 1)
            print "flag -" c
            if (!(c in S)) continue
            if (j < m) v = substr(w, j + 1)
            else if (S[c] == "P") v = ""
            else { i++; v = W[i] }
            value(S[c], v)
            break
          }
          continue
        }
        npos++
        emit("pos" (npos == 1 ? "" : "rest"), w)
        v = sql_verb(w); if (v != "") print "loose " v
      }
    }')
  while IFS=' ' read -r role val; do
    case "$role" in
      payload)  GUARD_SQL_PAYLOAD=1 ;;
      heredoc)  GUARD_SQL_HEREDOC=1 ;;
      verb)     [ -n "$GUARD_SQL_VERB" ] || GUARD_SQL_VERB="$val" ;;
      hereverb) GUARD_SQL_HEREVERB="$val" ;;
      loose)    GUARD_SQL_LOOSE="$val" ;;
      flag)     GUARD_SQL_FLAGS="$GUARD_SQL_FLAGS $val" ;;
      h)        GUARD_SQL_HOSTS[${#GUARD_SQL_HOSTS[@]}]="$val" ;;
      d|pos)    GUARD_SQL_CONNS[${#GUARD_SQL_CONNS[@]}]="$val" ;;
      f)        [ "$val" = - ] || GUARD_SQL_FILES[${#GUARD_SQL_FILES[@]}]="$val" ;;
      o)        GUARD_SQL_PORT="$val" ;;
      s)        GUARD_SQL_SOCKET="$val" ;;
      x)        GUARD_SQL_CREDS="$val" ;;
    esac
  done <<EOF
$out
EOF
  [ -n "$out" ]
}

# guard_sql_file_contents <file> — bounded read (64 KiB, same cap
# guard_script_bodies uses), or nothing if unreadable.
guard_sql_file_contents() {
  local file="$1"
  case "$file" in "~/"*) file="$HOME/${file#\~/}" ;; esac
  [ -f "$file" ] && [ -r "$file" ] || return 1
  head -c 65536 "$file" 2>/dev/null
}

# guard_sql_host — the host this invocation names, into $GUARD_SQL_HOST: the
# first that is not this machine when it names several, or nothing.
GUARD_SQL_LOCAL='^(localhost|127\.0\.0\.1|::1|\[::1\]|/.*)$'
GUARD_SQL_HOST=''
guard_sql_host() {
  GUARD_SQL_HOST=''
  for GUARD_SQL_HOST in ${GUARD_SQL_HOSTS[@]+"${GUARD_SQL_HOSTS[@]}"}; do
    [[ "$GUARD_SQL_HOST" =~ $GUARD_SQL_LOCAL ]] || break
  done
}

# guard_sql_pipe_input — the last pipeline stage feeding the invocation's
# standard input, into $GUARD_SQL_UPSTREAM, or 1 when nothing is piped into it.
# guard_segments splits on `|`, so the relationship only survives in the raw
# command line.
GUARD_SQL_UPSTREAM=''
guard_sql_pipe_input() {
  local pre="$GUARD_SQL_BEFORE" up
  pre="${pre%"${pre##*[![:space:]]}"}"
  case "$pre" in
    *'||') return 1 ;;   # a shell OR, not a pipe
    *'|') ;;
    *) return 1 ;;
  esac
  up="${pre%|}"
  # Only the stage that actually writes to the client: in `cat dump.sql |
  # gunzip | mysql` it is gunzip, and what cat read says nothing about it.
  up="${up##*[;&|]}"
  # Nothing left is another client: guard_sql_locate starts behind the
  # previous one it read, as in `mysql -e "select concat(…)" | mysql`.
  GUARD_SQL_UPSTREAM="$(guard_trim "$up")"
  [ -n "$GUARD_SQL_UPSTREAM" ] || GUARD_SQL_UPSTREAM='client'
  return 0
}

# guard_sql_pipe_classify — classify what a pipe feeds into the client.
#
# Piping into a database client is executing arbitrary SQL against whatever
# target the client names; `mysql db < migrate.sql` and `cat migrate.sql |
# mysql db` are the same operation written two ways, and only the first was
# ever visible to this guard. Where the producer is text this file can read
# (echo/printf/cat) it is scanned like any other payload and a read-only
# pipeline stays silent. Where it is opaque — mysqldump, pg_dump, curl, gunzip,
# a script — there is nothing to scan and the invocation asks: a restore is not
# a thing to discover afterwards.
guard_sql_pipe_classify() {
  local up head kw sql t i n
  guard_sql_pipe_input || return 1
  up="$GUARD_SQL_UPSTREAM"
  guard_tokenize "$up"
  n=${#GUARD_TOKENS[@]}
  [ $n -gt 0 ] || return 1
  head="${GUARD_TOKENS[0]##*/}"

  case "$head" in
    echo|printf)
      # An inline string, so the quotes are the shell's and carry no SQL
      # meaning: strip them all rather than one outer layer, or `echo -e
      # "drop …"` hides behind its flag.
      sql="$(guard_trim "${up#*"${GUARD_TOKENS[0]}"}")"
      kw=$(printf '%s' "$sql" | tr -d "\"'" | guard_sql_destructive_word) || return 1
      GUARD_ACTION="SQL $kw (piped)"
      return 0 ;;
    cat)
      i=1
      while [ $i -lt $n ]; do
        t="${GUARD_TOKENS[$i]}"
        i=$((i + 1))
        case "$t" in -*) continue ;; esac
        kw=$(guard_sql_file_contents "$t" | guard_sql_destructive_word) || continue
        GUARD_ACTION="SQL $kw (piped from $t)"
        return 0
      done
      return 1 ;;
  esac

  GUARD_ACTION="piped SQL (from $head)"
  return 0
}

# guard_sql_classify — the shared guard_classify_extra body for both profiles.
# Each payload channel in turn, stopping at the first destructive keyword:
# inline -e/-c values, herestring, heredoc body, `-f`/redirected file, and
# finally standard input from a pipe — which is only consulted when no other
# channel supplied a statement, since a client given -e/-f never reads stdin.
guard_sql_classify() {
  local kw file

  guard_sql_locate
  if ! guard_sql_parse; then
    GUARD_ACTION='SQL (the statement could not be read)'
    return 0
  fi

  if [ -n "$GUARD_SQL_VERB" ]; then
    GUARD_ACTION="SQL $GUARD_SQL_VERB"
    return 0
  fi
  if [ -n "$GUARD_SQL_HEREVERB" ]; then
    GUARD_ACTION="SQL $GUARD_SQL_HEREVERB (herestring)"
    return 0
  fi

  if [ "$GUARD_SQL_HEREDOC" = 1 ]; then
    file=$(guard_heredoc_body_for "$GUARD_RAW_CMD" "$GUARD_SEG")
    if [ -n "$file" ]; then
      GUARD_SQL_PAYLOAD=1
      if kw=$(printf '%s\n' "$file" | guard_sql_destructive_word); then
        GUARD_ACTION="SQL $kw (heredoc)"
        return 0
      fi
    fi
  fi

  # A verb standing where no statement was recognised still counts — the same
  # role guard_embedded_invocation plays for wrapped mentions elsewhere.
  if [ -n "$GUARD_SQL_LOOSE" ]; then
    GUARD_ACTION="SQL $GUARD_SQL_LOOSE"
    return 0
  fi

  for file in ${GUARD_SQL_FILES[@]+"${GUARD_SQL_FILES[@]}"}; do
    GUARD_SQL_PAYLOAD=1
    if kw=$(guard_sql_file_contents "$file" | guard_sql_destructive_word); then
      GUARD_ACTION="SQL $kw (file $file)"
      return 0
    fi
  done

  [ "$GUARD_SQL_PAYLOAD" = 0 ] || return 1
  guard_sql_pipe_classify
}
