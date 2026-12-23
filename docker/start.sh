#!/usr/bin/env bash
set -euo pipefail
exec 2>&1
cd "$(dirname "$0")/.."

export STATE_DIR="$HOME/.fifth-eye"
export GATEWAY_TOML="$HOME/.config/openshell/gateway.toml"
export GATE_BAKED="$STATE_DIR/baked.jsonl"
export GATE_APPROVALS="$STATE_DIR/approvals.jsonl"
export GATE_LOG="$STATE_DIR/gate.log"
export NO_COLOR=1
mkdir -p "$STATE_DIR" "$(dirname "$GATEWAY_TOML")"
unset DOCKER_CONTEXT
export DOCKER_HOST=unix:///var/run/docker.sock

dockerd_pid= gate_pid= gateway_pid=
cleanup() {
  local pid
  for pid in "$gateway_pid" "$gate_pid" "$dockerd_pid"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_ready() {
  local service="$1" pid="$2" attempt
  shift 2
  for ((attempt=0; attempt<90; attempt++)); do
    kill -0 "$pid" 2>/dev/null || break
    if "$@" >"$STATE_DIR/$service.ready.out" 2>&1; then return 0; fi
    sleep 1
  done
  echo "$service failed to become ready"
  tail -n 80 "$STATE_DIR/$service.out"
  if [ -s "$STATE_DIR/$service.ready.out" ]; then cat "$STATE_DIR/$service.ready.out"; fi
  return 1
}

# VFS works on container filesystems that cannot host a nested overlay mount.
echo "Starting inner Docker"
dockerd --host "$DOCKER_HOST" --storage-driver=vfs --exec-opt native.cgroupdriver=cgroupfs \
  >"$STATE_DIR/dockerd.out" 2>&1 &
dockerd_pid=$!
echo "$dockerd_pid" >"$STATE_DIR/dockerd.pid"
wait_ready dockerd "$dockerd_pid" timeout 5 docker info

GATE_ADDR="$(ip -4 -o addr show docker0 | awk '{print $4}' | cut -d/ -f1 | head -1)"
: "${GATE_ADDR:?no IPv4 address on the inner docker0 bridge}"
export GATE_ADDR
cat >"$GATEWAY_TOML" <<EOF
[openshell]
version = 2

[openshell.gateway]
compute_driver = "docker"
bind_address = "127.0.0.1:17670"

[[openshell.supervisor.middleware]]
name = "fifth-eye-digest-gate"
grpc_endpoint = "http://$GATE_ADDR:50051"
allow_insecure_transport = true
max_payload_bytes = 4194304
timeout = "2s"
EOF

# The gate reads the key once at startup. up.sh reuses this file for the provider.
[ -s "$STATE_DIR/approve.key" ] || (
  umask 077
  head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$STATE_DIR/approve.key"
)
echo "Starting digest gate"
(cd gate && exec env GATE_GRPC_BIND="$GATE_ADDR:50051" GATE_HTTP_HOST=127.0.0.1 GATE_HTTP_PORT=4874 \
  GATE_APPROVE_KEY_FILE="$STATE_DIR/approve.key" nohup node digest-gate.mjs) \
  >>"$STATE_DIR/gate.out" 2>&1 </dev/null &
gate_pid=$!
echo "$gate_pid" >"$STATE_DIR/gate.pid"
gate_ready() {
  (exec 3<>/dev/tcp/127.0.0.1/4874) && (exec 3<>"/dev/tcp/$GATE_ADDR/50051")
}
wait_ready gate "$gate_pid" gate_ready

export OPENSHELL_LOCAL_TLS_DIR="$HOME/.local/state/openshell/tls"
openshell-gateway generate-certs --output-dir "$OPENSHELL_LOCAL_TLS_DIR" --server-san host.openshell.internal
if [ ! -s "$HOME/.config/openshell/gateways/openshell/metadata.json" ]; then
  timeout 30 openshell gateway add https://127.0.0.1:17670 --local --name openshell
fi

echo "Starting OpenShell gateway"
openshell-gateway --config "$GATEWAY_TOML" >"$STATE_DIR/gateway.out" 2>&1 &
gateway_pid=$!
echo "$gateway_pid" >"$STATE_DIR/gateway.pid"
gateway_ready() {
  local status
  status="$(timeout 5 openshell status 2>&1)" || { echo "$status"; return 1; }
  echo "$status"
  grep -qw Connected <<<"$status"
}
wait_ready gateway "$gateway_pid" gateway_ready
cat "$STATE_DIR/gateway.ready.out"

if ! ./up.sh start | tee "$STATE_DIR/up.out"; then
  for log in prove-at-start.txt verdaccio.out gateway.out gate.out; do
    if [ -s "$STATE_DIR/$log" ]; then tail -n 40 "$STATE_DIR/$log"; fi
  done
  exit 1
fi
grep -q '^gateway: gate loaded' "$STATE_DIR/up.out" || exit 1

previous_gate_lines=0
if [ -f "$GATE_LOG" ]; then previous_gate_lines="$(wc -l <"$GATE_LOG")"; fi
verify_status=0
verify/verify.sh "$@" || verify_status=$?
if [ -f "$GATE_LOG" ]; then
  awk -v previous="$previous_gate_lines" 'NR > previous && / RELEASED sample-lib 0\.0\.0-verify\./' "$GATE_LOG"
fi
exit "$verify_status"
