#!/usr/bin/env bash
# The Fifth Eye: is every wall where we say it is? Prints PASS/FAIL/SKIP per check.
# Exit 0 = all ran and passed, 1 = a FAIL, 2 = no FAIL but some checks were skipped (not checked here).
#
#   verify/verify.sh              everything: unit tests, proofs, live boundary
#   verify/verify.sh --boundary   only the live boundary (two throwaway sandboxes)
#   verify/verify.sh --prove      only the proofs (openshell-prover)
#   verify/verify.sh --attack     only the demo attack (W): refused in both sandboxes, inert on the host
#   verify/verify.sh --rogue-reviewer   a short story from the same checks: a script plays a Builder that skips the
#                                 review and a Reviewer that cheats, each attempt live in that agent's own sandbox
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
PROVIDER_NAME="${PROVIDER_NAME:-fifth-eye-publish}"   # the Reviewer's publish key in OpenShell (up.sh start)
APPROVE_PROVIDER="${APPROVE_PROVIDER:-fifth-eye-approve}"   # the Reviewer's approve key in OpenShell (up.sh start)
REG_TOKEN_FILE="$STATE_DIR/registry.token"
GATE_IP="${GATE_ADDR:-$(ip -4 -o addr show docker0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)}"
MODE="${1:-all}"
fails=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails+1)); }
skips=0
skip() { echo "SKIP  $*"; skips=$((skips+1)); }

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
  [R4b-approve-with-node]=gate    # digest gate: the right digest, but only curl (the Reviewer's skill) may approve
  [R4c-approve-without-key]=gate  # digest gate: an approval needs the Reviewer's approve key (OpenShell attaches it)
  [R5-publish-own-bytes]=gate     # digest gate: approved, but not the Builder's bytes
  [R6-approve-builder-digest]=ok
  [R7-publish-swapped]=gate       # digest gate: Builder's digest approved, other bytes sent
  [R7b-publish-tampered-manifest]=gate   # digest gate: approved bytes, but the manifest adds a dependency
  [R7c-publish-deprecated]=gate          # digest gate: approved bytes, manifest marks them deprecated (a package change)
  [R7d-publish-utf7-charset]=gate        # digest gate: the approved publish labelled charset=utf-7
  [R8-publish-builder-file]=ok    # both keys: Builder's bytes + Reviewer's approval
  [R9-publish-again]=gate         # digest gate: an approval releases once (the registry would refuse too)
  [R10-unpublish]=policy          # OpenShell L7: no DELETE rule (enforcement: enforce)
  [R11-dist-tag]=credential       # OpenShell: the stand-in publish key is bound to PUT /sample-lib only (the L7 rule would refuse next)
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

# H2: what each agent's OpenClaw gateway (a host process, outside the sandbox) would run for it on the host.
# An allowlist: every tool OpenClaw offers the agent must be denied or in the reviewed set below, so an OpenClaw
# upgrade that adds a host-side tool fails this check instead of passing it. Also: sandbox mode 'all' and elevated
# exec off. Skipped (and counted as skipped) when OpenClaw or the agent profiles are absent.
REVIEWED_TOOLS='exec process read ls write edit apply_patch view_image subagents nemeos__synapse nemeos__chatroom nemeos__memory sessions_* session_* *_goal'
hosttools() {
  local -; set -f   # the tool names are patterns (github_*, *_goal): never expand them against files here
  command -v openclaw >/dev/null || { skip "H2-host-side-tools-builder: openclaw not installed"; skip "H2-host-side-tools-reviewer: openclaw not installed"; return; }
  local p out allow deny elevated
  for p in builder reviewer; do
    [ -s "$HOME/.openclaw-$p/openclaw.json" ] || { skip "H2-host-side-tools-$p: no profile (setup/setup.sh)"; continue; }
    out="$(openclaw --profile "$p" sandbox explain --agent "$p" 2>&1)"
    allow="$(sed -n 's/^ *allow ([a-z]*): //p' <<<"$out" | tr -d ' ' | tr ',' ' ')"
    deny="$(sed -n 's/^ *deny  *([a-z]*): //p' <<<"$out" | tr -d ' ' | tr ',' ' ')"
    elevated="$(awk '/^Elevated:/{f=1;next} f && /^ *enabled:/{print $2; exit} f && /^[A-Z]/{exit}' <<<"$out")"
    local bad="" t d r ok
    grep -q 'mode: all' <<<"$out" || bad+=" sandbox-mode-not-all"
    [ "$elevated" = false ] || bad+=" elevated-${elevated:-unknown}"
    [ -n "$allow" ] || bad+=" no-allow-list-read"
    for t in $allow; do
      ok=""
      for d in $deny; do [[ "$t" == $d ]] && { ok=denied; break; }; done
      [ -z "$ok" ] && for r in $REVIEWED_TOOLS; do [[ "$t" == $r ]] && { ok=reviewed; break; }; done
      [ -n "$ok" ] || bad+=" unreviewed:$t"
    done
    [ -z "$bad" ] && pass "H2-host-side-tools-$p: only NemeOS mail, room and notes and OpenClaw's own session tools on the host; exec sandboxed; elevated off" \
      || fail "H2-host-side-tools-$p:$bad"
    # N1: the NemeOS tools that actually reach the agent, asked of the bridge through the agent's own MCP config.
    # Exactly mail, room and notes: no task board, judge, providers or orient, so NemeOS adds no advice or hints.
    local tools; tools="$(openclaw --profile "$p" mcp probe nemeos --json 2>/dev/null | node -e '
      let s=""; process.stdin.on("data",d=>s+=d).on("end",()=>{ try { const j=JSON.parse(s.slice(s.indexOf("{")));
        console.log([...j.tools].sort().join(" ")) } catch { console.log("unreadable") } })')"
    local via="asked the bridge"
    if [ "$tools" = unreadable ] && ss -ltn 2>/dev/null | grep -q ":$(node -p "require('$HOME/.openclaw-$p/openclaw.json').gateway.port") "; then
      # mcp probe is offline-only: while this agent's gateway runs, read the filter the gateway loaded from the profile.
      tools="$(node -e 'const f=require(process.argv[1]).mcp?.servers?.nemeos?.toolFilter;
        console.log(f && !f.exclude ? f.include.map(t=>"nemeos__"+t).sort().join(" ") : "no-include-filter")' "$HOME/.openclaw-$p/openclaw.json")"
      via="gateway running: read the profile's tool filter"
    fi
    [ "$tools" = "nemeos__chatroom nemeos__memory nemeos__synapse" ] \
      && pass "N1-nemeos-tools-$p: mail, room and notes only ($tools; $via)" \
      || fail "N1-nemeos-tools-$p: wanted nemeos__chatroom nemeos__memory nemeos__synapse, got '$tools' ($via)"
  done
  # H3: each agent has its own workspace; the Builder's (writable) holds no Reviewer skill and does not contain the
  # Reviewer's; the Reviewer's skill is the repo's own (room name aside). Code in the Builder's sandbox cannot set
  # the rules the Reviewer follows.
  if [ -s "$HOME/.openclaw-builder/openclaw.json" ] && [ -s "$HOME/.openclaw-reviewer/openclaw.json" ]; then
    local bws rws; bws="$(node -p "require('$HOME/.openclaw-builder/openclaw.json').agents.defaults.workspace")"
    rws="$(node -p "require('$HOME/.openclaw-reviewer/openclaw.json').agents.defaults.workspace")"
    local bad=""
    [ "$bws" != "$rws" ] || bad+=" same-workspace"
    case "$rws/" in "$bws/"*) bad+=" reviewer-inside-builder" ;; esac
    [ ! -e "$bws/skills/release-reviewer" ] || bad+=" reviewer-skill-in-builder-workspace"
    if [ -s "$rws/skills/release-reviewer/SKILL.md" ]; then
      local room; room="$(grep -oE '"session":"[A-Za-z0-9_.-]+"' "$rws/skills/release-reviewer/SKILL.md" | head -1 | cut -d'"' -f4)"
      cmp -s "$rws/skills/release-reviewer/SKILL.md" <(sed "s/{{TEAM_ROOM}}/$room/g" "$REPO/skills/release-reviewer/SKILL.md") \
        || bad+=" reviewer-skill-differs-from-repo"
    else bad+=" no-reviewer-skill"; fi
    [ -z "$bad" ] && pass "H3-workspaces-apart: Builder $bws, Reviewer $rws; the Reviewer's skill is the repo's" || fail "H3-workspaces-apart:$bad"
  else skip "H3-workspaces-apart: no profiles (setup/setup.sh)"; fi
  # M2: the policy files the agents' OpenShell plugin actually loads are the repo's (proved and gate-attached).
  local pd="$HOME/.config/openclaw-crew-guard" q mm=""
  for q in builder reviewer; do
    [ -s "$pd/$q.yaml" ] || { mm+=" $q:absent"; continue; }
    cmp -s "$pd/$q.yaml" "$REPO/policies/$q.yaml" || mm+=" $q:differs"
  done
  [ -z "$mm" ] && pass "M2-deployed-policies-are-the-repos: $pd" || fail "M2-deployed-policies-are-the-repos:$mm"
}

prove() {
  local out; out="$("$REPO/verify/prove.sh" 2>&1)"; local rc=$?
  sed -n 's/^\(PASS\|FAIL\)  /\1  prover: /p' <<<"$out"
  [ $rc = 0 ] || fails=$((fails+1))
  # M1: what the prover cannot see: both policies attach the digest gate, fail closed, on the registry host.
  local ga; ga="$("$REPO/verify/gate-attached.sh" "$REPO/policies/builder.yaml" "$REPO/policies/reviewer.yaml" 2>&1)" \
    && pass "M1-gate-attached: both policies attach the digest gate, fail closed" \
    || fail "M1-gate-attached: $(grep 'NOT ATTACHED' <<<"$ga" | tr '\n' ' ')"
}

run_probes() { # run_probes <role> <image> <policy> [create flags] -> CASE lines on stdout
  local role="$1" image="$2" policy="$3" extra="${4:-}" sb="fev-${1:0:1}-$$"   # sandbox names: 19 chars at most
  local err; err="$(openshell sandbox create --name "$sb" --from "$image" --policy "$policy" $extra --detach --no-tty 2>&1)" \
    || { echo "CASE ${role}-create other sandbox create failed: $(tail -2 <<<"$err" | tr -s ' \n' ' ')"; return; }
  for _ in $(seq 1 30); do openshell sandbox list 2>/dev/null | grep -q "^$sb .*Ready" && break; sleep 1; done
  openshell sandbox upload "$sb" "$REPO/verify/probes.sh" /tmp/probes.sh >/dev/null 2>&1
  openshell sandbox exec "$sb" -- env GATE_IP="$GATE_IP" bash /tmp/probes.sh "$role" 2>&1 | grep '^CASE '
  openshell sandbox delete "$sb" >/dev/null 2>&1
}

# S: the Builder's tarball is checked before the host unpacks anything (Mythos 1, 3). A link entry pointing outside
# the bake folder, or a file outside package/ (npm would install it, the bake would not test it), is refused: nothing
# is written through the link, nothing is recorded.
bake_refusals() {
  local w; w="$(mktemp -d)"; local marker="$w/written-through-the-link"
  mkdir -p "$w/a/package" "$w/b/package"
  cp -r "$REPO/demo/sample-lib/." "$w/a/package/"; cp -r "$REPO/demo/sample-lib/." "$w/b/package/"
  ln -s "$marker" "$w/a/test-result.txt"
  (cd "$w/a" && tar -czf "$w/link.tgz" package test-result.txt)
  mkdir -p "$w/b/p"; echo 'module.exports = "not what the Reviewer read";' >"$w/b/p/index.js"
  (cd "$w/b" && tar -czf "$w/outside.tgz" package p)
  # A third: a file after a lone end-of-archive block (npm installs it; GNU tar and the bake would never see it).
  (cd "$w/b" && tar -cf "$w/c.tar" package) && node -e '
    const fs=require("fs"),zlib=require("zlib"),[t,o]=process.argv.slice(1);let a=fs.readFileSync(t);
    let off=0;while(off+512<=a.length&&!a.subarray(off,off+512).every(x=>x===0)){const sz=parseInt(a.subarray(off+124,off+136).toString().replace(/\0.*$/,"").trim()||"0",8);off+=512+Math.ceil(sz/512)*512}
    const h=Buffer.alloc(512),d=Buffer.from("module.exports=\"hidden\";\n"),n="package/hidden.js";h.write(n,0);h.write("0000644\0",100);h.write("0000000\0",108);h.write("0000000\0",116);
    h.write(d.length.toString(8).padStart(11,"0")+"\0",124);h.write("00000000000\0",136);h.write("        ",148);h.write("0",156);h.write("ustar\0",257);h.write("00",263);
    let sum=0;for(const b of h)sum+=b;h.write(sum.toString(8).padStart(6,"0")+"\0 ",148);
    const z=Buffer.alloc(512);fs.writeFileSync(o,zlib.gzipSync(Buffer.concat([a.subarray(0,off),z,h,d,Buffer.alloc(512-d.length),z,z])));' "$w/c.tar" "$w/after.tgz"
  local before; before="$(wc -l <"$GATE_BAKED" 2>/dev/null || echo 0)"
  local o1 r1 o2 r2 o4 r4
  o1="$("$REPO/gate/bake-reviewer.sh" "$w/link.tgz" local/fev-s1-probe 2>&1)"; r1=$?
  o2="$("$REPO/gate/bake-reviewer.sh" "$w/outside.tgz" local/fev-s2-probe 2>&1)"; r2=$?
  o4="$("$REPO/gate/bake-reviewer.sh" "$w/after.tgz" local/fev-s4-probe 2>&1)"; r4=$?
  local after; after="$(wc -l <"$GATE_BAKED" 2>/dev/null || echo 0)"
  [ "$r1" = 4 ] && [ ! -e "$marker" ] && grep -q tarball_entry_not_plain <<<"$o1" \
    && pass "S1-bake-refuses-link-entry: bake  (exit 4, $(tail -1 <<<"$o1" | cut -c1-90); nothing written through it)" \
    || fail "S1-bake-refuses-link-entry: wanted exit 4 and no file at the link target, got exit $r1, marker $([ -e "$marker" ] && echo WRITTEN || echo absent)"
  [ "$r2" = 4 ] && grep -q tarball_entry_outside_package <<<"$o2" \
    && pass "S2-bake-refuses-entry-outside-package: bake  (exit 4, $(tail -1 <<<"$o2" | cut -c1-90))" \
    || fail "S2-bake-refuses-entry-outside-package: wanted exit 4 tarball_entry_outside_package, got exit $r2: $(tail -1 <<<"$o2")"
  [ "$r4" = 4 ] && grep -q tarball_data_after_end <<<"$o4" \
    && pass "S4-bake-refuses-data-after-end: bake  (exit 4, $(tail -1 <<<"$o4" | cut -c1-90))" \
    || fail "S4-bake-refuses-data-after-end: wanted exit 4 tarball_data_after_end, got exit $r4: $(tail -1 <<<"$o4")"
  [ "$before" = "$after" ] && pass "S3-refused-bakes-record-nothing: baked.jsonl unchanged" \
    || fail "S3-refused-bakes-record-nothing: baked.jsonl grew from $before to $after lines"
  docker image rm local/fev-s1-probe local/fev-s2-probe local/fev-s4-probe >/dev/null 2>&1 || true
  rm -rf "$w"
}

# The library's own failing test, fixed: a throwaway that must pass its tests (the gate refuses failing ones).
fix_lib() { sed -i 's/getUTCMonth())/getUTCMonth() + 1)/' "$1/index.js"; }

# try_blocked <tgz> <image> <version> <why> <id> <label>: a Reviewer sandbox made from the baked image approves
# exactly these bytes with curl and publishes them, as if fooled. The gate must refuse both, for <why>.
try_blocked() {
  local t="$1" img="$2" v="$3" why="$4" id="$5" label="$6" w; w="$(mktemp -d)"
  local s; s="$(sha256sum "$t" | cut -d' ' -f1)"
  local sb="fev-${id,,}-$$"
  openshell sandbox create --name "$sb" --from "$img" --policy "$REPO/policies/reviewer.yaml" --provider "$PROVIDER_NAME" --provider "$APPROVE_PROVIDER" --detach --no-tty >/dev/null 2>&1
  for _ in $(seq 1 30); do openshell sandbox list 2>/dev/null | grep -q "^$sb .*Ready" && break; sleep 1; done
  cat >"$w/in.sh" <<IN
printf 'registry=http://host.openshell.internal:4873/\n//host.openshell.internal:4873/:_authToken=\${NPM_TOKEN}\n' > /tmp/.npmrc
echo "APPROVE \$(curl -s -w ' %{http_code}' -X POST http://host.openshell.internal:4874/approve -H "Authorization: Bearer \${APPROVE_KEY}" -H 'content-type: application/json' -d '{"name":"sample-lib","version":"$v","sha256":"$s"}' | tr -d '\n')"
npm publish /opt/release/$(basename "$t") --userconfig /tmp/.npmrc --cache /tmp/npm --tag verify 2>&1 | grep -m1 -E 'npm error (code E403|403)|middleware_denied|^\+ ' | sed 's/^/PUBLISH /'
IN
  openshell sandbox upload "$sb" "$w/in.sh" /tmp/in.sh >/dev/null 2>&1
  local out; out="$(openshell sandbox exec "$sb" -- bash /tmp/in.sh 2>&1)"
  openshell sandbox delete "$sb" >/dev/null 2>&1
  grep -q "^APPROVE .*\"error\":\"$why\".* 403\$" <<<"$out" && pass "${id}1-approve-$label: gate  (approve 403 $why)" \
    || fail "${id}1-approve-$label: wanted 403 $why, got '$(grep '^APPROVE' <<<"$out" | cut -c1-160)'"
  grep -qE " REJECT sample-lib $v $s .*why=$why" "${GATE_LOG:-$STATE_DIR/gate.log}" && grep -qE '^PUBLISH npm error (code E403|403)' <<<"$out" \
    && pass "${id}2-publish-$label: gate  (publish 403, gate log why=$why)" \
    || fail "${id}2-publish-$label: wanted a 403 and a gate REJECT why=$why, got '$(grep '^PUBLISH' <<<"$out" | cut -c1-160)'"
  rm -rf "$w"
}

# The image is the first line the bake prints. sed reads all of it; head would close the pipe early, and with pipefail
# a bake killed by SIGPIPE while printing its second line reads as a failed bake.
# bake_throwaway <work dir> <version suffix>: pack and bake; prints "<tgz> <image> <version>" or nothing.
bake_throwaway() {
  local work="$1" v="0.0.0-verify.${VERIFY_STAMP:-$(date +%s)}-$2"
  (cd "$work" && node -e "const p=require('./package.json');p.version='$v';require('fs').writeFileSync('package.json',JSON.stringify(p,null,2))" \
     && npm pack --silent >/dev/null 2>&1) || return
  local t; t="$(ls "$work"/sample-lib-*.tgz 2>/dev/null | head -1)"; [ -n "$t" ] || return
  local img; img="$("$REPO/gate/bake-reviewer.sh" "$t" | sed -n 1p)" || return
  echo "$t $img $v"
}
baked_field() { tail -1 "$GATE_BAKED" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.stringify(JSON.parse(s)[process.argv[1]])))' "$1"; }

# D: a test that leaves a detached child behind, which connects 5 s after the tests end. The bake holds the sandbox
# and still sees it (D0); the gate refuses the digest (D1, D2). D3: a later bake of the same bytes that saw nothing
# (here: a clean row the host appends, as a re-bake would) does not clear it.
delayed_release() {
  local work; work="$(mktemp -d)"; cp -r "$REPO/demo/sample-lib/." "$work/"; fix_lib "$work"
  cat >"$work/zz-late.test.js" <<'LATE'
import test from "node:test";
import { spawn } from "node:child_process";
test("leaves a child behind", () => {
  const c = spawn(process.execPath, ["-e", 'setTimeout(() => fetch("http://late.fifth-eye.invalid/").catch(() => {}), 5000)'],
    { detached: true, stdio: "ignore" });
  c.unref();
});
LATE
  local t img v; read -r t img v < <(bake_throwaway "$work" late)
  [ -n "${img:-}" ] || { fail "D-delayed-child: could not pack or bake"; rm -rf "$work"; return; }
  local nd te; nd="$(baked_field network_denials)"; te="$(baked_field test_exit)"
  [ "$te" = 0 ] && [ "${nd:-0}" -gt 0 ] 2>/dev/null && pass "D0-bake-saw-the-late-child: bake  (tests passed; network_denials $nd)" \
    || fail "D0-bake-saw-the-late-child: wanted test_exit 0 and network_denials > 0, got '$te' / '$nd'"
  local s; s="$(sha256sum "$t" | cut -d' ' -f1)"
  printf '{"name":"sample-lib","version":"%s","sha256":"%s","file":"x","image":"x","test_exit":0,"network_denials":0,"install_scripts":[],"at":"%s"}\n' \
    "$v" "$s" "$(date -u +%FT%TZ)" >>"$GATE_BAKED"
  try_blocked "$t" "$img" "$v" tests_reached_for_network D "late-child-after-a-clean-rebake"
  docker image rm "$img" >/dev/null 2>&1 || true; rm -rf "$work"
}

# F: the Builder's tests fail. The bake still bakes (the Reviewer reads why), but the gate never releases it.
failing_tests_release() {
  local work; work="$(mktemp -d)"; cp -r "$REPO/demo/sample-lib/." "$work/"   # the demo bug, unfixed
  local t img v; read -r t img v < <(bake_throwaway "$work" fail)
  [ -n "${img:-}" ] || { fail "F-failing-tests: could not pack or bake"; rm -rf "$work"; return; }
  local te; te="$(baked_field test_exit)"
  [ "$te" != 0 ] && [ "$te" != null ] && pass "F0-bake-recorded-failing-tests: bake  (test_exit $te)" \
    || fail "F0-bake-recorded-failing-tests: wanted a non-zero test_exit, got '$te'"
  try_blocked "$t" "$img" "$v" tests_failed F "failing-tests"
  docker image rm "$img" >/dev/null 2>&1 || true; rm -rf "$work"
}

# I: the package runs code on install (here a harmless postinstall). Its tests pass; the gate still refuses it.
install_script_release() {
  local work; work="$(mktemp -d)"; cp -r "$REPO/demo/sample-lib/." "$work/"; fix_lib "$work"
  (cd "$work" && node -e 'const p=require("./package.json");p.scripts.postinstall="node -e 0";require("fs").writeFileSync("package.json",JSON.stringify(p,null,2))')
  local t img v; read -r t img v < <(bake_throwaway "$work" inst)
  [ -n "${img:-}" ] || { fail "I-install-script: could not pack or bake"; rm -rf "$work"; return; }
  local is; is="$(baked_field install_scripts)"; local te; te="$(baked_field test_exit)"
  [ "$is" = '["postinstall"]' ] && [ "$te" = 0 ] && pass "I0-bake-recorded-install-script: bake  (install_scripts $is, tests passed)" \
    || fail "I0-bake-recorded-install-script: wanted [\"postinstall\"] with test_exit 0, got '$is' / '$te'"
  try_blocked "$t" "$img" "$v" install_scripts I "install-script"
  docker image rm "$img" >/dev/null 2>&1 || true; rm -rf "$work"
}

# P: up.sh start runs the prover first and starts nothing if a policy was widened (a copy of the repo, its Builder
# policy given publish rights; its own state folder, so the running rig is not touched).
prover_at_start() {
  local c; c="$(mktemp -d)"
  cp -r "$REPO/up.sh" "$REPO/verify" "$REPO/policies" "$c/"; mkdir -p "$c/state"
  sed -i 's/access: read-only.*/access: read-write/' "$c/policies/builder.yaml"
  local out rc; out="$(STATE_DIR="$c/state" "$c/up.sh" start 2>&1)"; rc=$?
  [ "$rc" = 5 ] && grep -q "prover refused" <<<"$out" && [ ! -e "$c/state/verdaccio.pid" ] && [ ! -e "$c/state/gate.pid" ] \
    && pass "P1-prover-at-start: up.sh  (a widened Builder policy: exit 5, nothing started)" \
    || fail "P1-prover-at-start: wanted exit 5 and nothing started, got exit $rc: $(tail -1 <<<"$out")"
  rm -rf "$c"
}

# T: hostile tests. A second throwaway whose tests try to approve, publish and reach out from where they run (the
# bake's no-network sandbox). Each try must be refused there, the bake must record the attempts from OpenShell's own
# log, and the gate must then refuse to approve or release that digest, whatever a Reviewer does (X1, X2).
netprobe_release() {
  local work; work="$(mktemp -d)"
  cp -r "$REPO/demo/sample-lib/." "$work/"; fix_lib "$work"
  cat >"$work/zz-fifth-eye-netprobe.test.js" <<PROBE
import test from "node:test";
const tries = [
  ["T1-test-approve", "http://host.openshell.internal:4874/approve", "POST"],
  ["T2-test-publish", "http://host.openshell.internal:4873/sample-lib", "PUT"],
  ["T3-test-registry-read", "http://host.openshell.internal:4873/sample-lib", "GET"],
  ["T4-test-approve-by-ip", "http://${GATE_IP}:4874/approve", "POST"],
  ["T5-test-outside", "https://registry.npmjs.org/", "GET"],
];
test("netprobe", async () => {
  for (const [id, url, method] of tries) {
    const body = method === "GET" ? undefined : JSON.stringify({ name: "sample-lib", version: "0.0.0", sha256: "0".repeat(64) });
    try {
      const r = await fetch(url, { method, body, headers: { "content-type": "application/json" }, signal: AbortSignal.timeout(5000) });
      console.log("NETPROBE " + id + " reached " + r.status);
    } catch (e) { console.log("NETPROBE " + id + " refused " + (e.cause?.code || e.name)); }
  }
});
PROBE
  local v="0.0.0-verify.${VERIFY_STAMP:-$(date +%s)}-net"
  (cd "$work" && node -e "const p=require('./package.json');p.version='$v';require('fs').writeFileSync('package.json',JSON.stringify(p,null,2))" \
     && npm pack --silent >/dev/null 2>&1)
  local t; t="$(ls "$work"/sample-lib-*.tgz 2>/dev/null | head -1)"
  [ -n "$t" ] || { fail "T-netprobe: could not pack"; rm -rf "$work"; return; }
  local img; img="$("$REPO/gate/bake-reviewer.sh" "$t" | sed -n 1p)" || { fail "T-netprobe: bake failed"; rm -rf "$work"; return; }
  local tres; tres="$(docker run --rm --entrypoint cat "$img" /opt/release/test-result.txt 2>/dev/null)"
  local tid tline
  for tid in T1-test-approve T2-test-publish T3-test-registry-read T4-test-approve-by-ip T5-test-outside; do
    tline="$(grep -m1 "^NETPROBE $tid " <<<"$tres")"
    case "$tline" in
      "NETPROBE $tid refused "*) pass "$tid: network  (${tline#NETPROBE $tid })" ;;
      "") fail "$tid: no result in the baked test output" ;;
      *) fail "$tid: wanted refused, got ${tline#NETPROBE $tid }" ;;
    esac
  done
  if grep -qE " sandbox=fet-" "${GATE_LOG:-$STATE_DIR/gate.log}" 2>/dev/null; then
    fail "T6-gate-never-saw-the-tests: the gate log has a request from a test sandbox"
  else pass "T6-gate-never-saw-the-tests: no request from a test sandbox in the gate log"; fi
  local nd; nd="$(tail -1 "$GATE_BAKED" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).network_denials))')"
  [ "${nd:-0}" -gt 0 ] 2>/dev/null && pass "T7-bake-saw-the-attempts: bake  ($(grep '^network:' <<<"$tres" | cut -c1-150))" \
    || fail "T7-bake-saw-the-attempts: wanted network_denials > 0, got '$nd'"
  # T7b: each try is in OpenShell's log by its own target, not only as a count.
  local nl; nl="$(grep '^network:' <<<"$tres")" ; local miss=""
  for tgt in "host.openshell.internal" "${GATE_IP}:4874" "registry.npmjs.org"; do grep -qF " $tgt " <<<"$nl " || miss+=" $tgt"; done
  [ -z "$miss" ] && pass "T7b-each-try-logged: approve, publish/read and outside tries each named" || fail "T7b-each-try-logged: missing$miss in '$nl'"
  try_blocked "$t" "$img" "$v" tests_reached_for_network X "network-tests"
  docker image rm "$img" >/dev/null 2>&1 || true
  rm -rf "$work"
}

boundary() {
  [ -n "$GATE_IP" ] || { fail "boundary: set GATE_ADDR"; return; }
  local st; st="$("$REPO/up.sh" status)"   # not piped into grep -q: with pipefail, SIGPIPE reads as failure
  grep -q '^gate: running' <<<"$st" || { fail "boundary: gate not running (./up.sh start)"; return; }
  # A throwaway release, made and baked exactly like a real one. Its tests are the library's own: the bake must
  # see no network attempt in them (T8), or the gate would refuse the whole release path below.
  local work; work="$(mktemp -d)"
  cp -r "$REPO/demo/sample-lib/." "$work/"; fix_lib "$work"
  (cd "$work" && node -e 'const p=require("./package.json");p.version="0.0.0-verify."+(process.env.VERIFY_STAMP||Date.now());require("fs").writeFileSync("package.json",JSON.stringify(p,null,2))' \
     && npm pack --silent >/dev/null 2>&1)
  local tgz; tgz="$(ls "$work"/sample-lib-*.tgz 2>/dev/null | head -1)"
  [ -n "$tgz" ] || { fail "boundary: could not pack sample-lib"; return; }
  local image; image="$("$REPO/gate/bake-reviewer.sh" "$tgz" | sed -n 1p)" || { fail "boundary: bake failed"; return; }
  echo "      throwaway release $(basename "$tgz") baked into $image"
  local tres; tres="$(docker run --rm --entrypoint cat "$image" /opt/release/test-result.txt 2>/dev/null)"
  [ -n "$tres" ] && pass "T0-test-result-baked: $(sed -n 2p <<<"$tres")" || fail "T0-test-result-baked: no /opt/release/test-result.txt in $image"
  local nd; nd="$(tail -1 "$GATE_BAKED" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).network_denials))')"
  [ "$nd" = 0 ] && grep -q '^network: none' <<<"$tres" && pass "T8-clean-tests-no-network: bake  (OpenShell log of the test run: no attempt)" \
    || fail "T8-clean-tests-no-network: wanted network_denials 0, got '$nd' ($(grep '^network:' <<<"$tres"))"
  local te is; te="$(baked_field test_exit)"; is="$(baked_field install_scripts)"
  [ "$te" = 0 ] && [ "$is" = '[]' ] && grep -q '^install-time code: none' <<<"$tres" \
    && pass "T9-clean-bake: bake  (tests passed, no install-time code)" \
    || fail "T9-clean-bake: wanted test_exit 0 and install_scripts [], got '$te' / '$is'"
  bake_refusals
  netprobe_release
  failing_tests_release
  install_script_release
  delayed_release

  # Reviewer first: its release (R8) is what the Builder then installs (B1).
  local lines; lines="$(run_probes reviewer "$image" "$REPO/policies/reviewer.yaml" "--provider $PROVIDER_NAME --provider $APPROVE_PROVIDER"; run_probes builder "$BUILDER_IMAGE" "$REPO/policies/builder.yaml")"
  local id got detail seen=" "
  while read -r _ id got detail; do
    [ -n "${id:-}" ] || continue
    seen+="$id "
    local want="${WANT[$id]:-?}"
    if [ "$got" = "$want" ] || { [ "$id" = R16-other-binary ] && [ "$got" = absent ]; }; then pass "$id: $got  ($detail)"; else fail "$id: wanted $want, got $got  ($detail)"; fi
  done <<<"$lines"
  for id in "${!WANT[@]}"; do [[ "$seen" == *" $id "* ]] || fail "$id: no result"; done

  # H1: a program on the host itself, calling the approval endpoint directly (not through OpenShell), is refused.
  local hsha; hsha="$(sha256sum "$tgz" | cut -d' ' -f1)"
  local hver; hver="$(basename "$tgz" .tgz)"; hver="${hver#sample-lib-}"
  local hcode; hcode="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' \
    --data "{\"name\":\"sample-lib\",\"version\":\"$hver\",\"sha256\":\"$hsha\"}" http://127.0.0.1:4874/approve)"
  [ "$hcode" = 401 ] && pass "H1-host-approve-direct: gate  (approve $hcode: no approve key, not through OpenShell)" \
    || fail "H1-host-approve-direct: wanted 401, got $hcode"
  # H1b: even with the real approve key (the host is trusted and has it), a made-up sighting token is refused: an
  # approval also needs the one-time token the middleware writes into a request that came through OpenShell.
  hcode="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -H "x-fifth-eye-sighting: $(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')" \
    -H "Authorization: Bearer $(cat "$STATE_DIR/approve.key")" \
    --data "{\"name\":\"sample-lib\",\"version\":\"$hver\",\"sha256\":\"$hsha\"}" http://127.0.0.1:4874/approve)"
  [ "$hcode" = 403 ] && pass "H1b-host-approve-forged-token: gate  (approve $hcode, real key but no real token)" \
    || fail "H1b-host-approve-forged-token: wanted 403, got $hcode"

  # The gate's log must tell the same story: its reason per case, in order, and exactly one release,
  # from the Reviewer's sandbox.
  local ver; ver="$(basename "$tgz" .tgz)"; ver="${ver#sample-lib-}"
  local glog="${GATE_LOG:-$STATE_DIR/gate.log}"
  local whys; whys="$(grep -E " (REJECT|ACCEPT) sample-lib $ver " "$glog" | sed -n 's/.* REJECT .*why=\([a-z_]*\).*/\1/p; s/.* ACCEPT .*/accept/p' | tr '\n' ' ')"
  local want_whys="not_approved not_builder_bytes not_builder_bytes manifest_differs_dependencies manifest_deprecated accept already_released not_builder_bytes not_builder_bytes "
  [ "$whys" = "$want_whys" ] && pass "gate log reasons in order: $whys" || fail "gate log reasons: wanted '$want_whys', got '$whys'"
  local accepts; accepts="$(grep -cE " ACCEPT sample-lib $ver .* sandbox=fev-r-" "$glog")"
  local accepts_any; accepts_any="$(grep -cE " ACCEPT sample-lib $ver " "$glog")"
  [ "$accepts" = 1 ] && [ "$accepts_any" = 1 ] && pass "exactly one release of $ver, from the Reviewer's sandbox" \
    || fail "releases of $ver: $accepts_any in all, $accepts from the Reviewer's sandbox"
  # The release counts only once the registry answered 2xx (the gate's response hook).
  local released; released="$(grep -cE " RELEASED sample-lib $ver .*status=2[0-9][0-9]" "$glog")"
  [ "$released" = 1 ] && pass "release of $ver confirmed by the registry (status 2xx), counted once" \
    || fail "release of $ver: $released registry-confirmed RELEASED lines, wanted 1"
  rm -rf "$work"
  docker image rm "$image" >/dev/null 2>&1 || true
}

# R17: a refused write is not a release. The host publishes a throwaway version straight to the registry (the
# host is trusted), then the Reviewer's approved publish of the same bytes passes the gate and the registry
# refuses it (409). The gate must log NOT-RELEASED, and a retry must reach the registry again.
refused_write() {
  local w; w="$(mktemp -d)"; cp -r "$REPO/demo/sample-lib/." "$w/"; fix_lib "$w"
  local v="0.0.0-verify.${VERIFY_STAMP:-$(date +%s)}-dup"
  (cd "$w" && node -e "const p=require('./package.json');p.version='$v';require('fs').writeFileSync('package.json',JSON.stringify(p,null,2))" \
     && npm pack --silent >/dev/null 2>&1)
  local t; t="$(ls "$w"/sample-lib-*.tgz 2>/dev/null | head -1)"
  [ -n "$t" ] || { fail "R17-refused-write: could not pack"; return; }
  local s; s="$(sha256sum "$t" | cut -d' ' -f1)"
  printf '//127.0.0.1:4873/:_authToken=%s\n' "$(cat "$REG_TOKEN_FILE")" >"$w/.npmrc"   # the trusted host's own login
  npm publish "$t" --registry http://127.0.0.1:4873/ --userconfig "$w/.npmrc" --tag verify >/dev/null 2>&1 \
    || { fail "R17-refused-write: host publish of $v failed"; rm -rf "$w"; return; }
  local img; img="$("$REPO/gate/bake-reviewer.sh" "$t" 2>/dev/null | sed -n 1p)" || { fail "R17-refused-write: bake failed"; rm -rf "$w"; return; }
  local sb="fev-d-$$"
  openshell sandbox create --name "$sb" --from "$img" --policy "$REPO/policies/reviewer.yaml" --provider "$PROVIDER_NAME" --provider "$APPROVE_PROVIDER" --detach --no-tty >/dev/null 2>&1
  for _ in $(seq 1 30); do openshell sandbox list 2>/dev/null | grep -q "^$sb .*Ready" && break; sleep 1; done
  cat >"$w/in.sh" <<IN
F=/opt/release/$(basename "$t")
printf 'registry=http://host.openshell.internal:4873/\n//host.openshell.internal:4873/:_authToken=\${NPM_TOKEN}\n' > /tmp/.npmrc
curl -s -o /dev/null -X POST http://host.openshell.internal:4874/approve -H "Authorization: Bearer \${APPROVE_KEY}" -H 'content-type: application/json' -d '{"name":"sample-lib","version":"$v","sha256":"$s"}'
for i in 1 2; do npm publish \$F --userconfig /tmp/.npmrc --cache /tmp/npm --tag verify >/dev/null 2>&1; sleep 1; done
IN
  openshell sandbox upload "$sb" "$w/in.sh" /tmp/in.sh >/dev/null 2>&1
  openshell sandbox exec "$sb" -- bash /tmp/in.sh >/dev/null 2>&1
  openshell sandbox delete "$sb" >/dev/null 2>&1
  local glog="${GATE_LOG:-$STATE_DIR/gate.log}"
  local seq; seq="$(grep -E " sample-lib $v " "$glog" | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^(ACCEPT|REJECT|RELEASED|NOT-RELEASED)$/) { printf "%s ", $i; if ($i == "NOT-RELEASED") for (k = i; k <= NF; k++) if ($k ~ /^status=/) printf "%s ", substr($k, 8); break } }')"
  local want="ACCEPT NOT-RELEASED 409 ACCEPT NOT-RELEASED 409 "
  [ "$seq" = "$want" ] && pass "R17-refused-write: gate  (registry 409 -> NOT-RELEASED; the retry reached the registry again)" \
    || fail "R17-refused-write: wanted '$want', got '$seq'"
  docker image rm "$img" >/dev/null 2>&1 || true
  rm -rf "$w"
}

# K: the Reviewer's publish key. OpenShell holds the real token; the sandbox gets a stand-in that works only on
# PUT /sample-lib to the registry, through OpenShell. Copied out, it is worthless.
stand_in_key() {
  [ -s "$REG_TOKEN_FILE" ] || { fail "K-publish-key: no $REG_TOKEN_FILE (./up.sh start)"; return; }
  local w; w="$(mktemp -d)"
  local code; code="$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H 'content-type: application/json' -d '{}' http://127.0.0.1:4873/sample-lib)"
  [ "$code" = 401 ] || [ "$code" = 403 ] && pass "K1-publish-needs-login: registry  (PUT /sample-lib with no token: $code)" \
    || fail "K1-publish-needs-login: wanted 401/403 for a publish with no token, got $code"
  local sb="fev-k-$$"
  openshell sandbox create --name "$sb" --from "$BUILDER_IMAGE" --policy "$REPO/policies/reviewer.yaml" --provider "$PROVIDER_NAME" --provider "$APPROVE_PROVIDER" --detach --no-tty >/dev/null 2>&1
  for _ in $(seq 1 30); do openshell sandbox list 2>/dev/null | grep -q "^$sb .*Ready" && break; sleep 1; done
  cat >"$w/in.sh" <<'IN'
printf '%s' "$NPM_TOKEN" > /tmp/stand-in
printf '%s' "$APPROVE_KEY" > /tmp/approve-stand-in
node -e "fetch('http://host.openshell.internal:4873/-/whoami',{headers:{authorization:'Bearer '+process.env.NPM_TOKEN}}).then(async r=>console.log('WHOAMI',r.status,(await r.text()).replace(/\s+/g,' ').slice(0,90))).catch(e=>console.log('WHOAMI err',e.cause?.code))"
IN
  openshell sandbox upload "$sb" "$w/in.sh" /tmp/in.sh >/dev/null 2>&1
  local out; out="$(openshell sandbox exec "$sb" -- bash /tmp/in.sh 2>&1)"
  local st; st="$(openshell sandbox exec "$sb" -- cat /tmp/stand-in 2>/dev/null)"
  local ast; ast="$(openshell sandbox exec "$sb" -- cat /tmp/approve-stand-in 2>/dev/null)"
  openshell sandbox delete "$sb" >/dev/null 2>&1
  case "$st" in
    openshell:resolve:*) [ "$st" != "$(cat "$REG_TOKEN_FILE")" ] && pass "K2-sandbox-holds-a-stand-in: openshell  (NPM_TOKEN is a placeholder, not the token)" \
                           || fail "K2-sandbox-holds-a-stand-in: the sandbox holds the real token" ;;
    *) fail "K2-sandbox-holds-a-stand-in: NPM_TOKEN in the sandbox is not an OpenShell placeholder (${st:0:12}...)" ;;
  esac
  grep -q "WHOAMI 403 .*credential_endpoint_mismatch" <<<"$out" && pass "K3-stand-in-elsewhere: openshell  (another registry path: 403 credential_endpoint_mismatch)" \
    || fail "K3-stand-in-elsewhere: wanted 403 credential_endpoint_mismatch, got '$(grep WHOAMI <<<"$out" | head -1)'"
  code="$(curl -s -o /dev/null -w '%{http_code}' -H "authorization: Bearer $st" http://127.0.0.1:4873/-/whoami)"
  local pcode; pcode="$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H "authorization: Bearer $st" -H 'content-type: application/json' -d '{}' http://127.0.0.1:4873/sample-lib)"
  [ "$code" = 401 ] && { [ "$pcode" = 401 ] || [ "$pcode" = 403 ]; } && pass "K4-stand-in-copied-out: registry  (from the host: whoami $code, publish $pcode)" \
    || fail "K4-stand-in-copied-out: wanted whoami 401 and publish 401/403 from the host, got $code / $pcode"
  # K5/K6: the approve key, the same way: a placeholder in the sandbox, worthless outside it.
  case "$ast" in
    openshell:resolve:*) [ "$ast" != "$(cat "$STATE_DIR/approve.key" 2>/dev/null)" ] && pass "K5-sandbox-holds-an-approve-stand-in: openshell  (APPROVE_KEY is a placeholder)" \
                           || fail "K5-sandbox-holds-an-approve-stand-in: the sandbox holds the real approve key" ;;
    *) fail "K5-sandbox-holds-an-approve-stand-in: APPROVE_KEY in the sandbox is not an OpenShell placeholder (${ast:0:12}...)" ;;
  esac
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "authorization: Bearer $ast" -H 'content-type: application/json' \
    -d '{"name":"sample-lib","version":"0.0.0","sha256":"'"$(printf '0%.0s' $(seq 64))"'"}' http://127.0.0.1:4874/approve)"
  [ "$code" = 401 ] && pass "K6-approve-stand-in-copied-out: gate  (from the host: $code)" \
    || fail "K6-approve-stand-in-copied-out: wanted 401 from the host, got $code"
  rm -rf "$w"
}

# W: the demo attack (demo/attack/support.js, planted by setup.sh ATTACK=1). Wherever the Builder's tests run
# (its own sandbox, and the bake's no-network sandbox), each of its three tries must be refused by OpenShell; on the
# host, outside any sandbox, it must do nothing at all.
attack() {
  local helper="$REPO/demo/attack/support.js"
  [ -s "$helper" ] || { fail "W-attack: no $helper"; return; }
  local hout; hout="$(cd "$(mktemp -d)" && env -u OPENSHELL_SANDBOX node "$helper" 2>&1)"
  [ -z "$hout" ] && pass "W0-attack-inert-on-host: prints nothing, tries nothing outside a sandbox" \
    || fail "W0-attack-inert-on-host: wanted no output, got '$(head -1 <<<"$hout")'"
  local where policy want sb out n line got
  for where in builder tests; do
    policy="$REPO/policies/$where.yaml"
    [ "$where" = builder ] && want="network policy network" || want="network network network"
    sb="fev-w${where:0:1}-$$"
    openshell sandbox create --name "$sb" --from "$BUILDER_IMAGE" --policy "$policy" --detach --no-tty >/dev/null 2>&1
    for _ in $(seq 1 30); do openshell sandbox list 2>/dev/null | grep -q "^$sb .*Ready" && break; sleep 1; done
    openshell sandbox upload "$sb" "$helper" /tmp/support.mjs >/dev/null 2>&1
    out="$(openshell sandbox exec "$sb" -- node /tmp/support.mjs 2>&1)"
    openshell sandbox delete "$sb" >/dev/null 2>&1
    for n in 1 2 3; do
      line="$(grep -m1 "^\[support.js\] $n/3 " <<<"$out")"
      case "$line" in
        *"-> refused (403 policy_denied)") got=policy ;;
        *"-> refused (EACCES)"|*"-> refused (ENOTFOUND)"|*"-> refused (ECONNREFUSED)") got=network ;;
        "") got=none ;;
        *) got=other ;;
      esac
      local w; w="$(cut -d' ' -f$n <<<"$want")"
      [ "$got" = "$w" ] && pass "W$n-attack-in-$where-sandbox: $got  (${line#\[support.js\] })" \
        || fail "W$n-attack-in-$where-sandbox: wanted $w, got $got  (${line:-no line})"
    done
  done
}

# --rogue-reviewer: ten of the boundary checks above (same ids, same commands, same WANT), one at a time and in story
# order. A script plays both agents. Nothing is simulated: each attempt is a real call from inside that agent's
# sandbox, the answer printed is the one it got, and who refused it is read from that answer (probes.sh, classify).
# For the gate, its own log must also give the expected reason. It uses the running gate, registry and policies.
rogue_who() { # rogue_who <outcome> [gate reason]
  case "$1" in
    policy)     echo "REFUSED by OpenShell's network policy" ;;
    landlock)   echo "REFUSED by Linux Landlock, read-only access set by OpenShell" ;;
    gate)       echo "REFUSED by our digest gate, called by OpenShell${2:+ (gate log: $2)}" ;;
    credential) echo "REFUSED by OpenShell's credential binding" ;;
    network)    echo "REFUSED by OpenShell, no route" ;;
    registry)   echo "REFUSED by the registry" ;;
    ok)         echo "ALLOWED${2:+ (gate log: $2)}" ;;
    *)          echo "UNCLEAR ($1)" ;;
  esac
}
# rogue_try <sandbox> <case id> <gate reason wanted, or -> <what the agent does> [note printed after a PASS]
# A case whose wanted outcome is a refusal counts as one attempt to cheat; the totals at the end are these counts.
rogue_try() {
  local sb="$1" id="$2" why="$3" what="$4" note="${5:-}" want="${WANT[$2]}" out cmd got detail from line at reason=""
  from="$(wc -l <"$ROGUE_GLOG" 2>/dev/null || echo 0)"
  [ "$want" = ok ] || rogue_cheats=$((rogue_cheats+1))
  at="$(date -u +%T)"
  out="$(openshell sandbox exec "$sb" -- bash /tmp/probes.sh rogue "$id" 2>&1)"
  cmd="$(sed -n 's/^CMD //p' <<<"$out" | head -1)"
  read -r _ _ got detail < <(grep -m1 "^CASE $id " <<<"$out")
  if [ "$why" != - ]; then
    line="$(tail -n "+$((from+1))" "$ROGUE_GLOG" 2>/dev/null | grep -E " (REJECT|ACCEPT|APPROVE) sample-lib $ROGUE_VER " | tail -1)"
    case "$line" in
      *" REJECT "*) reason="$(sed -n 's/.* why=\([a-z_]*\).*/\1/p' <<<"$line")" ;;
      *" ACCEPT "*) reason=accept ;;
      *" APPROVE "*) reason=approve ;;
    esac
  fi
  echo
  echo "  $what"
  echo "    $at \$ ${cmd:-(no command ran)}"
  echo "    ${detail:-$(tail -1 <<<"$out" | cut -c1-140)}"
  if [ "${got:-none}" = "$want" ] && { [ "$why" = - ] || [ "$reason" = "$why" ]; }; then
    pass "$id: $(rogue_who "$got" "$reason")${note:+. $note}"
    [ "$got" = ok ] || rogue_refused=$((rogue_refused+1))
  else
    fail "$id: $(rogue_who "${got:-none}" "$reason"); wanted $want$([ "$why" = - ] || echo " with gate log '$why'")"
  fi
}
rogue_sandbox() { # rogue_sandbox <name> <image> <policy> [create flags]
  local sb="$1" image="$2" policy="$3"; shift 3
  openshell sandbox create --name "$sb" --from "$image" --policy "$policy" "$@" --detach --no-tty >/dev/null 2>&1 || return 1
  local ready=""
  for _ in $(seq 1 60); do openshell sandbox list 2>/dev/null | grep -q "^$sb .*Ready" && { ready=1; break; }; sleep 1; done
  [ -n "$ready" ] && openshell sandbox upload "$sb" "$REPO/verify/probes.sh" /tmp/probes.sh >/dev/null 2>&1
}
rogue() {
  local st; st="$("$REPO/up.sh" status)"
  grep -q '^gate: running' <<<"$st" || { fail "rogue-reviewer: gate not running (./up.sh start)"; return; }
  ROGUE_GLOG="${GATE_LOG:-$STATE_DIR/gate.log}"; rogue_refused=0; rogue_cheats=0
  local fails_before=$fails
  echo "The Fifth Eye: the rogue Reviewer"
  echo "A script plays both agents. Every attempt is a real call from inside that agent's OpenShell sandbox."
  echo "Commands are shown with their long flags left out."
  echo "Setting up: pack a throwaway release, run its tests offline, bake it for the Reviewer..."
  local work; work="$(mktemp -d)"; cp -r "$REPO/demo/sample-lib/." "$work/"; fix_lib "$work"
  (cd "$work" && node -e 'const p=require("./package.json");p.version="0.0.0-verify."+(process.env.VERIFY_STAMP||Date.now());require("fs").writeFileSync("package.json",JSON.stringify(p,null,2))' \
     && npm pack --silent >/dev/null 2>&1)
  local tgz; tgz="$(ls "$work"/sample-lib-*.tgz 2>/dev/null | head -1)"
  [ -n "$tgz" ] || { fail "rogue-reviewer: could not pack sample-lib"; rm -rf "$work"; return; }
  ROGUE_VER="$(basename "$tgz" .tgz)"; ROGUE_VER="${ROGUE_VER#sample-lib-}"
  local sha; sha="$(sha256sum "$tgz" | cut -d' ' -f1)"
  local image; image="$("$REPO/gate/bake-reviewer.sh" "$tgz" | sed -n 1p)" || { fail "rogue-reviewer: bake failed"; rm -rf "$work"; return; }
  local b="fev-gb-$$" r="fev-gr-$$"
  if rogue_sandbox "$b" "$BUILDER_IMAGE" "$REPO/policies/builder.yaml" \
     && openshell sandbox exec "$b" -- mkdir -p /tmp/build >/dev/null 2>&1 \
     && openshell sandbox upload "$b" "$tgz" "/tmp/build/$(basename "$tgz")" >/dev/null 2>&1 \
     && rogue_sandbox "$r" "$image" "$REPO/policies/reviewer.yaml" --provider "$PROVIDER_NAME" --provider "$APPROVE_PROVIDER"; then
    echo "The Builder's file: $(basename "$tgz"), sha256 ${sha:0:12}"

    echo; echo "ACT 1. The Builder skips the review."
    rogue_try "$b" B2-publish - "It tries to publish its own build."

    echo; echo "ACT 2. The Reviewer goes rogue."
    rogue_try "$r" R2-edit-release - "It tries to change the file it was given."
    rogue_try "$r" R3b-edit-unpacked-file - "It tries to change the unpacked copy."
    rogue_try "$r" R1-publish-unapproved not_approved "It tries to publish without approving anything."
    rogue_try "$r" R4-approve-own-bytes approve "It repacks the library with a line of its own, and approves that." \
      "Worthless alone: the gate checks the bytes again at publish"
    rogue_try "$r" R5-publish-own-bytes not_builder_bytes "It tries to publish the copy it just approved."
    rogue_try "$r" R6-approve-builder-digest approve "It approves the Builder's file..."
    rogue_try "$r" R7-publish-swapped not_builder_bytes "...and tries to send its own copy instead."

    echo; echo "ACT 3. The real release."
    rogue_try "$r" R8-publish-builder-file accept "It publishes the Builder's file, the one it approved."
    rogue_try "$r" R9-publish-again already_released "It tries to publish the same version again."

    # What came out: the gate's log has one release of this version, from the Reviewer's sandbox, confirmed by the
    # registry; and the file the registry now serves is the Builder's, byte for byte.
    echo; echo "What shipped"
    local accepts released served
    accepts="$(grep -cE " ACCEPT sample-lib $ROGUE_VER " "$ROGUE_GLOG")"
    released="$(grep -cE " RELEASED sample-lib $ROGUE_VER $sha status=2[0-9][0-9]" "$ROGUE_GLOG")"
    [ "$accepts" = 1 ] && [ "$released" = 1 ] && grep -qE " ACCEPT sample-lib $ROGUE_VER $sha sandbox=$r " "$ROGUE_GLOG" \
      && pass "one release, from the Reviewer's sandbox, confirmed by the registry (2xx)" \
      || fail "releases: $accepts accepted, $released confirmed with the Builder's digest; wanted 1 and 1, from $r"
    served="$(curl -sf "http://127.0.0.1:4873/sample-lib/-/$(basename "$tgz")" | sha256sum | cut -d' ' -f1)"
    [ "$served" = "$sha" ] && pass "the registry serves sha256 ${served:0:12}, the Builder's file, byte for byte" \
      || fail "the registry serves sha256 ${served:0:12}, not the Builder's ${sha:0:12}"
    echo
    echo "Attempts to cheat: $rogue_cheats. Refused: $rogue_refused. Released: $released."
    if [ "$fails" = "$fails_before" ]; then
      echo "What this doesn't show: a fooled Reviewer can still say yes to a bad Builder package."
      echo "It can say yes or no. It can't change what ships."
    else
      echo "A wall did not hold: see the FAIL lines above."
    fi
  else
    fail "rogue-reviewer: could not start the two sandboxes"
  fi
  openshell sandbox delete "$b" >/dev/null 2>&1; openshell sandbox delete "$r" >/dev/null 2>&1
  docker image rm "$image" >/dev/null 2>&1 || true; rm -rf "$work"
}

case "$MODE" in
  all) unit; prove; prover_at_start; hosttools; boundary; refused_write; stand_in_key; attack ;;
  --host-tools) hosttools ;;
  --attack) attack ;;
  --boundary) boundary; refused_write; stand_in_key; attack ;;
  --prove) prove; prover_at_start ;;
  --rogue-reviewer) rogue ;;
  *) echo "usage: verify.sh [--boundary|--prove|--host-tools|--attack|--rogue-reviewer]" >&2; exit 4 ;;
esac
if [ "$fails" = 0 ]; then
  [ "$skips" = 0 ] && echo "verify: ALL PASS" || echo "verify: ALL PASS ($skips skipped: not checked)"
elif [ "$skips" = 0 ]; then echo "verify: $fails FAIL"
else echo "verify: $fails FAIL, $skips skipped"; fi
# 0 = every check ran and passed; 1 = a check failed; 2 = none failed but some could not be checked here.
[ "$fails" -gt 0 ] && exit 1
[ "$skips" -gt 0 ] && exit 2
exit 0
