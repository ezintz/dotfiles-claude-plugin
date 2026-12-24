# Security

## Reporting

Report a vulnerability privately: on GitHub, open the repository's **Security**
tab and choose **Report a vulnerability**
(<https://github.com/ezintz/dotfiles-claude-plugin/security/advisories/new>).
Please do not open a public issue for something that is not fixed yet.

A useful report has the exact command, the plugin version, your operating system
and `bash --version`. The hook can be asked directly, without running anything:

```sh
jq -n --arg c 'git push --force origin main' '{cwd: "/tmp", tool_input: {command: $c}}' \
  | /bin/bash hooks/env-guard.sh
```

No output means the command would run without a prompt.

Only the latest release gets fixes.

## What counts as a bypass

The env guard protects against mistakes by a cooperating model. It is not a
security boundary, and the README lists what it cannot see.

Please report:

- a command a model would plausibly write that destroys something on a target
  the README says is covered, and passes without a prompt;
- a prompt that names the wrong target;
- a way for a repository, a file in it, or the output of a command to switch the
  guard off or widen its allowlist, other than through `PATH` or `HOME`;
- input that makes the hook crash, hang or run a command of the input's choosing.

Not a bypass: anything under "What the guard does not catch" in the README, and
commands obfuscated on purpose (an encoded string that is decoded and run, a name
assembled from variables). An idea for closing one of those is welcome as an
ordinary issue. So is a prompt on a harmless command: too many of them, and
people stop reading.
