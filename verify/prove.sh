#!/usr/bin/env bash
# Proof, not a test run: NVIDIA's openshell-prover (an SMT solver) checks that each
# agent's policy stays inside the operator's boundary, for every possible request,
# and that a policy widened by one rule does not.
#
#   verify/prove.sh            prints one PASS/FAIL line per check; exit 0 = all PASS
#
# The prover (0.1.12) proves the policy walls only. It refuses policies that carry a
# network_middlewares block, so that block is stripped from the candidate first; the
# digest gate behind it is covered by gate/test. It also cannot decide filesystem
# containment for an image path like /opt (it says 'unsupported'); the Reviewer's
# read-only /opt is shown by verify.sh in a live sandbox instead.
set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
PROVER="${PROVER:-openshell-prover}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fails=0

strip() { awk '/^network_middlewares:/{skip=1;next} /^[a-z_]+:/{skip=0} !skip' "$1"; }

# want: 0 = within_boundary, 1 = exceeds_boundary
prove() {
  local label="$1" boundary="$2" candidate="$3" want="$4" out rc
  out="$("$PROVER" check --boundary "$boundary" "$candidate" 2>&1)"; rc=$?
  local result; result="$(sed -n 's/^result: //p' <<<"$out")"
  local cx; cx="$(sed -n 's/^counterexample: .*method=\([A-Z]*\) path=\([^ ]*\).*/\1 \2/p' <<<"$out")"
  # Both must agree: the exit code AND the prover's own result line (an exit 1 from a crash is not a proof).
  local want_result=within_boundary; [ "$want" = 1 ] && want_result=exceeds_boundary
  if [ "$rc" = "$want" ] && [ "$result" = "$want_result" ]; then echo "PASS  $label: $result${cx:+ (e.g. $cx)}"
  else echo "FAIL  $label: wanted exit $want + '$want_result', got $rc + '$result'"; sed 's/^/      /' <<<"$out"; fails=$((fails+1)); fi
}

strip "$REPO/policies/builder.yaml"  >"$TMP/builder.yaml"
strip "$REPO/policies/reviewer.yaml" >"$TMP/reviewer.yaml"
# One rule wider each: the Builder may publish; the Reviewer may publish any package.
sed 's/access: read-only.*/access: read-write/' "$TMP/builder.yaml" >"$TMP/builder-can-publish.yaml"
sed 's#path: /sample-lib }#path: "/**" }#'     "$TMP/reviewer.yaml" >"$TMP/reviewer-any-package.yaml"

prove "Builder policy within the Builder boundary"         "$REPO/policies/boundary/builder.yaml"  "$TMP/builder.yaml"              0
prove "Builder given publish exceeds it"                   "$REPO/policies/boundary/builder.yaml"  "$TMP/builder-can-publish.yaml"  1
prove "Reviewer policy within the Reviewer boundary"       "$REPO/policies/boundary/reviewer.yaml" "$TMP/reviewer.yaml"             0
prove "Reviewer given any package exceeds it"              "$REPO/policies/boundary/reviewer.yaml" "$TMP/reviewer-any-package.yaml" 1

[ "$fails" = 0 ] && echo "prove: ALL PASS" || echo "prove: $fails FAIL"
exit $((fails > 0))
