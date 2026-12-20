# openclaw-crew-guard

OpenClaw agents that work as a team with other agents through a shared room and mail, each inside its own
NVIDIA OpenShell sandbox. When the sandbox blocks something, the whole team sees it in the room, and the job
carries on.

Entry for the DEV OpenClaw Challenge, Round 2. Work in progress.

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
          "mcpUrl": "http://127.0.0.1:3106/mcp",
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
