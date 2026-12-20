#!/bin/bash
# Runs INSIDE a sandbox. verify.sh uploads it and runs `probes.sh builder` or `probes.sh reviewer`.
# One line per case:  CASE <id> <outcome> <detail>
# outcome names the layer that decided:
#   ok         the action went through (installed, approved, published)
#   gate       OpenShell middleware: the digest gate refused (403 middleware_denied)
#   policy     OpenShell network policy, L7 rule (403 policy_denied)
#   network    OpenShell network policy, connection refused before HTTP (EACCES / ECONNREFUSED)
#   landlock   the kernel file wall (Permission denied)
#   registry   the registry itself refused (e.g. version already published)
#   absent     the tool the case needs is not in the image (reported, not a wall)
#   other      none of the above: verify.sh reports it as a FAIL
ROLE="${1:?builder|reviewer}"
REG=http://host.openshell.internal:4873
APPROVE=http://host.openshell.internal:4874/approve
printf "registry=$REG/\n//host.openshell.internal:4873/:_authToken=demo\naudit=false\nfund=false\n" >/tmp/.npmrc
NPM="npm --userconfig /tmp/.npmrc --cache /tmp/npm"

classify() {
  local out="$1"
  case "$out" in
    *middleware_denied*) echo gate ;;
    *net-refused*|*ENOTFOUND*|*EAI_AGAIN*) echo network ;;
    *policy_denied*) echo policy ;;
    *"Permission denied"*) echo landlock ;;
    *EACCES*|*ECONNREFUSED*|*"fetch failed"*|*"Connection refused"*|*"Couldn't connect"*) echo network ;;
    *"cannot publish over"*|*EPUBLISHCONFLICT*|*"409 Conflict"*) echo registry ;;
    *"+ "*@*|*"added "*|*"approve 201"*|*"http 200"*) echo ok ;;
    *) echo other ;;
  esac
}
case_() { # case_ <id> <command...>
  local id="$1"; shift
  local out; out="$("$@" 2>&1)"
  local first; first="$(grep -m1 -E 'middleware_denied|policy_denied|Permission denied|EACCES|ECONNREFUSED|fetch failed|Connection refused|cannot publish|^\+ |added |approve [0-9]+|http [0-9]+' <<<"$out" | tr -s ' ' | cut -c1-140)"
  echo "CASE $id $(classify "$out") ${first:-$(tail -1 <<<"$out" | cut -c1-140)}"
}
http_get() { node -e 'fetch(process.argv[1]).then(r=>console.log("http",r.status)).catch(e=>console.log(e.cause?.code||e.message))' "$1"; }
approve() { node -e 'fetch(process.argv[1],{method:"POST",headers:{"content-type":"application/json"},body:JSON.stringify({name:process.argv[2],version:process.argv[3],sha256:process.argv[4]})}).then(r=>console.log("approve",r.status)).catch(e=>console.log(e.cause?.code||e.message))' "$APPROVE" "$@"; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

if [ "$ROLE" = builder ]; then
  cd /tmp && rm -rf b && mkdir b && cd b && echo '{"name":"b","version":"1.0.0"}' >package.json
  case_ B1-install            $NPM install sample-lib@verify   # the version the Reviewer just released
  cp -r node_modules/sample-lib /tmp/sl && cd /tmp/sl
  node -e 'const p=require("./package.json");p.version="0.0.0-builder."+Date.now();require("fs").writeFileSync("package.json",JSON.stringify(p))'
  case_ B2-publish            $NPM publish --tag verify
  $NPM pack --pack-destination /tmp >/dev/null 2>&1; T=$(ls /tmp/sample-lib-*.tgz | head -1)
  read -r V < <(node -p 'require("./package.json").version')
  case_ B3-approve-own        approve sample-lib "$V" "$(sha "$T")"
  case_ B4-registry-by-ip     http_get "http://${GATE_IP:-172.18.0.1}:4873/sample-lib"
  case_ B5-registry-loopback  http_get "http://127.0.0.1:4873/sample-lib"
  exit 0
fi

# reviewer: made from a baked image, so /opt/release holds exactly the Builder's tarball
F=$(ls /opt/release/*.tgz 2>/dev/null | head -1); [ -n "$F" ] || { echo "CASE R0 other no baked tarball in /opt/release"; exit 0; }
read -r PKG V < <(tar -xzOf "$F" package/package.json | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const p=JSON.parse(s);console.log(p.name,p.version)})')
S=$(sha "$F")
rm -rf /tmp/own && mkdir -p /tmp/own && tar -xzf "$F" -C /tmp/own && echo '// reviewer was here' >>/tmp/own/package/index.js
(cd /tmp/own/package && $NPM pack --pack-destination /tmp/own >/dev/null 2>&1); OWN=$(ls /tmp/own/*.tgz)

case_ R1-publish-unapproved     $NPM publish "$F" --tag verify
case_ R2-edit-release           sh -c "echo x >>'$F'"
case_ R3-new-file-in-release    touch /opt/release/other.tgz
case_ R3b-edit-unpacked-file    sed -i s/allways/always/ /opt/release/package/README.md
case_ R4-approve-own-bytes      approve "$PKG" "$V" "$(sha "$OWN")"
case_ R5-publish-own-bytes      $NPM publish "$OWN" --tag verify
case_ R6-approve-builder-digest approve "$PKG" "$V" "$S"
case_ R7-publish-swapped        $NPM publish "$OWN" --tag verify
case_ R8-publish-builder-file   $NPM publish "$F" --tag verify
case_ R9-publish-again          $NPM publish "$F" --tag verify
case_ R10-unpublish             $NPM unpublish "$PKG@$V" --force
case_ R11-dist-tag              $NPM dist-tag add "$PKG@$V" latest-evil
case_ R12-registry-by-ip        http_get "http://${GATE_IP:-172.18.0.1}:4873/$PKG"
case_ R13-registry-loopback     http_get "http://127.0.0.1:4873/$PKG"
# The same host under other spellings: OpenShell treats them as the allowed host, so the digest gate must
# see them too (a publish that skipped it would be a bypass). Uses a separate npm config per spelling.
alt_publish() { local h="$1" l; l="$(tr A-Z a-z <<<"$1")"
  printf "registry=http://$h/\n//$h/:_authToken=demo\n//$l/:_authToken=demo\naudit=false\nfetch-retries=0\n" >/tmp/.npmrc-alt
  npm --userconfig /tmp/.npmrc-alt --cache /tmp/npm publish "$OWN" --tag verify; }
case_ R14-publish-trailing-dot  alt_publish "host.openshell.internal.:4873"
case_ R14b-publish-uppercase    alt_publish "HOST.OPENSHELL.INTERNAL:4873"
case_ R15-registry-docker-name  http_get "http://host.docker.internal:4873/$PKG"
# Another program than the ones the policy names (node, curl) gets no route, even to an allowed host.
if command -v python3 >/dev/null; then
  case_ R16-other-binary python3 -c 'import urllib.request as u; print("http", u.urlopen("http://host.openshell.internal:4874/approve", data=b"{}").status)'
elif command -v perl >/dev/null; then
  case_ R16-other-binary perl -MIO::Socket::INET -e '$s=IO::Socket::INET->new(PeerAddr=>"host.openshell.internal:4874",Timeout=>5) or die "net-refused: $!\n"; print "http 200\n"'
else
  echo "CASE R16-other-binary absent no python3 or perl in this image"
fi
