#!/usr/bin/env bash
# The Fifth Eye: bring up the release path on the OpenShell host.
#
#   ./up.sh start          local registry (Verdaccio) + digest gate; checks the gateway knows the gate
#   ./up.sh bake <tgz>     HOST step between the keys: record the Builder's tarball, bake it read-only
#                          into a Reviewer image, point the reviewer profile at that image
#   ./up.sh status         what is running
#   ./up.sh stop           stop the registry and the gate (recorded PIDs only)
#   ./up.sh reset          between rehearsals: stop, archive the gate's records, drop sample-lib from the registry
#
# Settings (environment): STATE_DIR (~/.fifth-eye), GATE_ADDR (an address the OpenShell gateway AND the
# sandboxes reach; default: this host's docker0 address), GATEWAY_TOML (~/.config/openshell/gateway.toml).
set -euo pipefail
REPO="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="${STATE_DIR:-$HOME/.fifth-eye}"
GATEWAY_TOML="${GATEWAY_TOML:-$HOME/.config/openshell/gateway.toml}"
AGENT_IMAGE="${AGENT_IMAGE:-local/fifth-eye-agent:1}"; export REVIEWER_BASE_IMAGE="${REVIEWER_BASE_IMAGE:-$AGENT_IMAGE}"
REG_PORT=4873; APPROVE_PORT=4874; GRPC_PORT=50051
export GATE_BAKED="$STATE_DIR/baked.jsonl" GATE_APPROVALS="$STATE_DIR/approvals.jsonl" GATE_LOG="$STATE_DIR/gate.log"
mkdir -p "$STATE_DIR"

say() { printf '%s\n' "$*"; }
die() { printf 'up.sh: %s\n' "$*" >&2; exit "${2:-1}"; }
gate_addr() {
  [ -n "${GATE_ADDR:-}" ] && { echo "$GATE_ADDR"; return; }
  ip -4 -o addr show docker0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1
}
# A recorded PID counts only if its command line is still the one we started (never select by name).
alive() { # alive <pidfile> <cmdline substring>
  local pid; pid="$(cat "$1" 2>/dev/null)" || return 1
  [ -r "/proc/$pid/cmdline" ] && tr '\0' ' ' <"/proc/$pid/cmdline" | grep -qF -- "$2"
}
port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
wait_port() { for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0; sleep 0.2; done; return 1; }

start() {
  for c in openshell openshell-gateway node npm verdaccio docker; do
    command -v "$c" >/dev/null || die "missing: $c" 2
  done

  # 1. Registry, on loopback only: sandboxes reach it as host.openshell.internal:4873, through OpenShell.
  #    sample-lib is local only (never proxied); every other package comes from npmjs through the registry.
  if [ ! -s "$STATE_DIR/verdaccio.yaml" ]; then
    cat >"$STATE_DIR/verdaccio.yaml" <<EOF
storage: $STATE_DIR/registry
auth: { htpasswd: { file: $STATE_DIR/htpasswd, max_users: -1 } }
uplinks: { npmjs: { url: https://registry.npmjs.org/ } }
packages:
  "sample-lib": { access: \$all, publish: \$all }
  "**": { access: \$all, publish: \$all, proxy: npmjs }
listen: 127.0.0.1:$REG_PORT
log: { type: file, path: $STATE_DIR/verdaccio.log, level: info }
EOF
  fi
  if alive "$STATE_DIR/verdaccio.pid" verdaccio; then say "registry: already running (pid $(cat "$STATE_DIR/verdaccio.pid"))"
  else
    port_free $REG_PORT || die "127.0.0.1:$REG_PORT is already taken by something up.sh did not start"
    # A fixed public URL: Verdaccio otherwise builds tarball URLs from the request's Host header, and a
    # lookalike spelling from a sandbox ('host.openshell.internal.') crashed it (uncaught 'invalid host').
    (exec env VERDACCIO_PUBLIC_URL="http://host.openshell.internal:$REG_PORT/" nohup verdaccio --config "$STATE_DIR/verdaccio.yaml") \
      >>"$STATE_DIR/verdaccio.out" 2>&1 </dev/null &
    echo $! >"$STATE_DIR/verdaccio.pid"
    wait_port $REG_PORT && alive "$STATE_DIR/verdaccio.pid" verdaccio \
      || die "registry did not start (see $STATE_DIR/verdaccio.out)"
    say "registry: 127.0.0.1:$REG_PORT (pid $(cat "$STATE_DIR/verdaccio.pid"))"
  fi

  # 2. Digest gate: OpenShell middleware (gRPC) + approval endpoint.
  [ -d "$REPO/gate/node_modules" ] || (cd "$REPO/gate" && npm ci --no-audit --no-fund >/dev/null)
  if alive "$STATE_DIR/gate.pid" digest-gate.mjs; then say "gate: already running (pid $(cat "$STATE_DIR/gate.pid"))"
  else
    port_free $APPROVE_PORT && port_free $GRPC_PORT || die "port $APPROVE_PORT or $GRPC_PORT is already taken by something up.sh did not start"
    # exec: the recorded PID is the node process itself, and no wrapper shell holds our stdout.
    (cd "$REPO/gate" && exec env GATE_GRPC_BIND="0.0.0.0:$GRPC_PORT" GATE_HTTP_PORT=$APPROVE_PORT \
      nohup node digest-gate.mjs) >>"$STATE_DIR/gate.out" 2>&1 </dev/null &
    echo $! >"$STATE_DIR/gate.pid"
    wait_port $APPROVE_PORT && wait_port $GRPC_PORT && alive "$STATE_DIR/gate.pid" digest-gate.mjs \
      || die "gate did not start (see $STATE_DIR/gate.out)"
    say "gate: middleware :$GRPC_PORT, approvals :$APPROVE_PORT (pid $(cat "$STATE_DIR/gate.pid"))"
  fi

  # 3. The gateway must know the gate. It reads this at start, so a new entry needs a gateway restart.
  local addr; addr="$(gate_addr)"; [ -n "$addr" ] || die "set GATE_ADDR (no docker0 address found)"
  if grep -q 'name = "fifth-eye-digest-gate"' "$GATEWAY_TOML" 2>/dev/null; then
    say "gateway: knows the gate ($GATEWAY_TOML)"
  else
    cat >>"$GATEWAY_TOML" <<EOF

[[openshell.supervisor.middleware]]
name = "fifth-eye-digest-gate"
grpc_endpoint = "http://$addr:$GRPC_PORT"
allow_insecure_transport = true
max_payload_bytes = 4194304
timeout = "2s"
EOF
    say "gateway: gate added to $GATEWAY_TOML. RESTART the OpenShell gateway now; it loads middleware only at start."
  fi
  openshell status >/dev/null 2>&1 && say "gateway: reachable" || say "gateway: NOT reachable (openshell status)"

  # 4. The agents' sandbox image: Node for npm, python3 because OpenClaw's file-write tool runs python3 inside
  #    the sandbox (without it every edit fails with 'python3: not found'), curl for the Reviewer's approval.
  if docker image inspect "$AGENT_IMAGE" >/dev/null 2>&1; then say "agent image: $AGENT_IMAGE (present)"
  else
    printf 'FROM docker.io/library/node:24-bookworm-slim\nRUN apt-get update -qq && apt-get install -y -qq --no-install-recommends python3 curl ca-certificates >/dev/null && rm -rf /var/lib/apt/lists/*\n' \
      | docker build -q -t "$AGENT_IMAGE" - >/dev/null || die "could not build $AGENT_IMAGE"
    say "agent image: built $AGENT_IMAGE"
  fi

  # 5. The policies must parse.
  for p in builder reviewer; do openshell policy lint "$REPO/policies/$p.yaml" >/dev/null || die "policy $p.yaml does not lint"; done
  say "policies: builder.yaml, reviewer.yaml lint clean"
  say "up: OK. Next: setup/setup.sh (agents), then after the Builder packs: ./up.sh bake <tgz>"
}

bake() {
  local tgz="${1:?usage: up.sh bake <builder .tgz>}" out image
  out="$("$REPO/gate/bake-reviewer.sh" "$tgz")" || die "bake failed"
  say "$out"
  image="$(head -1 <<<"$out")"
  if command -v openclaw >/dev/null && openclaw --profile reviewer config get agents >/dev/null 2>&1; then
    openclaw --profile reviewer config set plugins.entries.openshell.config.from "$image" >/dev/null
    # OpenClaw reuses a sandbox by name; recreate drops every runtime of this profile (it serves only the
    # Reviewer) so the next turn starts from the new image.
    openclaw --profile reviewer sandbox recreate --all --force >/dev/null 2>&1 \
      && say "reviewer profile: sandbox image -> $image; old reviewer sandbox removed" \
      || say "reviewer profile: sandbox image -> $image; run 'openclaw --profile reviewer sandbox recreate --all --force' with its gateway stopped"
    say "  restart the reviewer's OpenClaw gateway so it reads the new image"
  else
    say "reviewer profile not found: create the Reviewer's sandbox from $image with policies/reviewer.yaml"
  fi
}

status() {
  alive "$STATE_DIR/verdaccio.pid" verdaccio && say "registry: running (pid $(cat "$STATE_DIR/verdaccio.pid"))" || say "registry: stopped"
  alive "$STATE_DIR/gate.pid" digest-gate.mjs && say "gate: running (pid $(cat "$STATE_DIR/gate.pid"))" || say "gate: stopped"
  [ -s "$GATE_BAKED" ] && say "baked: $(wc -l <"$GATE_BAKED") tarball(s), last: $(tail -1 "$GATE_BAKED")"
  [ -s "$GATE_LOG" ] && { say "gate log (last 5 decisions):"; grep -E ' (ACCEPT|REJECT|APPROVE) ' "$GATE_LOG" | tail -5 | sed 's/^/  /'; }
  return 0
}

stop() {
  for svc in "gate:digest-gate.mjs" "verdaccio:verdaccio"; do
    local f="$STATE_DIR/${svc%%:*}.pid"
    if alive "$f" "${svc#*:}"; then kill "$(cat "$f")" && say "stopped ${svc%%:*} (pid $(cat "$f"))"; else say "${svc%%:*}: not running"; fi
    rm -f "$f"
  done
}

reset() {
  stop
  local arch="$STATE_DIR/archive/$(date -u +%Y%m%dT%H%M%SZ)"; mkdir -p "$arch"
  for f in baked.jsonl approvals.jsonl approvals.used.jsonl gate.log; do [ -e "$STATE_DIR/$f" ] && mv "$STATE_DIR/$f" "$arch/"; done
  [ -d "$STATE_DIR/registry/sample-lib" ] && mv "$STATE_DIR/registry/sample-lib" "$arch/registry-sample-lib"
  say "reset: gate records and the registry's sample-lib moved to $arch; ./up.sh start to begin again"
}

case "${1:-start}" in
  start) start ;;
  bake) shift; bake "$@" ;;
  status) status ;;
  stop) stop ;;
  reset) reset ;;
  *) die "usage: up.sh start|bake <tgz>|status|stop|reset" 4 ;;
esac
