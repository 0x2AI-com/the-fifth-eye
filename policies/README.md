# Policies

One OpenShell policy per agent. Each OpenClaw agent runs under its own OpenClaw profile, because the
OpenShell plugin takes one policy for the whole plugin, not one per agent.

| | builder | reviewer |
|---|---|---|
| Workspace (the repo) | read-write, synced back | its own copy; OpenClaw `workspaceAccess: "ro"` syncs nothing back |
| `/tmp`, `/dev/null` | read-write | read-write |
| System folders | read-only | read-only |
| Network | none | none |

Why no network at all: OpenClaw talks to the model and to the team room (NemeOS) from its gateway, outside
the sandbox. The sandbox holds the agent's hands (shell and files), and they need no internet to fix and test
this repo. Any outbound connection from inside is blocked and logged, for example:

```
[ocsf] NET:OPEN [MED] DENIED /usr/local/bin/node(107) -> registry.npmjs.org:443 [policy:- engine:opa] [reason:transparent_tcp_policy_denied]
```

The block is real, not just a log line. OpenShell's `enforcement: audit` (log, then allow) is set per allowed
endpoint, and these policies allow no endpoint, so there is nothing to audit. Measured inside the sandboxes on
OpenShell 0.1.12, in both the builder and the reviewer sandbox: `node -e "https.get('https://example.com')"`
fails at once with `EACCES`. `npm install` does not fail fast: it keeps retrying the blocked registry and was
still waiting when stopped after 60 seconds.

Note: `npm` shows up as `/usr/local/bin/node`, and it retries, so one `npm install` gives several lines.
A blocked file write (for example to `/etc`) is refused with `Permission denied` but is not logged.

Both policies set `landlock.compatibility: hard_requirement`: if the kernel cannot provide Landlock (the file
walls), the sandbox refuses to start instead of running without them. Measured: with it set, a sandbox starts
on WSL2 (kernel 6.18), and a write to `/home/node`, a folder the sandbox user owns but the policy does not
list, is refused.

Check a policy offline: `openshell policy lint policies/builder.yaml`
