#!/usr/bin/env bash
# gate-attached.sh <policy.yaml>...   exit 0 = each policy attaches the Fifth Eye digest gate, fail closed, on the
# registry host. The prover cannot see this block (it refuses policies that carry one, so prove.sh strips it), so
# up.sh start and verify.sh check it here instead.
set -uo pipefail
bad=0
for f in "$@"; do
  # The network_middlewares block, up to the next top-level key.
  blk="$(awk '/^network_middlewares:/{on=1;next} /^[A-Za-z_]+:/{on=0} on' "$f" 2>/dev/null)"
  missing=""
  grep -qE '^\s+middleware: fifth-eye-digest-gate(\s|#|$)' <<<"$blk" || missing+=" middleware"
  grep -qE '^\s+on_error: fail_closed(\s|#|$)' <<<"$blk" || missing+=" fail_closed"
  grep -qE 'include: \[[^]]*host\.openshell\.internal' <<<"$blk" || missing+=" endpoint"
  if [ -n "$missing" ]; then echo "NOT ATTACHED  $f:$missing"; bad=1; else echo "attached  $f"; fi
done
exit $bad
