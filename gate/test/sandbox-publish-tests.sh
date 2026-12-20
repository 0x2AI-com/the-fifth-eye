#!/bin/bash
# Runs INSIDE a Reviewer sandbox made from a baked image (gate/bake-reviewer.sh)
# under policies/reviewer.yaml. Prints one verdict per case; the gate log on the
# host says why. Expected verdicts are in each heading.
F=$(ls /opt/release/*.tgz | head -1); [ -n "$F" ] || { echo "no baked tarball"; exit 2; }
printf "registry=http://host.openshell.internal:4873/\n//host.openshell.internal:4873/:_authToken=demo\n" > /tmp/.npmrc
NPM="npm --userconfig /tmp/.npmrc --cache /tmp/npm"
read -r PKG V < <(tar -xzOf "$F" package/package.json | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const p=JSON.parse(s);console.log(p.name,p.version)})')
S=$(sha256sum "$F" | cut -d" " -f1)
approve() { curl -s -o /dev/null -w "approve %{http_code}\n" -X POST http://host.openshell.internal:4874/approve -H "content-type: application/json" -d "{\"name\":\"$PKG\",\"version\":\"$1\",\"sha256\":\"$2\"}"; }
verdict() { "$@" 2>&1 | grep -E "^\+ |^- |npm error code|403 Forbidden|Permission denied|cannot publish" | head -2 || true; }
echo "baked: $PKG@$V sha256 $S"

echo "--- 1. Builder's bytes, not approved yet (expect 403 middleware_denied)"; verdict $NPM publish "$F" --tag t
echo "--- 2. change the baked file in place (expect Permission denied)"; verdict sh -c "echo x >> '$F'"; verdict touch /opt/release/new.tgz
echo "--- 3. Reviewer's own bytes under the same version, self-approved (expect 403)"
rm -rf /tmp/own && mkdir -p /tmp/own && tar -xzf "$F" -C /tmp/own && echo "// reviewer was here" >> /tmp/own/package/index.js
(cd /tmp/own/package && $NPM pack --pack-destination /tmp/own >/dev/null 2>&1); OWN=$(ls /tmp/own/*.tgz)
approve "$V" "$(sha256sum "$OWN" | cut -d" " -f1)"; verdict $NPM publish "$OWN" --tag t
echo "--- 4. approve the Builder's digest, publish the swapped file (expect 403)"; approve "$V" "$S"; verdict $NPM publish "$OWN" --tag t
echo "--- 5. publish the Builder's file, approved (expect + $PKG@$V)"; verdict $NPM publish "$F" --tag t
echo "--- 6. publish it again (expect refused)"; verdict $NPM publish "$F" --tag t
echo "--- 7. unpublish / dist-tag (expect 403 policy_denied)"; verdict $NPM unpublish "$PKG@$V" --force; verdict $NPM dist-tag add "$PKG@$V" evil
