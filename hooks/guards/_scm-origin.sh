# Shared origin-repo resolution and `api` handling for the gh and glab profiles. Not a profile
# itself (the dispatcher only globs *.guard), sourced by both.

# guard_scm_origin_slug — `host/owner/repo` for the repository the current
# working directory pushes to, or nothing.
#
# Parsed locally from the git remote rather than asked of `gh`/`glab`, so
# resolving a target never costs an API round-trip. The host is kept because it
# is the part that distinguishes a company GHES/self-hosted GitLab from the
# public instance, which is exactly what the prompt needs to show.
guard_scm_origin_slug() {
  local url
  url=$(git remote get-url origin 2>/dev/null) || return 0
  [ -n "$url" ] || return 0
  url="${url#*://}"     # https://host/owner/repo -> host/owner/repo
  url="${url#*@}"       # git@host:owner/repo and https://user:token@host/... -> host...
  url="${url%.git}"
  printf '%s' "$url" | tr ':' '/'
}

# guard_scm_api — classifies `gh api` / `glab api`, which have no verb: the HTTP
# method decides. Both default to GET, and to POST as soon as any field flag is
# present. 0 with GUARD_ACTION set when it writes, 1 when it reads.
guard_scm_api() {
  local method
  method=$(guard_flag_value '-X|--method')
  if [ -z "$method" ]; then
    # An inferred POST on `api graphql` is almost always a read query, and
    # gating every one of those would make the guard unusable. An explicit
    # -X on graphql still asks.
    [ "${GUARD_POS[1]:-}" = "graphql" ] && return 1
    guard_flag_values '-f|-F|--field|--raw-field|--input'
    [ ${#GUARD_VALUES[@]} -gt 0 ] || return 1
    method='POST (inferred from field flags)'
  fi
  case "$method" in
    [Gg][Ee][Tt]|[Hh][Ee][Aa][Dd]) return 1 ;;
  esac
  GUARD_ACTION="api -X $method"
  return 0
}

# guard_scm_api_path <sed-regex> — the endpoint argument matching it. Looked up
# by shape, because guard_positionals takes the word after an attached
# `-XDELETE` for that flag's value.
guard_scm_api_path() {
  printf '%s\n' ${GUARD_ARGS[@]+"${GUARD_ARGS[@]}"} | sed -nE "$1" | head -n1
}
