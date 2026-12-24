# Changelog

## 1.1.4

A security release of the env guard. Common spellings of destructive commands
passed without a prompt, and so did every command the hook failed on.

**Requires Claude Code 2.1.323 or later.**

### Will prompt more often

- SQL that changes data needs a literal local host to pass. `mysql -e "drop …"`
  without a host and `psql "$DATABASE_URL" -c "drop …"` now ask, also when they
  would reach a local database. Add `-h localhost`, or an allowlist rule such as
  `<project> | psql | connection $DATABASE_URL* | *`. A rule for
  `host localhost` no longer covers a command that names no host.
- SQL from a file the hook cannot read asks.
- `git push --force origin "$BRANCH"` asks, because the branch is not known.
  `"$(git branch --show-current)"` is understood.
- `git push --prune`, and a forced `--all` or `--tags`, ask.
- Any Bash command that names `guard-allow.conf` asks.

### Fixed

- Input the hook cannot read (broken JSON, a failing `jq`) asks; it passed.
- A crash asks, a hook that cannot start or times out blocks; both passed.
- Classifying stops after 10 seconds and asks. Reading 200 `mysql` calls in one
  command takes about 2 seconds, down from 14.
- `GUARD_JQ`, `GUARD_ALLOW_FILE` and `GUARD_SNAPSHOT_DIR` are gone. A repository
  could set them in its checked-in settings and switch the guard off.
- Commands continued with a backslash, followed by `2>&1` or `> file`, or with a
  comment behind them, are read as the shell reads them.
- Attached and bundled options (`-hprod`, `-Nse "drop …"`), shortened long
  options, and target flags given twice.
- `kubectl --server`, `--cluster`, `--user` and `--token`, `helm
  --kube-apiserver`, an exported `KUBECONFIG`, `PGHOST` or `TF_WORKSPACE`, and
  every context switch in the command count towards the target.
- `git push`: `-uf`, `--mir`, every refspec, `HEAD`, `-C <dir>`, a preceding
  `cd`, wildcard refspecs, and aliases of `push --force`.
- With bash 4.4 or later, which is every Linux machine, a script copied and then
  run by the same command is read. It was skipped without a word.

### Added

- `mariadb`, `mysqladmin`, `dropdb`, `pg_restore --clean` and `glab api` with a
  writing method.
- A guard for `tmux kill-server` and `kill-session` on the server the user works
  in.
- "What the guard does not catch" in the README, and `SECURITY.md`.

### Changed

- `git push --force-if-includes` without another force flag no longer asks; git
  forces nothing on it.
