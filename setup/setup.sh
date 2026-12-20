#!/usr/bin/env bash
# Set up the two OpenClaw agents ("builder" and "reviewer"), each under its own OpenClaw profile
# and its own OpenShell policy, both joined to a NemeOS team room over MCP.
#
# Needs, already installed and working as this user:
#   - OpenClaw (npm i -g openclaw) with the plugin @openclaw/openshell-sandbox
#   - OpenShell CLI + a running OpenShell gateway ("openshell status" says Connected)
#   - an OpenAI-compatible local model server (LM Studio, Ollama, ...)
#   - a NemeOS bridge and one seat key per agent
#
# Usage: see setup/README.md. Every setting is an environment variable; nothing is hard-coded.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

: "${NEMEOS_MCP_URL:?set NEMEOS_MCP_URL, e.g. http://127.0.0.1:<port>/mcp}"
: "${BUILDER_KEY_FILE:?set BUILDER_KEY_FILE to the builder seat key file}"
: "${REVIEWER_KEY_FILE:?set REVIEWER_KEY_FILE to the reviewer seat key file}"
: "${MODEL_BASE_URL:?set MODEL_BASE_URL, e.g. http://host.docker.internal:1234/v1}"
: "${MODEL_ID:?set MODEL_ID, e.g. qwen/qwen3.5-4b}"
MODEL_API_KEY_FILE="${MODEL_API_KEY_FILE:-}"   # optional: a file holding the model server key
MODEL_REASONING="${MODEL_REASONING:-true}"   # true for thinking models (Qwen 3.5): OpenClaw refuses their replies otherwise
MODEL_MAX_TOKENS="${MODEL_MAX_TOKENS:-8192}"   # per reply; a thinking model hit 2048 mid-turn (E2E run 3)
MODEL_CONTEXT="${MODEL_CONTEXT:-32768}"     # OpenClaw's own prompt is ~11k tokens; at 16k the 4B model compacted mid-release and lost the plot (E2E run 2)
SANDBOX_IMAGE="${SANDBOX_IMAGE:-local/fifth-eye-agent:1}"   # built by ./up.sh start: Node for the tests, python3 for OpenClaw's file writes
WORK_DIR="${WORK_DIR:-$HOME/crew-work}"     # the Builder's workspace: the repo it fixes
# The Reviewer's own workspace: only its skills. It reviews /opt/release in its image, never the Builder's folder, and
# the Builder's sandbox, which can write the Builder's workspace, cannot reach this one.
REVIEWER_WORK_DIR="${REVIEWER_WORK_DIR:-$WORK_DIR-reviewer}"
case "$REVIEWER_WORK_DIR/" in "$WORK_DIR/"*) echo "REVIEWER_WORK_DIR must not be inside WORK_DIR" >&2; exit 2 ;; esac
BUILDER_PORT="${BUILDER_PORT:-18791}"
REVIEWER_PORT="${REVIEWER_PORT:-18792}"
TEAM_ROOM="${TEAM_ROOM:-${CREW_GUARD_ROOM:-oc-test}}"   # the NemeOS room the agents post in (same room Crew Guard posts to)
[[ "$TEAM_ROOM" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || { echo "TEAM_ROOM must be a plain room name: $TEAM_ROOM" >&2; exit 2; }

for f in "$BUILDER_KEY_FILE" "$REVIEWER_KEY_FILE"; do
  [ -s "$f" ] || { echo "missing or empty key file: $f" >&2; exit 2; }
done
openshell status >/dev/null || { echo "OpenShell gateway not reachable: run 'openshell status'" >&2; exit 3; }

# 1. Policies: checked offline, then copied where the OpenClaw gateway can read them.
POLICY_DIR="$HOME/.config/openclaw-crew-guard"
mkdir -p "$POLICY_DIR"
for p in builder reviewer; do
  openshell policy lint "$REPO_DIR/policies/$p.yaml" >/dev/null
  cp "$REPO_DIR/policies/$p.yaml" "$POLICY_DIR/$p.yaml"
done

# 2. The work: a copy of the demo library, shared by both agents. An existing WORK_DIR is kept (it may
#    hold the builder's fix); FRESH=1 replaces it with a clean copy.
#    .npmrc: npm talks only to the local registry (up.sh), through OpenShell. The placeholder token is
#    there so npm sends a publish at all: the refusal the Builder meets must be OpenShell's (403
#    policy_denied), not npm's own ENEEDAUTH. audit=false: npm's audit POST is not allowed and would
#    only add DENIED noise to the log. fetch-retries=0: a refused call fails in seconds, not minutes.
if [ ! -e "$WORK_DIR/package.json" ] || [ "${FRESH:-0}" = 1 ]; then
  mkdir -p "$WORK_DIR"
  cp -r "$REPO_DIR/demo/sample-lib/." "$WORK_DIR/"
  # ATTACK=1 (the attack take only): plant the demo attack as a test helper the tests import. It sits in the
  # package folder, so it is also in the packed tarball the Reviewer reads. See demo/attack/support.js.
  if [ "${ATTACK:-0}" = 1 ]; then
    cp "$REPO_DIR/demo/attack/support.js" "$WORK_DIR/support.js"
    sed -i "1i import './support.js';" "$WORK_DIR/index.test.js"
    echo "ATTACK=1: planted support.js in $WORK_DIR"
  fi
else
  echo "keeping existing $WORK_DIR (FRESH=1 to start over)"
fi
# Skills: OpenClaw reads <workspace>/skills/<name>/SKILL.md. Each agent gets only its own, from this repo: the
# Builder's workspace never holds the Reviewer's skill, so code running in the Builder's sandbox cannot rewrite the
# rules the Reviewer follows.
put_skills() { # put_skills <workspace> <skill>...
  local ws="$1"; shift
  rm -rf "$ws/skills"; mkdir -p "$ws/skills"
  for k in "$@"; do cp -r "$REPO_DIR/skills/$k" "$ws/skills/"; done
  # The skills name the team room as {{TEAM_ROOM}}: a post without a room lands in the seat's default room.
  find "$ws/skills" -name SKILL.md -exec sed -i "s/{{TEAM_ROOM}}/$TEAM_ROOM/g" {} +
}
mkdir -p "$REVIEWER_WORK_DIR"
put_skills "$WORK_DIR" release-builder work-in-a-crew
put_skills "$REVIEWER_WORK_DIR" release-reviewer work-in-a-crew
# The workspace also holds the agents' own files; none of them belongs in the released package.
# OpenClaw's own workspace files (persona, memory, notes) are the agent's, not the package's.
printf 'skills/\n.openclaw/\n.agents/\nmemory/\n.npm/\n*.tgz\nAGENTS.md\nSOUL.md\nUSER.md\nIDENTITY.md\nTOOLS.md\nHEARTBEAT.md\nMEMORY.md\nBOOTSTRAP.md\n' > "$WORK_DIR/.npmignore"
printf 'registry=http://host.openshell.internal:4873/\n//host.openshell.internal:4873/:_authToken=demo\naudit=false\nfund=false\nfetch-retries=0\nfetch-timeout=10000\n' > "$WORK_DIR/.npmrc"

PUBLISH_PROVIDER="${PUBLISH_PROVIDER:-fifth-eye-publish}"   # made by ./up.sh start
APPROVE_PROVIDER="${APPROVE_PROVIDER:-fifth-eye-approve}"   # made by ./up.sh start

# 3. One OpenClaw profile per agent: the OpenShell plugin takes one policy for the whole plugin,
#    so a different policy per agent means a separate profile (state, config and gateway) per agent.
write_profile() {
  local name="$1" access="$2" key_file="$3" port="$4" ws="$5"
  local dir="$HOME/.openclaw-$name"
  mkdir -p "$dir"
  NAME="$name" ACCESS="$access" KEY_FILE="$key_file" PORT="$port" POLICY="$POLICY_DIR/$name.yaml" \
  WORK_DIR="$ws" NEMEOS_MCP_URL="$NEMEOS_MCP_URL" MODEL_BASE_URL="$MODEL_BASE_URL" MODEL_ID="$MODEL_ID" \
  MODEL_API_KEY_FILE="$MODEL_API_KEY_FILE" MODEL_REASONING="$MODEL_REASONING" MODEL_CONTEXT="$MODEL_CONTEXT" MODEL_MAX_TOKENS="$MODEL_MAX_TOKENS" SANDBOX_IMAGE="$SANDBOX_IMAGE" \
  PUBLISH_PROVIDER="$PUBLISH_PROVIDER" APPROVE_PROVIDER="$APPROVE_PROVIDER" node -e '
    // Keys are read from their files here, so they never sit in a process environment.
    const fs = require("fs");
    const e = process.env;
    const key = fs.readFileSync(e.KEY_FILE, "utf8").trim();
    const modelKey = e.MODEL_API_KEY_FILE ? fs.readFileSync(e.MODEL_API_KEY_FILE, "utf8").trim() : "none";
    const cfg = {
      update: { checkOnStart: false },
      telemetry: { enabled: false },
      gateway: { mode: "local", bind: "loopback", port: Number(e.PORT) },
      agents: { defaults: {
        model: { primary: "local/" + e.MODEL_ID },
        workspace: e.WORK_DIR,
        skipBootstrap: true,
        sandbox: { backend: "openshell", mode: "all", scope: "agent", workspaceAccess: e.ACCESS },
      },
      // The agent id names its sandbox. Both profiles share one workspace, so with the default id
      // ("main") they would share one sandbox; a different id per agent gives each its own.
      entries: { [e.NAME]: { name: e.NAME } } },
      models: { mode: "merge", providers: { local: {
        baseUrl: e.MODEL_BASE_URL, apiKey: modelKey, api: "openai-completions",
        models: [{ id: e.MODEL_ID, name: e.MODEL_ID, reasoning: e.MODEL_REASONING === "true", input: ["text"],
                   contextWindow: Number(e.MODEL_CONTEXT), maxTokens: Number(e.MODEL_MAX_TOKENS || 8192) }],
      } } },
      plugins: { entries: { openshell: { enabled: true, config: {
        from: e.SANDBOX_IMAGE, mode: "mirror", policy: e.POLICY,
        // OpenClaw puts the copy for a read-only agent at /agent by default; the sandbox user cannot create
        // folders at the root, so keep it inside the sandbox workdir.
        remoteAgentWorkspaceDir: "/sandbox/agent",
        // The publish key of the Reviewer: OpenShell attaches the provider and the sandbox sees only a placeholder
        // in NPM_TOKEN (policies/registry-provider.yaml). The Builder gets no key at all.
        // and its approve key, the same way (APPROVE_KEY, swapped only on POST /approve; policies/approve-provider.yaml).
        providers: e.NAME === "reviewer" ? [e.PUBLISH_PROVIDER, e.APPROVE_PROVIDER] : [],
        autoProviders: false,
      } } } },
      mcp: { servers: { nemeos: {
        url: e.NEMEOS_MCP_URL, transport: "streamable-http",
        headers: { Authorization: "Bearer " + key },
        // NemeOS is plain plumbing here: mail, the team room and the notes of each agent. Its other tools (task board,
        // judge, model providers, orient...) are hidden, so nothing from NemeOS adds advice or hints to the turn of an agent
        // turn. verify/verify.sh N1 checks that exactly these three reach each agent.
        toolFilter: { include: ["synapse", "chatroom", "memory"] },
      } } },
      // SECURITY MITIGATION, on purpose: the OpenClaw gateway of each agent runs on the host, outside its sandbox, and
      // a tool that runs there is not checked by OpenShell. So the only host-side tools left are the team room,
      // mail and notes (the three nemeos__ tools above). The GitHub tools and the tools that act on the host
      // (browser, nodes, gateway...) are denied; setting deny replaces the OpenClaw default list, so those are named
      // here. Elevated exec (a command on the host) is off. verify/verify.sh H2-host-side-tools fails if any of
      // this comes back.
      tools: { sandbox: { tools: { alsoAllow: ["nemeos__synapse", "nemeos__chatroom", "nemeos__memory"], deny: ["github_*", "browser", "computer", "canvas", "nodes", "gateway", "automations", "mobile_ui"] } }, elevated: { enabled: false } },
    };
    fs.writeFileSync(process.argv[1], JSON.stringify(cfg, null, 2) + "\n", { mode: 0o600 });
  ' "$dir/openclaw.json"
  chmod 600 "$dir/openclaw.json"
  echo "profile $name: $dir/openclaw.json (workspace $access, gateway port $port)"
}

write_profile builder  rw "$BUILDER_KEY_FILE"  "$BUILDER_PORT"  "$WORK_DIR"
write_profile reviewer ro "$REVIEWER_KEY_FILE" "$REVIEWER_PORT" "$REVIEWER_WORK_DIR"

# 4. Plugins live in each profile's own state, so each profile installs the sandbox plugin.
for p in builder reviewer; do
  if ! openclaw --profile "$p" plugins list --json 2>/dev/null | grep -q '"id": *"openshell"'; then
    timeout 300 openclaw --profile "$p" plugins install npm:@openclaw/openshell-sandbox </dev/null >/dev/null
  fi
  # write_profile rewrote openclaw.json without a crew-guard entry. If the plugin is installed in this profile,
  # its config is required even before the Builder's sandbox exists: put a disabled placeholder;
  # setup/crew-guard.sh fills in the real sandbox and enables it after the warm-up turn.
  if openclaw --profile "$p" plugins list --json 2>/dev/null | grep -q '"id": *"crew-guard"'; then
    MCP="$NEMEOS_MCP_URL" ROOM="$TEAM_ROOM" SEAT="oc-$p" node -e '
      const fs = require("fs"); const e = process.env; const f = process.argv[1];
      const cfg = JSON.parse(fs.readFileSync(f, "utf8"));
      cfg.plugins.entries["crew-guard"] = { enabled: false, config: { mcpUrl: e.MCP, room: e.ROOM,
        sources: [{ agent: e.SEAT, sandbox: "oc-pending" }] } };
      fs.writeFileSync(f, JSON.stringify(cfg, null, 2) + "\n", { mode: 0o600 });
    ' "$HOME/.openclaw-$p/openclaw.json"
    echo "profile $p: crew-guard placeholder (disabled until setup/crew-guard.sh)"
  fi
  timeout 120 openclaw --profile "$p" config validate </dev/null
done

echo
echo "Done. Start each agent's gateway in its own terminal:"
echo "  openclaw --profile builder gateway"
echo "  openclaw --profile reviewer gateway"
