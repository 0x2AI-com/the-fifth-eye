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
REG_USER=reviewer; PROVIDER_NAME="${PROVIDER_NAME:-fifth-eye-publish}"; PROVIDER_TYPE=fifth-eye-registry
APPROVE_PROVIDER="${APPROVE_PROVIDER:-fifth-eye-approve}"; APPROVE_TYPE=fifth-eye-approver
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
port_free() { ! (exec 3<>"/dev/tcp/${2:-127.0.0.1}/$1") 2>/dev/null; }   # port_free <port> [host]
wait_port() { for _ in $(seq 1 50); do (exec 3<>"/dev/tcp/${2:-127.0.0.1}/$1") 2>/dev/null && return 0; sleep 0.2; done; return 1; }

start() {
  for c in openshell openshell-gateway node npm verdaccio docker; do
    command -v "$c" >/dev/null || die "missing: $c" 2
  done
  # 0. The policies as they stand must be provably inside their boundaries (openshell-prover) before anything
  #    starts: a widened policy stops the rig instead of running. PROVE=0 skips it (and says so).
  mkdir -p "$STATE_DIR"
  if [ "${PROVE:-1}" = 0 ]; then say "policies: prover SKIPPED (PROVE=0)"
  else "$REPO/verify/prove.sh" >"$STATE_DIR/prove-at-start.txt" 2>&1 \
         || die "policies: the prover refused them (see $STATE_DIR/prove-at-start.txt); nothing started" 5
       say "policies: proved within their boundaries (openshell-prover)"; fi
  # The prover cannot see the middleware block, so check it here: both policies attach the gate, fail closed.
  "$REPO/verify/gate-attached.sh" "$REPO/policies/builder.yaml" "$REPO/policies/reviewer.yaml" >/dev/null \
    || die "policies: the digest gate is not attached fail-closed in both ($REPO/verify/gate-attached.sh); nothing started" 5

  # 1. Registry, on loopback only: sandboxes reach it as host.openshell.internal:4873, through OpenShell.
  #    sample-lib is local only (never proxied); every other package comes from npmjs through the registry.
  #    Publishing sample-lib needs a login (the Reviewer's key, below); reading needs none.
  if ! grep -qs 'publish: \$authenticated' "$STATE_DIR/verdaccio.yaml"; then
    cat >"$STATE_DIR/verdaccio.yaml" <<EOF
storage: $STATE_DIR/registry
auth: { htpasswd: { file: $STATE_DIR/htpasswd, max_users: -1 } }
uplinks: { npmjs: { url: https://registry.npmjs.org/ } }
packages:
  "sample-lib": { access: \$all, publish: \$authenticated }
  "**": { access: \$all, publish: \$all, proxy: npmjs }
listen: 127.0.0.1:$REG_PORT
log: { type: file, path: $STATE_DIR/verdaccio.log, level: info }
EOF
    alive "$STATE_DIR/verdaccio.pid" verdaccio && { kill "$(cat "$STATE_DIR/verdaccio.pid")"; for _ in $(seq 1 50); do port_free $REG_PORT && break; sleep 0.2; done; }   # reload the new rule
  fi
  # The registry user whose token the Reviewer's publishes carry. Verdaccio reads this file only at start.
  if ! grep -qs "^$REG_USER:" "$STATE_DIR/htpasswd"; then
    ( umask 077; head -c 32 /dev/urandom | base64 | tr -dc A-Za-z0-9 | head -c 32 >"$STATE_DIR/registry.pw" )
    printf '%s:{SHA}%s\n' "$REG_USER" "$(openssl dgst -binary -sha1 <"$STATE_DIR/registry.pw" | base64)" >>"$STATE_DIR/htpasswd"
    rm -f "$STATE_DIR/registry.token"
    alive "$STATE_DIR/verdaccio.pid" verdaccio && { kill "$(cat "$STATE_DIR/verdaccio.pid")"; for _ in $(seq 1 50); do port_free $REG_PORT && break; sleep 0.2; done; }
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

  # 1b. The Reviewer's publish key. The real token stays here and in OpenShell's provider store; the Reviewer's
  #     sandbox gets only a placeholder, which OpenShell swaps for the token on PUT /sample-lib to this registry.
  if [ ! -s "$STATE_DIR/registry.token" ]; then
    # node reads the password from its file and asks the registry itself: it never sits in a command line.
    node -e '
      const fs = require("fs"), [user, pwFile, port, out] = process.argv.slice(1);
      const pw = fs.readFileSync(pwFile, "utf8").trim();
      fetch(`http://127.0.0.1:${port}/-/npm/v1/tokens`, { method: "POST",
        headers: { "content-type": "application/json", authorization: "Basic " + Buffer.from(`${user}:${pw}`).toString("base64") },
        body: JSON.stringify({ password: pw, readonly: false, cidr_whitelist: [] }) })
        .then((r) => r.json()).then((j) => { if (!j.token) process.exit(1); fs.writeFileSync(out, j.token, { mode: 0o600 }); })
        .catch(() => process.exit(1));' "$REG_USER" "$STATE_DIR/registry.pw" "$REG_PORT" "$STATE_DIR/registry.token" \
      || die "registry: could not make the Reviewer's token (see $STATE_DIR/verdaccio.log)"
  fi
  openshell profile describe "$PROVIDER_TYPE" >/dev/null 2>&1 || openshell profile import -f "$REPO/policies/registry-provider.yaml" >/dev/null \
    || die "could not import policies/registry-provider.yaml"
  if openshell provider get "$PROVIDER_NAME" >/dev/null 2>&1; then
    NPM_TOKEN="$(cat "$STATE_DIR/registry.token")" openshell provider update "$PROVIDER_NAME" --credential NPM_TOKEN >/dev/null
  else
    NPM_TOKEN="$(cat "$STATE_DIR/registry.token")" openshell provider create --name "$PROVIDER_NAME" --type "$PROVIDER_TYPE" --credential NPM_TOKEN >/dev/null
  fi || die "could not store the Reviewer's key in OpenShell (provider $PROVIDER_NAME)"
  say "publish key: in OpenShell provider $PROVIDER_NAME; the Reviewer's sandbox sees only a placeholder"

  # 1c. The Reviewer's approve key, the same way: the gate accepts an approval only with it, OpenShell holds it, and
  #     the Reviewer's sandbox gets a placeholder that OpenShell swaps for the key only on curl's POST /approve.
  [ -s "$STATE_DIR/approve.key" ] || ( umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$STATE_DIR/approve.key" )
  openshell profile describe "$APPROVE_TYPE" >/dev/null 2>&1 || openshell profile import -f "$REPO/policies/approve-provider.yaml" >/dev/null \
    || die "could not import policies/approve-provider.yaml"
  if openshell provider get "$APPROVE_PROVIDER" >/dev/null 2>&1; then
    APPROVE_KEY="$(cat "$STATE_DIR/approve.key")" openshell provider update "$APPROVE_PROVIDER" --credential APPROVE_KEY >/dev/null
  else
    APPROVE_KEY="$(cat "$STATE_DIR/approve.key")" openshell provider create --name "$APPROVE_PROVIDER" --type "$APPROVE_TYPE" --credential APPROVE_KEY >/dev/null
  fi || die "could not store the Reviewer's approve key in OpenShell (provider $APPROVE_PROVIDER)"
  say "approve key: in OpenShell provider $APPROVE_PROVIDER; the Reviewer's sandbox sees only a placeholder"

  # 2. Digest gate: OpenShell middleware (gRPC) + approval endpoint, never on every interface (the approval
  # endpoint has no login). The middleware listens on GATE_ADDR, where the OpenShell gateway calls it; the approval
  # endpoint listens on loopback like the registry, because sandboxes reach both only through OpenShell's proxy.
  local addr; addr="$(gate_addr)"; [ -n "$addr" ] || die "set GATE_ADDR (no docker0 address found)"
  [ -d "$REPO/gate/node_modules" ] || (cd "$REPO/gate" && npm ci --no-audit --no-fund >/dev/null)
  if alive "$STATE_DIR/gate.pid" digest-gate.mjs; then say "gate: already running (pid $(cat "$STATE_DIR/gate.pid"))"
  else
    port_free $APPROVE_PORT && port_free $GRPC_PORT "$addr" || die "127.0.0.1:$APPROVE_PORT or $addr:$GRPC_PORT is already taken by something up.sh did not start"
    # exec: the recorded PID is the node process itself, and no wrapper shell holds our stdout.
    (cd "$REPO/gate" && exec env GATE_GRPC_BIND="$addr:$GRPC_PORT" GATE_HTTP_HOST=127.0.0.1 GATE_HTTP_PORT=$APPROVE_PORT \
      GATE_APPROVE_KEY_FILE="$STATE_DIR/approve.key" \
      nohup node digest-gate.mjs) >>"$STATE_DIR/gate.out" 2>&1 </dev/null &
    echo $! >"$STATE_DIR/gate.pid"
    wait_port $APPROVE_PORT && wait_port $GRPC_PORT "$addr" && alive "$STATE_DIR/gate.pid" digest-gate.mjs \
      || die "gate did not start (see $STATE_DIR/gate.out)"
    say "gate: middleware $addr:$GRPC_PORT, approvals 127.0.0.1:$APPROVE_PORT (pid $(cat "$STATE_DIR/gate.pid"))"
  fi

  # 3. The gateway must know the gate. It reads this at start, so a new entry needs a gateway restart.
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
  # Reachable is not wired in: 'openshell gateway info' lists the middleware the running gateway actually loaded.
  if openshell gateway info 2>/dev/null | grep -q 'fifth-eye-digest-gate (supervisor-middleware)'; then
    say "gateway: gate loaded (openshell gateway info)"
  else
    say "gateway: gate NOT loaded yet: restart the OpenShell gateway (with the gate running), then ./up.sh start again"
  fi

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
  # No decision lines yet is a normal state: grep's no-match must not fail status under pipefail (Astra P2).
  [ -s "$GATE_LOG" ] && { say "gate log (last 5 decisions):"; { grep -E ' (ACCEPT|REJECT|APPROVE) ' "$GATE_LOG" || true; } | tail -5 | sed 's/^/  /'; }
  return 0
}

stop() {
  # Wait for each process to exit before dropping its PID file, so reset never archives files a live gate or registry
  # is still writing and a restart never finds the ports busy (Astra P2, dec21). Still running after 10 s: keep the
  # PID file, say so, and fail.
  local rc=0
  for svc in "gate:digest-gate.mjs" "verdaccio:verdaccio"; do
    local name="${svc%%:*}" match="${svc#*:}" f="$STATE_DIR/${svc%%:*}.pid"
    if alive "$f" "$match"; then
      local pid; pid="$(cat "$f")"
      kill "$pid" 2>/dev/null || true
      for _ in $(seq 1 50); do alive "$f" "$match" || break; sleep 0.2; done
      if alive "$f" "$match"; then say "$name (pid $pid) still running after 10 s; not removing its PID file"; rc=1; continue; fi
      say "stopped $name (pid $pid)"
    else
      say "$name: not running"
    fi
    rm -f "$f"
  done
  return $rc
}

reset() {
  stop || die "reset: a service did not stop; nothing archived" 5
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
