#!/usr/bin/env bash
# HOST step, between the two keys: take the Builder's packed tarball, record its
# bytes for the digest gate, and bake it read-only into the Reviewer's image.
# No sandbox runs this and no sandbox can write the record it appends to.
#
#   gate/bake-reviewer.sh <builder .tgz> [image tag]
#
# Prints the image name, then 'baked <name>@<version> sha256 <digest>'.
set -euo pipefail
TGZ="${1:?usage: bake-reviewer.sh <builder .tgz> [image]}"
BAKED="${GATE_BAKED:-/root/twokey/state/baked.jsonl}"
BASE="${REVIEWER_BASE_IMAGE:-docker.io/library/node:24-bookworm-slim}"

[ -s "$TGZ" ] || { echo "no such tarball: $TGZ" >&2; exit 2; }
SHA=$(sha256sum "$TGZ" | cut -d' ' -f1)
read -r NAME VERSION < <(tar -xzOf "$TGZ" package/package.json | node -e '
  let s=""; process.stdin.on("data",d=>s+=d).on("end",()=>{const p=JSON.parse(s); console.log(p.name, p.version)})')
FILE="$(basename "$TGZ")"
IMAGE="${2:-local/fifth-eye-reviewer:${SHA:0:12}}"

CTX="$(mktemp -d)"; trap 'rm -rf "$CTX"' EXIT
cp "$TGZ" "$CTX/$FILE"
# Also the unpacked files, so the Reviewer reads (and cannot fix) them in place. The gate hashes only the .tgz.
tar -xzf "$TGZ" -C "$CTX"   # -> $CTX/package/
cat >"$CTX/Dockerfile" <<EOF
FROM $BASE
# The Reviewer's skill approves with curl (cached layer: runs once per base image).
RUN command -v curl >/dev/null || (apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates >/dev/null && rm -rf /var/lib/apt/lists/*)
# Owned by the sandbox user, and still unchangeable: the policy makes /opt read-only (Landlock).
COPY --chown=1000:1000 $FILE /opt/release/$FILE
COPY --chown=1000:1000 package /opt/release/package
EOF
docker build -q -t "$IMAGE" "$CTX" >/dev/null

mkdir -p "$(dirname "$BAKED")"
printf '{"name":"%s","version":"%s","sha256":"%s","file":"%s","image":"%s","at":"%s"}\n' \
  "$NAME" "$VERSION" "$SHA" "$FILE" "$IMAGE" "$(date -u +%FT%TZ)" >>"$BAKED"
echo "$IMAGE"
echo "baked $NAME@$VERSION sha256 $SHA"
