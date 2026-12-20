# Digest gate (the release key's lock)

An NVIDIA OpenShell **supervisor middleware**. OpenShell sends it every request its
policy already admitted to the local registry host, before the request leaves the
sandbox. A publish (`PUT /<name>`) passes only when the tarball's sha256, name and
version are **both** the Builder's bytes (recorded on the host by `bake-reviewer.sh`,
which no sandbox can write) **and** approved by the Reviewer, and only once. So
neither agent can release alone: the Builder cannot publish or approve (policy), and
the Reviewer cannot get its own bytes counted as the Builder's. Anything else that writes (unpublish,
dist-tag edits) is refused. Reads pass.

The refusal is OpenShell's: the agent sees `403 Forbidden ... middleware_denied`, and
OpenShell's own log records
`HTTP:PUT [MED] DENIED ... [policy:registry engine:middleware] ... reason:middleware_denied:fifth-eye`.

## Pieces

| Port | What | Who may reach it (OpenShell policy decides) |
|---|---|---|
| 50051 | gRPC middleware (`SupervisorMiddleware`, legacy unary HTTP hook) | the gateway and sandbox supervisors only |
| 4874 | `POST /approve {name, version, sha256}` -> 201 | the Reviewer |
| 4873 | Verdaccio, `127.0.0.1` on the host | sandboxes as `host.openshell.internal:4873`, through the middleware |

State: `baked.jsonl` (host bake step), `approvals.jsonl` and `approvals.used.jsonl` (one JSON per line), and
`gate.log` with `APPROVE`, `ACCEPT`, `REJECT ... why=<reason>` and `PASS` lines.
Env: `GATE_BAKED`, `GATE_APPROVALS`, `GATE_LOG`, `GATE_GRPC_BIND`, `GATE_HTTP_PORT`, `GATE_HTTP_HOST`.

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

- Uses the legacy HTTP hook (`EvaluateHttpRequest`, removed in OpenShell 0.2.0;
  the newer streaming `HttpHooks` is the port).
- Plain gRPC without peer authentication, on a box that only runs this demo.
- Who may approve is decided by OpenShell policy on port 4874, not by the gate.
