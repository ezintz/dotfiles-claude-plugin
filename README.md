# dotfiles-claude-plugin

A [Claude Code](https://claude.ai/code) plugin, `dotfiles`: an env guard that
makes destructive commands aimed at a non-local target ask first, plus review,
debugging and authoring skills. It is the Claude Code part of my
[dotfiles](https://github.com/ezintz/dotfiles), usable on its own.

```sh
claude plugin marketplace add ezintz/dotfiles-claude-plugin
claude plugin install dotfiles@ezintz
```

## The env guard

A `PreToolUse` hook on the Bash tool. When a command would change something
that is not on this machine — a Kubernetes context, a Terraform workspace, a
database host, a protected branch, a GitHub repository — it returns
`permissionDecision: "ask"`, and the prompt names the target the command
actually resolves to. Everything else, including read-only commands against
those same targets, runs under your normal permission mode.

It covers `kubectl`, `helm`, `terraform`/`tofu`, `openstack`, `argocd`, `git`,
`gh`, `glab`, `mysql`/`mariadb`, `mysqladmin`, `psql`, `dropdb` and
`pg_restore`, and the wrappers `ansible`, `helmfile`, `terragrunt` and
`skaffold`. It also asks before `tmux kill-server` or `kill-session` on the
server your own terminals run in, unless `-L` or `-S` names another one. It
reads through `sh -c`, `eval`, heredocs piped into a shell or `ssh`, scripts the
command runs, and `make` recipes. Routine collaboration — opening and commenting
on PRs, pushing your own branch — never prompts: a guard that asks all the time
gets approved without reading.

A target counts as local only when the command shows it. `psql -h localhost -c
"drop …"` passes; `psql "$DATABASE_URL" -c "drop …"` asks even when the variable
points at your laptop, because the guard cannot see that. Name the host, or add
an allowlist rule.

**What it runs itself.** To name a target the hook calls `kubectl config
current-context`, `docker context show` and `inspect`, `terraform workspace
show`, and `git` (`config --get`, `rev-parse`, `remote get-url`, `show`) in your
project. All of them only read.

**Per-project allowlist:** `~/.claude/guard-allow.conf`, one rule per line,
`<project dir> | <binary> | <target glob> | <action glob>`:

```
~/work/acme-api | mysql | host bench-db.internal* | *
~/work/acme-api | psql | connection $DATABASE_URL* | *
```

Inside that checkout, SQL against the benchmark database runs unprompted, while
every other host still asks. The target is the text the prompt shows. The file
is ignored unless you own it, and any Bash command that names it asks. Claude's
file tools do not go through this hook, so keep them off it with a rule in
`~/.claude/settings.json`: `"permissions": {"deny": ["Edit(~/.claude/guard-allow.conf)"]}`.

### Requirements and updates

- macOS or Linux with `/bin/bash` (3.2 or later), `awk`, `sed`, `grep` and `jq`.
  Without `jq` it asks for anything that names one of the tools above. Windows
  is not supported.
- Claude Code 2.1.323 or later. The hook is registered with `onFailure: "block"`:
  if it cannot start or runs into its timeout, the command is blocked. If it
  cannot read or classify a command within 10 seconds, it asks.
- An installed copy changes only when you run `claude plugin update
  dotfiles@ezintz`, or when auto-update is on for the marketplace (off by
  default for one you added yourself; `/plugin` → Marketplaces). A fix released
  here does not reach you before that.

### What the guard does not catch

It is a guard against mistakes by a model that is cooperating, **not a security
boundary**. It only ever asks — it denies nothing, and it reads the text of a
command, not what the command does. Something that wants to get around it can.
For a boundary, use credentials that cannot do the damage, or
[sandboxing](https://code.claude.com/docs/en/sandboxing).

These pass without a prompt:

- **Code that reaches an API without the CLI**: a Kubernetes or database client
  library, `curl` against an API, `python3 script.py`, and list-form calls in
  `python -c` or `node -e`.
- **Scripts beyond one level or 64 KB**: a script started by a script, and what
  comes after the first 64 KB of one, or of a SQL file. At most four scripts and
  four `make` targets per command are read, `make -C` not at all.
- **Wrappers it does not know**: `npm run`, `just`, `task`, CI pipelines a push
  starts.
- **Aliases and functions from your shell profile** (`k delete …`). Git aliases
  are resolved.
- **A command word held in a variable** (`$K delete pod x`), and quotes,
  parentheses or `$(…)` between a tool's name and its verb
  (`kubectl -n $(cat ns) delete …`). Planned for a later release.
- **Tunnels**: a port-forward or SSH tunnel makes production look like
  `localhost`. So does an entry in `/etc/hosts`.
- **What SQL means**: a statement held in a variable (`-e "$SQL"`), `call purge()`, `\i file`, `source file`, `insert … select`
  and functions with side effects. Only the verbs `drop`, `truncate`, `delete`,
  `update`, `alter`, `rename`, `grant`, `revoke`, `replace`, `lock`, `kill`,
  `shutdown` and `merge` count.
- **Other ways to run something**: MCP tools, Claude Code's Monitor and
  PowerShell tools, and the shell commands a skill injects as it loads never
  reach this hook.
- **Your own environment**: the guard trusts `PATH` and `HOME`. Whoever sets
  those for a session, a checked-in `.claude/settings.json` in a repository you
  trust included, decides which `jq` it runs and which allowlist it reads.

Found one that is not on this list? See [SECURITY.md](SECURITY.md).

## Skills

Namespaced as `/dotfiles:<name>`:

| Skill | For |
| --- | --- |
| `debugging` | systematic root-cause debugging |
| `skill-reviewer` | reviewing a skill against Anthropic's authoring guidance |
| `rule-reviewer` | reviewing `.claude/rules/` files |
| `session-learnings` | an end-of-work pass that records durable lessons |
| `macos-process-measurement` | measuring how much CPU a process really uses on macOS, for benchmarks and before/after comparisons |
| `claude-settings-sync` | comparing `~/.claude/settings.json` with the dotfiles copy (only useful with the dotfiles) |

## Development

```sh
bats tests/guards.bats
python3 tests/matrix.py          # -v for prompt text, -k PATTERN to filter
claude plugin validate . --strict
```

The two suites do different jobs. `guards.bats` pins one behaviour at a time,
each case carrying the reason it exists; `tests/matrix.py` sweeps the *product*
of the things that decide how a heredoc body is read — who consumes it, which
exec API it calls, how the binary is spelled, what writes the script that runs —
and prints a table of every divergence. It is what finds the holes that
`guards.bats` then pins, so a new consumer or exec API is worth one line there
first. It exits non-zero on any divergence.

The tests need `bats` 1.5 or later, `jq`, `git`, and Python 3 with nothing but
its standard library. They put stub binaries first on the `PATH`, use a
temporary `HOME`, and contact nothing.

Profiles live in `hooks/guards/<tool>.guard`; adding a tool is one new file.
How the guard is built and what every rule in it protects against is in
[CLAUDE.md in the dotfiles](https://github.com/ezintz/dotfiles/blob/main/CLAUDE.md#claude-code-configuration-claude).
Bump `version` in `.claude-plugin/plugin.json` with every change, and note it in
[CHANGELOG.md](CHANGELOG.md): installed copies only update when it moves.

## License

[WTFPL+](LICENSE).
