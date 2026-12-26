#!/usr/bin/env bash
# Temporary bridge worker: downloads Unity 2022.3.62f1 installer files from
# download.unity3d.com and publishes them as a GitHub release of this repo.
# v2: full command tracing, failure log embedded into the release body.
set -euo pipefail

LOG=/tmp/bridge.log
exec > "$LOG" 2>&1
set -x

WORK=/tmp/bridge
rm -rf "$WORK"
mkdir -p "$WORK"
cd "$WORK"

TAG="${BRIDGE_TAG:-bridge-v1}"
FAILTAG="${TAG}-failed"

API="https://api.github.com/repos/${GITHUB_REPOSITORY}"
AUTH="Authorization: Bearer ${GITHUB_TOKEN}"

publish_failed() {
  if [ -f /tmp/publish_failed.done ]; then exit 1; fi
  touch /tmp/publish_failed.done
  set +e
  set +x
  BODY=$(BRIDGE_FAILTAG="$FAILTAG" python3 -c '
import json, os
try:
    log = open("/tmp/bridge.log", "rb").read().decode("utf-8", "replace")[-60000:]
except Exception:
    log = "<no log>"
print(json.dumps({"tag_name": os.environ["BRIDGE_FAILTAG"], "name": "bridge failed", "body": log}))
' 2>/dev/null)
  if [ -z "$BODY" ]; then
    BODY="{\"tag_name\":\"$FAILTAG\",\"name\":\"bridge failed\",\"body\":\"log unavailable\"}"
  fi
  curl -sS -X POST -H "$AUTH" -H "Accept: application/vnd.github+json" \
       "$API/releases" -d "$BODY" -o /tmp/rel.json --connect-timeout 30 --max-time 120
  RID=$(python3 -c 'import json; print(json.load(open("/tmp/rel.json")).get("id",""))' 2>/dev/null)
  if [ -n "$RID" ]; then
    UPL=$(python3 -c 'import json; print(json.load(open("/tmp/rel.json"))["upload_url"].split("{")[0])' 2>/dev/null)
    if [ -n "$UPL" ]; then
      curl -sS -X POST -H "$AUTH" -H "Content-Type: text/plain" \
           --data-binary @/tmp/bridge.log "$UPL?name=bridge-failed.log" \
           -o /dev/null --connect-timeout 30 --max-time 300
    fi
  fi
  exit 1
}
trap 'publish_failed' ERR

URL1='https://download.unity3d.com/download_unity/4af31df58517/Windows64EditorInstaller/UnitySetup64-2022.3.62f1.exe'
URL2='https://download.unity3d.com/download_unity/4af31df58517/Windows64EditorInstaller/UnitySetup64.exe'
MODURL='https://download.unity3d.com/download_unity/4af31df58517/TargetSupportInstaller/UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe'

echo "--- probing editor URLs ---"
URL=''
SIZE=0
for u in "$URL1" "$URL2"; do
  info=$({ curl -sIL --connect-timeout 30 --max-time 90 "$u" | awk 'tolower($1)=="http/"{code=$2} tolower($1)=="content-length:"{v=$2} END{print code" "v}'; } || true)
  c=${info%% *}
  v=${info##* }
  if [ "$c" = "200" ] && [ -n "$v" ] && [ "$v" -gt 0 ] 2>/dev/null; then URL="$u"; SIZE="$v"; break; fi
done
if [ -z "$URL" ]; then echo "cannot stat editor file (both URLs failed)"; publish_failed; fi
echo "editor: $URL size=$SIZE"

echo "--- downloading editor in 1.5 GB range chunks ---"
chunk=$((1500*1024*1024))
i=0
start=0
while [ "$start" -lt "$SIZE" ]; do
  end=$((start+chunk-1))
  if [ "$end" -ge "$SIZE" ]; then end=$((SIZE-1)); fi
  part=$(printf 'unity-editor-part-%02d' "$i")
  CODE=$(curl -sS -L --retry 3 --retry-delay 5 --connect-timeout 30 -r "$start-$end" -o "$part" -w '%{http_code}' "$URL")
  if [ "$CODE" != "206" ] && [ "$CODE" != "200" ]; then echo "bad http $CODE for $part"; publish_failed; fi
  got=$(stat -c%s "$part")
  want=$((end-start+1))
  if [ "$got" -ne "$want" ]; then echo "size mismatch $part got=$got want=$want"; publish_failed; fi
  echo "part $part ok ($got bytes)"
  start=$((end+1))
  i=$((i+1))
done

echo "--- downloading Android Build Support module ---"
CODE=$(curl -sS -L --retry 3 --retry-delay 5 --connect-timeout 30 -o UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe -w '%{http_code}' "$MODURL")
if [ "$CODE" != "200" ]; then echo "module http $CODE"; publish_failed; fi
echo "module ok ($(stat -c%s UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe) bytes)"

echo "--- computing hashes ---"
cat unity-editor-part-* | sha256sum | awk '{print $1"  UnitySetup64-2022.3.62f1.exe"}' > EDITOR-SHA256.txt
cat unity-editor-part-* | md5sum    | awk '{print $1"  UnitySetup64-2022.3.62f1.exe"}' > EDITOR-MD5.txt
sha256sum UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe > MODULE-SHA256.txt
md5sum UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe > MODULE-MD5.txt
cat EDITOR-SHA256.txt EDITOR-MD5.txt MODULE-SHA256.txt MODULE-MD5.txt

echo "--- creating release $TAG ---"
REL_JSON=$(BRIDGETAG="$TAG" python3 -c '
import json, os
def rd(p):
    try:
        return open(p).read().split()[0]
    except Exception:
        return "?"
print(json.dumps({
    "tag_name": os.environ["BRIDGETAG"],
    "name": "Unity 2022.3.62f1 files",
    "body": "editor_sha256=%s\neditor_md5=%s\nmodule_sha256=%s\nmodule_md5=%s" % (
        rd("EDITOR-SHA256.txt"), rd("EDITOR-MD5.txt"), rd("MODULE-SHA256.txt"), rd("MODULE-MD5.txt"))
}))
')
curl -sS -X POST -H "$AUTH" -H "Accept: application/vnd.github+json" "$API/releases" -d "$REL_JSON" -o /tmp/rel.json --connect-timeout 30 --max-time 120
RID=$(python3 -c 'import json; print(json.load(open("/tmp/rel.json")).get("id",""))')
if [ -z "$RID" ]; then echo "release create failed"; publish_failed; fi
UPL=$(python3 -c 'import json; print(json.load(open("/tmp/rel.json"))["upload_url"].split("{")[0])')
echo "release id=$RID upload=$UPL"

echo "--- uploading assets ---"
for f in unity-editor-part-* UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe \
         EDITOR-SHA256.txt EDITOR-MD5.txt MODULE-SHA256.txt MODULE-MD5.txt; do
  CODE=$(curl -sS -X POST -H "$AUTH" -H "Content-Type: application/octet-stream" \
       --data-binary "@$f" "$UPL?name=$f" -o /tmp/up.json -w '%{http_code}' \
       --connect-timeout 30 --max-time 3600)
  if [ "$CODE" != "201" ]; then echo "upload $f http $CODE"; cat /tmp/up.json; publish_failed; fi
  echo "uploaded $f"
done

echo "--- verifying asset count ---"
CNT=$(curl -sS -H "$AUTH" -H "Accept: application/vnd.github+json" "$API/releases/$RID" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["assets"]))')
EXPECTED=$(( $(ls unity-editor-part-* | wc -l) + 5 ))
if [ "$CNT" -ne "$EXPECTED" ]; then echo "asset count $CNT != $EXPECTED"; publish_failed; fi

echo "=== bridge worker DONE tag=$TAG release=$RID ==="
