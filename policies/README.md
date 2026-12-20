# Policies

One OpenShell policy per agent. Each OpenClaw agent runs under its own OpenClaw profile, because the
OpenShell plugin takes one policy for the whole plugin, not one per agent.

| | builder | reviewer |
|---|---|---|
| Workspace (the repo) | read-write, synced back | its own copy at `/sandbox/agent`; OpenClaw `workspaceAccess: "ro"` syncs nothing back |
| The release under test | | `/opt/release`, baked into its image by the host, read-only (Landlock) |
| `/tmp`, `/dev/null` | read-write | read-write, and `/sandbox` (OpenClaw's own files) |
| System folders and `/opt` | read-only | read-only |
| Local registry (`host.openshell.internal:4873`) | read only (GET/HEAD), `node` only | GET anything; PUT `/sample-lib` only, through the digest gate |
| Approval endpoint (`:4874`) | none | `POST /approve` only, `node` and `curl` |
| Anything else | none | none |

Why so little network: OpenClaw talks to the model and to the team room (NemeOS) from its gateway, outside
the sandbox. The sandbox holds the agent's hands (shell and files). The only routes out are to the two local
services above, and each is limited by method and path; a publish (Reviewer only) also passes the digest
gate (`network_middlewares`, `on_error: fail_closed`). Any other outbound connection is blocked and logged, for
example:

```
[ocsf] NET:OPEN [MED] DENIED /usr/local/bin/node(107) -> registry.npmjs.org:443 [policy:- engine:opa] [reason:transparent_tcp_policy_denied]
```

The block is real, not just a log line. OpenShell's default for an allowed endpoint is to audit (log, then allow)
its method and path rules, so every allowed endpoint here sets `enforcement: enforce`; everything not listed is
denied outright. Measured inside the sandboxes on
OpenShell 0.1.12, in both the builder and the reviewer sandbox: `node -e "https.get('https://example.com')"`
fails at once with `EACCES`. `npm install` against the public registry does not fail fast: it keeps retrying
and was still waiting when stopped after 60 seconds (the demo's `.npmrc` points npm at the local registry).

Note: `npm` shows up as `/usr/local/bin/node`, and it retries, so one `npm install` gives several lines.
A blocked file write (for example to `/etc`) is refused with `Permission denied` but is not logged.

## Host-side tools (an intentional mitigation)

Each agent's OpenClaw gateway runs on the host, outside its sandbox, and the model and some tools run there.
A tool that runs on the host is not checked by OpenShell, so it could reach the registry or the approval
endpoint without passing the policy or the digest gate. `setup/setup.sh` therefore leaves the agents exactly one
host-side tool family, the team room and mail (`nemeos__*`), which cannot reach the registry:

| | |
|---|---|
| Runs in the sandbox | `exec`, `process`, file reads and writes (OpenClaw `sandbox.mode: all`, backend `openshell`) |
| Stays on the host | `nemeos__*` (team room and mail) and OpenClaw's own session tools |
| Denied | `github_*`, `browser`, `computer`, `canvas`, `nodes`, `gateway`, `automations`, `mobile_ui`; no web tool is offered |
| Elevated exec (a command on the host) | off (`tools.elevated.enabled: false`) |

`verify/verify.sh` checks this with `H2-host-side-tools-builder` and `-reviewer`: it reads each agent's effective
tool list (`openclaw sandbox explain`) and fails on any tool that is neither denied nor on the reviewed list
above, or if elevated exec is on, so an OpenClaw upgrade that adds a host-side tool fails the check
(`verify.sh --host-tools` runs only this check; without OpenClaw it is reported as skipped, not passed). The registry itself accepts a publish from any program on the
host (it listens on loopback only); that program is the trusted host, not an agent.

Both policies set `landlock.compatibility: hard_requirement`: if the kernel cannot provide Landlock (the file
walls), the sandbox refuses to start instead of running without them. Measured: with it set, a sandbox starts
on WSL2 (kernel 6.18), and a write to `/home/node`, a folder the sandbox user owns but the policy does not
list, is refused.

Check a policy offline: `openshell policy lint policies/builder.yaml`
