# Shared target resolution for the kubectl and helm profiles. Not a profile
# itself (the dispatcher only globs *.guard), sourced by both.

# guard_kube_override — prints why the context name says nothing about the
# cluster this invocation reaches, or returns 1 when it does decide. `orbstack`
# is local only as long as no other kubeconfig, endpoint or identity replaces
# what that name stands for on this machine.
guard_kube_override() {
  local flags=''
  if guard_is_remote_wrapper; then
    # Runs on another host / in another container, with its own kubeconfig.
    printf '(remote via %s)' "$GUARD_HEAD"; return 0
  fi
  guard_flag_values '--kubeconfig'
  if [ ${#GUARD_VALUES[@]} -gt 0 ] || guard_assigned 'KUBECONFIG'; then
    printf '(custom kubeconfig)'; return 0
  fi
  case "$GUARD_BIN" in
    kubectl)
      flags='--server|-s|--cluster|--token|--user'
      # There --user names who a role is bound to.
      [[ " ${GUARD_ARGS[*]-} " == *' '*rolebinding' '* || " ${GUARD_ARGS[*]-} " == *' subject '* ]] \
        && flags='--server|-s|--cluster|--token' ;;
    helm)
      flags='--kube-apiserver|--kube-token'
      [ -z "${HELM_KUBEAPISERVER:-}" ] || { printf '(endpoint from HELM_KUBEAPISERVER)'; return 0; } ;;
  esac
  if [ -n "$flags" ]; then
    guard_flag_values "$flags"
    # Not the value: it may be a token.
    [ ${#GUARD_VALUES[@]} -eq 0 ] || { printf '(endpoint or identity set by flag, not by context)'; return 0; }
  fi
  if [ "$GUARD_BIN" != kubectl ] && guard_assigned 'HELM_KUBE[A-Z_]*'; then
    printf '(HELM_KUBE* set in this command: %s)' "${GUARD_VALUES[*]}"; return 0
  fi
  return 1
}

# guard_kube_switches — the contexts this command switches to, into
# GUARD_VALUES[]. All of them, wherever they stand and whatever script they are
# in: which one a later command inherits depends on what ran in between.
guard_kube_switches() {
  local v
  GUARD_VALUES=()
  case "$GUARD_ALL_SEGMENTS" in *-context*|*kubectx*) ;; *) return 0 ;; esac
  while IFS= read -r v; do
    [ -n "$v" ] && GUARD_VALUES[${#GUARD_VALUES[@]}]="$v"
  done <<EOF
$(printf '%s\n' "$GUARD_ALL_SEGMENTS" \
    | grep -vE "^[[:space:]]*(#|($GUARD_PRINTERS)([[:space:]]|\$))" \
    | grep -oE '(use-context|set[[:space:]]+current-context|(^|[[:space:]])kubectx)[[:space:]]+[^[:space:]]+' \
    | grep -vE 'kubectx[[:space:]]+-.' \
    | sed -E 's/.*[[:space:]]//' | tr -d "\"'")
EOF
}

# guard_resolve_target — the kube context the *current segment* targets.
# Read per segment, never off the whole command line: a command line can carry
# more than one context, and taking the first match approves the production
# apply on the strength of the local one. In order: an explicit flag, a switch
# made by this same command, the current context.
guard_resolve_target() {
  local ctx kubectl_bin
  guard_kube_override && return 0
  guard_flag_values '--context|--kube-context'
  ctx=$(guard_first_unsafe "$GUARD_KUBE_LOCAL_CONTEXTS")
  [ -n "$ctx" ] || [ "$GUARD_BIN" != helm ] || ctx="${HELM_KUBECONTEXT:-}"
  if [ -z "$ctx" ]; then
    guard_kube_switches
    ctx=$(guard_first_unsafe "$GUARD_KUBE_LOCAL_CONTEXTS")
  fi
  if [ -z "$ctx" ]; then
    kubectl_bin="$(command -v kubectl || echo /opt/homebrew/bin/kubectl)"
    ctx=$("$kubectl_bin" config current-context 2>/dev/null || true)
  fi
  printf '%s' "$ctx"
}

guard_reason() {
  printf 'Destructive %s "%s" targets NON-LOCAL context "%s" (Preview/Release/Staging/Production class). Explicit user confirmation required.' \
    "$GUARD_BIN" "$GUARD_ACTION" "${1:-unknown}"
}

# Clusters that only ever exist on this laptop. Everything else — including
# unknown contexts and custom kubeconfigs — has to be confirmed.
# colima names its kube context after the profile (`colima` for the default one,
# `colima-<profile>` otherwise), the same shape as kind and k3d.
GUARD_KUBE_LOCAL_CONTEXTS='^(orbstack|docker-desktop|docker-for-desktop|minikube|kind(-[A-Za-z0-9_.-]+)?|k3d-[A-Za-z0-9_.-]+|rancher-desktop|colima(-[A-Za-z0-9_.-]+)?)$'
