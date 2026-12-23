# The Fifth Eye: Two OpenClaw agents. Neither can ship alone.

Two OpenClaw agents, each in its own OpenShell sandbox, release one npm package together. The Builder may fix
and pack the code but cannot publish. The Reviewer may approve and publish, but only the Builder's exact bytes,
which the host bakes read-only into the Reviewer's image. A digest gate plugged into OpenShell lets one release
through only when both keys agree. Crew Guard (below) posts OpenShell's network and HTTP denials to the team room.

**For judges, four ways in:**

- **Watch the demo** (3:15): https://youtu.be/I5zKxrqf1gw. Its evidence: the [evidence index](docs/evidence/README.md),
  takes 13 (attack) and 19 (release); the [release's gate log](docs/evidence/take19-gate.log) shows the approval,
  the matching digest and the registry's `201`.
- **Verify the sandbox and release controls live, without a model, in one command:**
  `docker compose -f docker/compose.yaml up --build`. A passing run ends with `verify: ALL PASS (2 skipped: not checked)`,
  and the verifier container exits with code 2: the two skips are OpenClaw host-tool checks the image does not run. Needs Linux Docker with
  privileged containers and Landlock; see the [Docker guide](docker/README.md) and a
  [full run on Ubuntu](docs/evidence/docker-ubuntu-run.log). Or by hand:
  [steps 1-4 below](#tested-setup) (`./up.sh start`, the one-time gateway restart until it says
  `gateway: gate loaded`, then `verify/verify.sh`).
- **Watch a rogue Reviewer get refused, live and without a model:**
  `docker compose -f docker/compose.yaml run --rm --build verifier --rogue-reviewer`. A script plays both agents: the
  Builder tries to skip the review, the Reviewer tries to edit the package and to ship a copy of its own, and then the
  real release goes through.
  Each attempt is a real call from that agent's own sandbox, printed with the answer it got and who refused it. The
  same checks are in the full run above. A clean run of this mode exits with code 0 (the full run's 2 means two checks
  were skipped). See a [full run](docs/evidence/rogue-reviewer-run.log). This mode is on the `main` branch, not in the
  filmed build (`160e468`).
- **Run both agents locally, without NemeOS:** the [stand-in guide](stand-in/README.md) (a small mail-and-room
  server in this repo), then step 5.

## Tested setup

Tested on: Linux on WSL2 (kernel 6.18, Landlock on), Docker, NVIDIA OpenShell 0.1.12 (CLI, gateway and
`openshell-prover`), OpenClaw 2026.12.16, Node 24.24, Verdaccio 6.11.5. These are the versions we ran; the
scripts use whatever is on `PATH` and do not enforce them. We have run these steps by hand on our own test host only;
the [Docker verifier](docker/README.md), which runs steps 1-4 for you, has also passed on an Ubuntu 26.04.1 VM (clean copy of the code).

1. **Start the OpenShell gateway** and check it: `openshell status`. (We run
   `openshell-gateway --config ~/.config/openshell/gateway.toml`.)
2. **Start the release path:** `./up.sh start`. It starts the local registry (Verdaccio, `127.0.0.1:4873`)
   and the digest gate (middleware on the docker bridge address, `GATE_ADDR`, port 50051; approvals on
   `127.0.0.1:4874`), builds the agents' sandbox image and lints both policies.
3. **First time only: restart the OpenShell gateway.** Step 2 adds the gate to the gateway's TOML, and the
   gateway loads middleware only when it starts. Stop it and start it again with the same config while the
   gate is running (the gateway asks the gate to describe itself at start). Run `./up.sh start` once more: it
   should say `gateway: gate loaded` (it asks `openshell gateway info`).
4. **Check every wall, no model needed:** `verify/verify.sh`. It runs the gate's unit tests, the prover
   (each policy stays inside its boundary, and a policy widened by one rule does not), and a live boundary
   check in two throwaway sandboxes: Builder publish refused by policy, approval endpoint unreachable for the
   Builder, swapped or self-built tarballs refused by the gate, exactly one release. Exit 0 = every check ran and
   passed; 1 = a check failed; 2 = none failed but some were skipped (not checked on this host).
   `--prove` or `--boundary` runs one part; `--rogue-reviewer` plays ten of the boundary checks as a short story.
5. **The two-agent release** (needs a local model and a mail-and-room MCP server: NemeOS, or the stand-in in
   `stand-in/README.md`; see `setup/README.md`): `setup/setup.sh`, then give the Builder its job. When it has packed a tarball, the host
   runs `./up.sh bake <tgz>`, which records the digest, runs the package's tests in a throwaway sandbox with no
   network, and bakes the tarball and the test result into a new Reviewer image. Then
   restart the Reviewer's OpenClaw gateway (if the old Reviewer sandbox is still there, run
   `openclaw --profile reviewer sandbox recreate --all --force` with that gateway stopped) and give the
   Reviewer its turn.
6. **Between runs:** `./up.sh reset` archives the gate's records and drops the package from the registry;
   `./up.sh status` shows what is running; `./up.sh stop` stops the registry and the gate.

Trust model: the host is trusted. It runs the registry, the gate and the bake step, and the approval endpoint
accepts only approvals that came through OpenShell, but a program on the host that copies one within seconds
could still slip in, so run this on a machine only you use. The agents' OpenClaw gateways also run on the host,
so, on purpose, the only host-side tools they keep are the team room and mail; `verify.sh` fails if any other comes back
(`policies/README.md`, Host-side tools). The Reviewer never runs the package's code because its skill says so and the tests already ran without network; if a prompt injection talks it into running that code, the code runs where approve and publish are allowed. The gate logs each caller's process ancestry, but doesn't refuse on it. Details: `gate/README.md`, `policies/README.md`.

## Crew Guard plugin

Crew Guard tails OpenShell's sandbox log stream from the OpenClaw Gateway host. Run
`openshell sandbox list` with that host's OpenShell configuration to find the sandbox names
(`oc-` plus a hash). A sandbox exists only after its agent's first sandboxed run, so run each
agent once, then list the names; they stay the same after that. Configure one entry per sandbox. The `agent` value is the label used in room posts: set it to that agent's
NemeOS seat name (for example `oc-builder`), because teammates mail the name they read in a `BLOCKED` line.

```json
{
  "plugins": {
    "entries": {
      "crew-guard": {
        "enabled": true,
        "config": {
          "mcpUrl": "http://127.0.0.1:<port>/mcp",
          "room": "crew",
          "tokenFile": "/run/secrets/crew-guard-nemeos",
          "sources": [
            {"agent": "oc-builder", "sandbox": "oc-example"}
          ]
        }
      }
    }
  }
}
```

The gateway host needs `openshell` on PATH and access to read the configured sandbox logs.
Set `tokenFile` to a file containing a NemeOS seat credential that can post to the existing room.
Give the file mode `0600` (owner read/write only). The plugin trims the file at startup and
refuses to start if the configured file is empty or unreadable. For a one-off run, omit
`tokenFile` and set `CREW_GUARD_NEMEOS_TOKEN` in the gateway process environment instead.
The seat authenticates the post, while the configured agent
label identifies the sandbox whose call was blocked. Remote MCP endpoints use HTTPS.

A network denial produces a line such as
`BLOCKED builder: /usr/bin/perl -> neverssl.com:80 (transparent_tcp_policy_denied). Work goes on.`
Crew Guard reads the sandbox's `NET:OPEN DENIED` event. DNS and proxy companion lines from
the same connection contribute no additional room posts. After NemeOS confirms a room post,
the plugin suppresses repeats for the same agent and host:port for at least ten minutes.
OpenClaw's `crew_guard_status` tool returns `{denials, since}` with the latest 200 observed
denials, including repeats, and the earliest timestamp eligible on startup. The cursor,
cooldowns, and status are in memory. The delivery queue holds 64 pending posts. If it fills,
later denials still appear in status. A post that NemeOS did not confirm (an error, a
timeout or a full queue) starts no quiet window, so the next retry of the same call is reported
again: a rare duplicate line is preferred over a block nobody hears about.

Host names are matched as ASCII DNS names or IP addresses. A denial whose host is written
with non-ASCII letters (an internationalised name not in `xn--` form) is not posted.

Version 1 covers two measured OpenShell text formats: network denials (`NET:OPEN DENIED`) and
HTTP requests a REST rule refused (`HTTP:<method> ... DENIED`). With `registry.npmjs.org` set to
`read-only`, `npm install` works and `npm publish` is refused before anything leaves; the room line
reads `BLOCKED builder: PUT -> registry.npmjs.org:443/<package> (L7_REQUEST). Work goes on.`
A refused request whose URL carries a query string (`?`) is not posted; `npm publish` never
sends one. Filesystem denials do not appear in OpenShell's log, so Crew Guard cannot report them.

### Build and test

Use Node.js 24.16 or later and OpenClaw 2026.12.16, installed globally on the gateway host. The
project declares OpenClaw as a peer provided by the gateway. In a checkout of this repo:

```sh
npm ci --omit=peer
ln -s "$(npm root -g)/openclaw" node_modules/openclaw   # the build needs the gateway's own copy
npm test                                                 # offline; does not need the line above
npm pack                                                 # builds dist/, writes openclaw-crew-guard-0.1.0.tgz
openclaw --profile builder plugins install ./openclaw-crew-guard-0.1.0.tgz --force --accept-capabilities
```

`--force` is needed because a local archive is outside ClawHub review (without it: "Install
cancelled"); `--accept-capabilities` gives the plugin's capability consent (without it the plugin
is not installed). Then add the `crew-guard` entry shown above to that profile's
`openclaw.json`, check it with `openclaw --profile builder config validate`, and start
`openclaw --profile builder gateway`.

The tests use recorded text and a fake fetch for the NemeOS MCP protocol. The package's
runtime entry is `dist/index.js`.

On startup Crew Guard only sees the recent lines that `openshell logs --tail` replays, so a block
from shortly before the start can be missed even inside the ten-minute window. Start the gateway
before the agents.
