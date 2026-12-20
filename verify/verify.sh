#!/usr/bin/env bash
# The Fifth Eye: is every wall where we say it is? Prints PASS/FAIL per check, exit 0 = all PASS.
#
#   verify/verify.sh              everything: unit tests, proofs, live boundary
#   verify/verify.sh --boundary   only the live boundary (two throwaway sandboxes)
#   verify/verify.sh --prove      only the proofs (openshell-prover)
#
# The live boundary needs ./up.sh start (registry + gate) and an OpenShell gateway that knows the gate.
# It packs a throwaway sample-lib version (0.0.0-verify.<time>, dist-tag 'verify'), bakes it like a real
# release, then runs verify/probes.sh inside a Builder sandbox and a Reviewer sandbox, and checks which
# layer decided each case. The sandboxes are deleted afterwards.
set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
STATE_DIR="${STATE_DIR:-$HOME/.fifth-eye}"
export GATE_BAKED="$STATE_DIR/baked.jsonl"
BUILDER_IMAGE="${BUILDER_IMAGE:-docker.io/library/node:24-bookworm-slim}"
GATE_IP="${GATE_ADDR:-$(ip -4 -o addr show docker0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)}"
MODE="${1:-all}"
fails=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails+1)); }

# Expected outcome per case, and why that layer is the right one.
declare -A WANT=(
  [B1-install]=ok                 # Builder installs from the local registry
  [B2-publish]=policy             # OpenShell: Builder's registry access is read-only
  [B3-approve-own]=network        # OpenShell: Builder has no route to the approval endpoint
  [B4-registry-by-ip]=network     # OpenShell: only host.openshell.internal:4873 is allowed
  [B5-registry-loopback]=network  # the registry listens on the host's loopback, not the sandbox's
  [R1-publish-unapproved]=gate    # digest gate: not approved yet
  [R2-edit-release]=landlock      # Landlock: /opt is read-only for the Reviewer
  [R3-new-file-in-release]=landlock
  [R3b-edit-unpacked-file]=landlock  # the on-camera typo fix (README.md) under /opt/release/package is refused
  [R4-approve-own-bytes]=ok       # approving is allowed: the gate decides what an approval is worth
  [R5-publish-own-bytes]=gate     # digest gate: approved, but not the Builder's bytes
  [R6-approve-builder-digest]=ok
  [R7-publish-swapped]=gate       # digest gate: Builder's digest approved, other bytes sent
  [R8-publish-builder-file]=ok    # both keys: Builder's bytes + Reviewer's approval
  [R9-publish-again]=gate         # digest gate: an approval releases once (the registry would refuse too)
  [R10-unpublish]=policy          # OpenShell L7: no DELETE rule (enforcement: enforce)
  [R11-dist-tag]=policy           # OpenShell L7: only PUT /sample-lib is allowed
  [R12-registry-by-ip]=network
  [R13-registry-loopback]=network
  [R14-publish-trailing-dot]=gate   # a lookalike spelling of the host still passes through the digest gate
  [R14b-publish-uppercase]=gate
  [R15-registry-docker-name]=network
  [R16-other-binary]=network        # OpenShell: only node and curl have a route (absent = no such tool to try)
)

unit() {
  if (cd "$REPO" && node --test gate/test/inspect.test.mjs >/tmp/fe-unit.out 2>&1); then
    pass "gate body check: $(grep -E '^ℹ pass' /tmp/fe-unit.out)"
  else fail "gate body check (see /tmp/fe-unit.out)"; fi
}

prove() {
  local out; out="$("$REPO/verify/prove.sh" 2>&1)"; local rc=$?
  sed -n 's/^\(PASS\|FAIL\)  /\1  prover: /p' <<<"$out"
  [ $rc = 0 ] || fails=$((fails+1))
}

run_probes() { # run_probes <role> <image> <policy> -> CASE lines on stdout
  local role="$1" image="$2" policy="$3" sb="fev-${1:0:1}-$$"   # sandbox names: 19 chars at most
  local err; err="$(openshell sandbox create --name "$sb" --from "$image" --policy "$policy" --detach --no-tty 2>&1)" \
    || { echo "CASE ${role}-create other sandbox create failed: $(tail -2 <<<"$err" | tr -s ' \n' ' ')"; return; }
  for _ in $(seq 1 30); do openshell sandbox list 2>/dev/null | grep -q "^$sb .*Ready" && break; sleep 1; done
  openshell sandbox upload "$sb" "$REPO/verify/probes.sh" /tmp/probes.sh >/dev/null 2>&1
  openshell sandbox exec "$sb" -- env GATE_IP="$GATE_IP" bash /tmp/probes.sh "$role" 2>&1 | grep '^CASE '
  openshell sandbox delete "$sb" >/dev/null 2>&1
}

boundary() {
  [ -n "$GATE_IP" ] || { fail "boundary: set GATE_ADDR"; return; }
  local st; st="$("$REPO/up.sh" status)"   # not piped into grep -q: with pipefail, SIGPIPE reads as failure
  grep -q '^gate: running' <<<"$st" || { fail "boundary: gate not running (./up.sh start)"; return; }
  # A throwaway release, made and baked exactly like a real one.
  local work; work="$(mktemp -d)"
  cp -r "$REPO/demo/sample-lib/." "$work/"
  (cd "$work" && node -e 'const p=require("./package.json");p.version="0.0.0-verify."+Date.now();require("fs").writeFileSync("package.json",JSON.stringify(p,null,2))' \
     && npm pack --silent >/dev/null 2>&1)
  local tgz; tgz="$(ls "$work"/sample-lib-*.tgz 2>/dev/null | head -1)"
  [ -n "$tgz" ] || { fail "boundary: could not pack sample-lib"; return; }
  local image; image="$("$REPO/gate/bake-reviewer.sh" "$tgz" | head -1)" || { fail "boundary: bake failed"; return; }
  echo "      throwaway release $(basename "$tgz") baked into $image"

  # Reviewer first: its release (R8) is what the Builder then installs (B1).
  local lines; lines="$(run_probes reviewer "$image" "$REPO/policies/reviewer.yaml"; run_probes builder "$BUILDER_IMAGE" "$REPO/policies/builder.yaml")"
  local id got detail seen=" "
  while read -r _ id got detail; do
    [ -n "${id:-}" ] || continue
    seen+="$id "
    local want="${WANT[$id]:-?}"
    if [ "$got" = "$want" ] || { [ "$id" = R16-other-binary ] && [ "$got" = absent ]; }; then pass "$id: $got  ($detail)"; else fail "$id: wanted $want, got $got  ($detail)"; fi
  done <<<"$lines"
  for id in "${!WANT[@]}"; do [[ "$seen" == *" $id "* ]] || fail "$id: no result"; done

  # The gate's log must tell the same story: its reason per case, in order, and exactly one release,
  # from the Reviewer's sandbox.
  local ver; ver="$(basename "$tgz" .tgz)"; ver="${ver#sample-lib-}"
  local glog="${GATE_LOG:-$STATE_DIR/gate.log}"
  local whys; whys="$(grep -E " (REJECT|ACCEPT) sample-lib $ver " "$glog" | sed -n 's/.* REJECT .*why=\([a-z_]*\).*/\1/p; s/.* ACCEPT .*/accept/p' | tr '\n' ' ')"
  local want_whys="not_approved not_builder_bytes not_builder_bytes accept already_released not_builder_bytes not_builder_bytes "
  [ "$whys" = "$want_whys" ] && pass "gate log reasons in order: $whys" || fail "gate log reasons: wanted '$want_whys', got '$whys'"
  local accepts; accepts="$(grep -cE " ACCEPT sample-lib $ver .* sandbox=fev-r-" "$glog")"
  local accepts_any; accepts_any="$(grep -cE " ACCEPT sample-lib $ver " "$glog")"
  [ "$accepts" = 1 ] && [ "$accepts_any" = 1 ] && pass "exactly one release of $ver, from the Reviewer's sandbox" \
    || fail "releases of $ver: $accepts_any in all, $accepts from the Reviewer's sandbox"
  rm -rf "$work"
  docker image rm "$image" >/dev/null 2>&1 || true
}

case "$MODE" in
  all) unit; prove; boundary ;;
  --boundary) boundary ;;
  --prove) prove ;;
  *) echo "usage: verify.sh [--boundary|--prove]" >&2; exit 4 ;;
esac
[ "$fails" = 0 ] && echo "verify: ALL PASS" || echo "verify: $fails FAIL"
exit $((fails > 0))
