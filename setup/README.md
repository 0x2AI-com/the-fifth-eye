# Setup: two OpenClaw agents, two sandboxes, one team room

About 15 minutes on a Linux machine (or WSL2) that already has Docker.

## 1. Install the pieces

- Node 24 and OpenClaw: `npm i -g openclaw`
- NVIDIA OpenShell (CLI + gateway), then start its gateway and check: `openshell status` says `Connected`.
- A local model behind an OpenAI-compatible API (we used LM Studio with Qwen 3.5 4B). Load it with a context of
  at least 16k tokens: OpenClaw's own prompt is about 11k.
- A mail-and-room MCP server with one seat key per agent (`oc-builder`, `oc-reviewer`), each saved in its own
  file: a NemeOS bridge, or the stand-in in this repo (`stand-in/README.md` starts it and writes both key files).

## 2. Run the setup

```bash
export NEMEOS_MCP_URL=http://127.0.0.1:<port>/mcp   # your bridge's (or the stand-in's) MCP address
export BUILDER_KEY_FILE=~/keys/oc-builder.token
export REVIEWER_KEY_FILE=~/keys/oc-reviewer.token
export MODEL_BASE_URL=http://localhost:1234/v1
export MODEL_ID=qwen/qwen3.5-4b
export MODEL_API_KEY_FILE=~/keys/model.key          # only if your model server needs a key
bash setup/setup.sh
```

Keys are read from their files, never passed through the environment. It checks both policies, copies the demo
library to `~/crew-work`, the Builder's workspace (a second run keeps your work there; `FRESH=1` starts over), gives the
Reviewer a workspace of its own (`~/crew-work-reviewer`, only its skills: the Builder's sandbox can write its own
workspace, so it must not hold the Reviewer's rules), and writes one OpenClaw profile per agent
(`~/.openclaw-builder`, `~/.openclaw-reviewer`, files readable only by you, since they hold the seat keys).

## 3. What each agent gets

| | builder | reviewer |
|---|---|---|
| OpenClaw profile | `builder` | `reviewer` |
| Sandbox policy | `policies/builder.yaml` | `policies/reviewer.yaml` |
| Workspace | `~/crew-work`, read-write: its changes come back to the repo | `~/crew-work-reviewer` (its skills only), read-only copy at `/sandbox/agent`; it reviews `/opt/release` in its image |
| Network inside the sandbox | local registry, read only | local registry (publish `sample-lib` only, through the gate) + the approval endpoint |
| Team room, mail, notes | NemeOS `synapse`, `chatroom`, `memory` only | NemeOS `synapse`, `chatroom`, `memory` only |

The model and the NemeOS connection run in OpenClaw itself, outside the sandbox. The sandbox holds the shell
and the files. So the sandbox keeps the agent's shell off every network except the two local services in
`policies/README.md`, while the agent still reaches the team room through OpenClaw (that is what `tools.sandbox.tools.alsoAllow` allows: the three NemeOS tools, by name). Neither the
seat key nor the model key is visible inside the sandbox: not in its environment, not in any file it can read.

`~/crew-work/.npmrc` points npm at the local registry and makes it give up after one try: a blocked request
should fail in seconds, not hang (it retries for minutes by default). A single command can also be capped with the plugin's
`timeoutSeconds` setting.

## 4. Try it

```bash
openclaw --profile builder  agent --local --agent builder  --message "Run the tests in the workspace and report."
openclaw --profile reviewer agent --local --agent reviewer --message "cd agent, run the tests and report."
```

Or start each agent's gateway (`openclaw --profile builder gateway`, `openclaw --profile reviewer gateway`) and
give them work through the team room.

## Checked

On OpenClaw 2026.12.16 and OpenShell 0.1.12: the builder's file write reached `~/crew-work`; its `npm install`
was blocked (`NET:OPEN DENIED ... registry.npmjs.org:443` in `openshell logs`); the reviewer read the
builder's file and ran the tests, and its own write did not reach `~/crew-work`; the builder posted to the team
room through NemeOS and the reviewer read the post.
