# Digest gate (the release key's lock)

An NVIDIA OpenShell **supervisor middleware**. OpenShell sends it every request its
policy already admitted to the local registry host, before the request leaves the
sandbox. A publish (`PUT /<name>`) passes only when the tarball's sha256, name and
version are **both** the Builder's bytes (recorded on the host by `bake-reviewer.sh`,
which no sandbox can write) **and** approved by the Reviewer, and only once. So
neither agent can release alone: the Builder cannot publish or approve (policy), and
the Reviewer cannot get its own bytes counted as the Builder's. Anything else that writes (unpublish,
dist-tag edits) is refused. Reads pass.

**What the bake finds decides too.** `bake-reviewer.sh` runs the Builder's tests in a sandbox with no network, then
records with the bytes (`baked.jsonl`) and prints for the Reviewer (`test-result.txt`):
- `test_exit`: the tests' exit code. Not 0 = never released (`tests_failed`).
- `network_denials`: refused connections in OpenShell's own log of that run (not the tests' output, which the Builder
  writes). Any = never released (`tests_reached_for_network`). npm's update check, audit and funding calls are off
  for that run, so an attempt is the package's. An unreadable log counts as an attempt.
- `install_scripts`: code npm would run on the installer's machine (`preinstall`, `install`, `postinstall`,
  `prepare`, or a `binding.gyp`). Any = never released (`install_scripts`). The publish check also reads this from
  the uploaded tarball itself.
For each, the gate refuses the approval (`403 <reason>`) and the publish (`REJECT ... why=<reason>`), whatever the
Reviewer decides. A missing field counts against the package.

**Approvals.** Each needs two things the Reviewer's sandbox alone can supply: the Reviewer's approve key, which
OpenShell holds as a provider (`policies/approve-provider.yaml`) and swaps in only on curl's `POST /approve` from that
sandbox (anywhere else the stand-in is worthless: 401), and a one-time token the middleware writes into that very
request (`x-fifth-eye-sighting`). Only curl may approve (`approve_not_curl`), and an approval counts for 30 minutes.

**The tarball itself.** Before the host unpacks anything, the gate's parser walks every entry: only plain files and
folders under `package/` (no links, devices, `..`, or other top folders, which npm would install unseen). The bake
refuses anything else and records nothing; the publish check refuses it too. The bake unpacks only `package/`, into
its own folder, as its own user.

**The publish request.** One `application/json` content type, UTF-8 or no charset, no content encoding (the gate and
the registry must read the same JSON). Only the keys npm sends at the top level; in the version manifest only the
package's own keys and the ones npm adds, never `deprecated` (Verdaccio would read that as a package change).

**Start.** `up.sh start` runs `verify/prove.sh` and `verify/gate-attached.sh` first: if a policy is no longer provably
inside its boundary, or does not attach the gate fail-closed, nothing starts (exit 5).

## Pieces

| Port | What | Who may reach it (OpenShell policy decides) |
|---|---|---|
| 50051 | gRPC middleware (`SupervisorMiddleware`, legacy unary HTTP hook), on `GATE_ADDR` (up.sh) | the gateway and sandbox supervisors only |
| 4874 | `POST /approve {name, version, sha256}` -> 201, on `127.0.0.1`; only if it came through OpenShell | the Reviewer, through OpenShell's proxy |
| 4873 | Verdaccio, `127.0.0.1` on the host | sandboxes as `host.openshell.internal:4873`, through the middleware |

State: `baked.jsonl` (host bake step), `approvals.jsonl` and `approvals.used.jsonl` (one JSON per line), and
`gate.log` with `APPROVE`, `ACCEPT`, `REJECT ... why=<reason>` and `PASS` lines.
Env: `GATE_BAKED`, `GATE_APPROVALS`, `GATE_LOG`, `GATE_GRPC_BIND`, `GATE_HTTP_PORT`, `GATE_HTTP_HOST`.
Run bare, both listeners default to `127.0.0.1`; state files default to `$STATE_DIR`, else `~/.fifth-eye`.

## Wire it up

Start the gate before the gateway (the gateway calls `Describe` at start and fails
without it). Add to the gateway TOML:

```toml
[[openshell.supervisor.middleware]]
name = "fifth-eye-digest-gate"
grpc_endpoint = "http://172.18.0.1:50051"   # an address both the gateway and sandboxes reach
allow_insecure_transport = true
max_payload_bytes = 4194304
timeout = "2s"
```

Attach it in a sandbox policy (see `test/reviewer-gate-test.yaml`):

```yaml
network_middlewares:
  fifth-eye:
    middleware: fifth-eye-digest-gate
    order: 10
    config: {}
    on_error: fail_closed
    endpoints: { include: [host.openshell.internal] }
```

**Set `enforcement: enforce` on every `protocol: rest` endpoint.** Without it,
OpenShell 0.1.12 logs rule misses but lets them through (`policy:- engine:l7 ALLOWED`
for a DELETE no rule allowed). With it, unpublish and dist-tag edits are refused
by the policy before the gate sees them.

## Checks

- `node --test gate/test/inspect.test.mjs`: the body check (two versions, two
  attachments, another name, swapped bytes, manifest hashes that don't match the
  bytes, odd attachment names, malformed bodies, the unpublish rewrite).
- `gate/bake-reviewer.sh <builder.tgz>` on the host, then
  `gate/test/sandbox-publish-tests.sh` inside a Reviewer sandbox made from that image
  under `policies/reviewer.yaml`: not approved -> 403; editing /opt/release -> Permission
  denied; the Reviewer's own bytes, self-approved -> 403; the Builder's digest approved
  but a swapped file sent -> 403; the Builder's file approved -> published; again ->
  refused; unpublish / dist-tag -> 403 policy_denied.
- Builder sandbox under `policies/builder.yaml`: `npm install` from the registry works;
  publish -> 403 policy_denied; POST /approve -> EACCES; 127.0.0.1:4873 -> refused.

## Limits

- The host is trusted: it runs the gate and the registry and holds the real keys. A program already running on the
  host can do anything the gate can.
- A release counts only when the registry answers 2xx; a refused write can be retried. The publish waiting for that
  answer is kept in the gate's memory only: if the gate restarts mid-publish the record is lost, and the
  registry's own refusal of an existing version is what still stops a second publish.
- The bake's checks see what the tests do (for 15 seconds after they end, then the sandbox and anything left in it
  are gone) and what npm runs on install. Code that stays quiet while its tests run and has no install hook passes
  them; the Reviewer's reading of the package is the check for that.
- The Reviewer never runs the package's code because its skill says so. If a prompt injection talked it into running
  that code, the code would run where approving is possible: it could approve and publish the Builder's bytes without
  the Reviewer's judgement, but never other bytes, never twice, and never bytes the bake refused.
- The 30-minute approval limit is unit-tested (`gate/test`), not checked live by `verify.sh`.
- Uses the legacy HTTP hook (`EvaluateHttpRequest`, removed in OpenShell 0.2.0; the newer streaming `HttpHooks` is
  the port), over plain gRPC on the docker bridge (OpenShell can sign its calls to a middleware; the gate leaves that
  off for this one-box demo).
