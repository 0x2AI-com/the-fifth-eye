#!/usr/bin/env bash
# Turn on Crew Guard for the Builder, after its sandbox exists.
#
# Crew Guard watches one OpenShell sandbox by name (oc- plus a hash), and that name exists only after the
# Builder's first sandboxed turn. So: run setup/setup.sh, give the Builder its first turn, then run this.
# It writes the crew-guard entry into the builder profile, checks the config, and says to restart the gateway.
#
# Usage: setup/crew-guard.sh [<sandbox-name>]
#   With no name: uses the only oc-* sandbox that `openclaw --profile builder sandbox list` shows; refuses if
#   there are several (name the Builder's yourself then).
#   The source's "agent" is only the label in the room line (the plugin matches denials by sandbox name).
# Env:
#   NEMEOS_MCP_URL         required, same as setup.sh
#   CREW_GUARD_ROOM        required: the NemeOS room the agents share
#   CREW_GUARD_TOKEN_FILE  optional: a seat key file for the posts (the plugin's tokenFile)
#   BUILDER_SEAT           optional, default oc-builder: the label in the room line; must be the Builder's seat
#                          name, because the Reviewer mails the name it reads in a BLOCKED line
set -euo pipefail

: "${NEMEOS_MCP_URL:?set NEMEOS_MCP_URL, e.g. http://127.0.0.1:<port>/mcp}"
: "${CREW_GUARD_ROOM:?set CREW_GUARD_ROOM to the NemeOS room the agents share}"
BUILDER_SEAT="${BUILDER_SEAT:-oc-builder}"
PROFILE_JSON="$HOME/.openclaw-builder/openclaw.json"
[ -s "$PROFILE_JSON" ] || { echo "no builder profile at $PROFILE_JSON: run setup/setup.sh first" >&2; exit 2; }

SANDBOX="${1:-}"
if [ -z "$SANDBOX" ]; then
  # The builder profile's own list: openshell's list also holds the Reviewer's sandbox and any leftovers.
  mapfile -t found < <(timeout 60 openclaw --profile builder sandbox list </dev/null 2>/dev/null \
    | grep -oE '\boc-[A-Za-z0-9][A-Za-z0-9_.-]{0,63}' | sort -u || true)
  n="${#found[@]}"
  if [ "$n" -eq 0 ]; then
    echo "no oc-* sandbox yet: give the Builder its first turn, then run this again" >&2; exit 3
  elif [ "$n" -gt 1 ]; then
    echo "several oc-* sandboxes: ${found[*]}. Pass the Builder's name as the argument" >&2; exit 4
  fi
  SANDBOX="${found[0]}"
fi
[[ "$SANDBOX" =~ ^oc-[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$ ]] || { echo "not a sandbox name: $SANDBOX" >&2; exit 5; }
if [ -n "${CREW_GUARD_TOKEN_FILE:-}" ]; then
  [ -s "$CREW_GUARD_TOKEN_FILE" ] || { echo "missing or empty token file: $CREW_GUARD_TOKEN_FILE" >&2; exit 6; }
  # Store an absolute path: the plugin reads it later from the gateway's working directory, not this one (Astra P2, dec21).
  CREW_GUARD_TOKEN_FILE="$(cd "$(dirname -- "$CREW_GUARD_TOKEN_FILE")" && pwd -P)/$(basename -- "$CREW_GUARD_TOKEN_FILE")"
fi

SANDBOX="$SANDBOX" SEAT="$BUILDER_SEAT" MCP="$NEMEOS_MCP_URL" ROOM="$CREW_GUARD_ROOM" TOKEN_FILE="${CREW_GUARD_TOKEN_FILE:-}" \
node -e '
  const fs = require("fs");
  const e = process.env;
  const file = process.argv[1];
  const cfg = JSON.parse(fs.readFileSync(file, "utf8"));
  cfg.plugins = cfg.plugins || {};
  cfg.plugins.entries = cfg.plugins.entries || {};
  const config = { mcpUrl: e.MCP, room: e.ROOM, sources: [{ agent: e.SEAT, sandbox: e.SANDBOX }] };
  if (e.TOKEN_FILE) config.tokenFile = e.TOKEN_FILE;
  cfg.plugins.entries["crew-guard"] = { enabled: true, config };
  fs.writeFileSync(file, JSON.stringify(cfg, null, 2) + "\n", { mode: 0o600 });
' "$PROFILE_JSON"
chmod 600 "$PROFILE_JSON"

timeout 120 openclaw --profile builder config validate </dev/null
echo "crew-guard on for $SANDBOX (label $BUILDER_SEAT, room $CREW_GUARD_ROOM)."
echo "Restart the builder gateway so it loads: openclaw --profile builder gateway"
