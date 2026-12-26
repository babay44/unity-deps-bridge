#!/usr/bin/env bash
# Temporary bridge worker: downloads Unity 2022.3.62f1 installer files from
# download.unity3d.com and publishes them as a GitHub release of this repo.
set -euo pipefail

LOG=/tmp/bridge.log
exec >> "$LOG" 2>&1
echo "=== bridge worker start $(date -u) ==="

WORK=/tmp/bridge
rm -rf "$WORK"
mkdir -p "$WORK"
cd "$WORK"

API="https://api.github.com/repos/${GITHUB_REPOSITORY}"
AUTH="Authorization: Bearer ${GITHUB_TOKEN}"

fail() {
  echo "FAILED: $*"
  set +e
  RID=$(curl -s -X POST -H "$AUTH" -H "Accept: application/vnd.github+json" "$API/releases" \
        -d '{"tag_name":"bridge-failed","name":"bridge failed"}' | grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
  if [ -n "$RID" ]; then
    UPL=$(curl -s -H "$AUTH" -H "Accept: application/vnd.github+json" "$API/releases/$RID" \
          | grep -o '"upload_url":"[^"]*"' | cut -d'"' -f4 | sed 's/{?name,label}//')
    if [ -n "$UPL" ] && [ -f "$LOG" ]; then
      cp "$LOG" bridge-failed.log 2>/dev/null || true
      [ -f bridge-failed.log ] && curl -s -X POST -H "$AUTH" -H "Content-Type: text/plain" \
        --data-binary @bridge-failed.log "$UPL?name=bridge-failed.log" -o /dev/null || true
    fi
  fi
  exit 1
}
trap 'fail "script error near line $LINENO"' ERR

URL1='https://download.unity3d.com/download_unity/4af31df58517/Windows64EditorInstaller/UnitySetup64-2022.3.62f1.exe'
URL2='https://download.unity3d.com/download_unity/4af31df58517/Windows64EditorInstaller/UnitySetup64.exe'
MODURL='https://download.unity3d.com/download_unity/4af31df58517/TargetSupportInstaller/UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe'

echo "--- probing editor URL ---"
URL=''
SIZE=0
for u in "$URL1" "$URL2"; do
  info=$(curl -sIL --max-time 60 "$u" | awk 'tolower($1)=="http/"{code=$2} tolower($1)=="content-length:"{v=$2} END{print code" "v}')
  c=${info%% *}; v=${info##* }
  if [ "$c" = "200" ] && [ -n "$v" ] && [ "$v" -gt 0 ] 2>/dev/null; then URL="$u"; SIZE="$v"; break; fi
done
[ -n "$URL" ] || fail "cannot stat editor file (HEAD failed for both URLs)"
echo "editor: $URL size=$SIZE"

echo "--- downloading editor in 1.5 GB range chunks ---"
chunk=$((1500*1024*1024))
i=0; start=0
while [ "$start" -lt "$SIZE" ]; do
  end=$((start+chunk-1))
  if [ "$end" -ge "$SIZE" ]; then end=$((SIZE-1)); fi
  part=$(printf 'unity-editor-part-%02d' "$i")
  curl -fL --retry 3 --retry-delay 5 -r "$start-$end" -o "$part" "$URL"
  got=$(stat -c%s "$part"); want=$((end-start+1))
  [ "$got" -eq "$want" ] || fail "part size mismatch $part: got $got want $want"
  echo "part $part ok ($got bytes)"
  start=$((end+1)); i=$((i+1))
done

echo "--- downloading Android Build Support module ---"
curl -fL --retry 3 --retry-delay 5 -o UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe "$MODURL"
echo "module ok ($(stat -c%s UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe) bytes)"

echo "--- computing hashes ---"
cat unity-editor-part-* | sha256sum | awk '{print $1"  UnitySetup64-2022.3.62f1.exe"}' > EDITOR-SHA256.txt
cat unity-editor-part-* | md5sum    | awk '{print $1"  UnitySetup64-2022.3.62f1.exe"}' > EDITOR-MD5.txt
sha256sum UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe > MODULE-SHA256.txt
md5sum UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe > MODULE-MD5.txt
cat EDITOR-SHA256.txt EDITOR-MD5.txt MODULE-SHA256.txt MODULE-MD5.txt

echo "--- creating release bridge-v1 ---"
REL=$(curl -s -X POST -H "$AUTH" -H "Accept: application/vnd.github+json" "$API/releases" \
      -d '{"tag_name":"bridge-v1","name":"Unity 2022.3.62f1 files","body":"temporary bridge; will be deleted"}')
RID=$(echo "$REL" | grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
[ -n "$RID" ] || fail "release create failed: $REL"
UPL=$(echo "$REL" | grep -o '"upload_url":"[^"]*"' | cut -d'"' -f4 | sed 's/{?name,label}//')
echo "release id=$RID"

echo "--- uploading assets ---"
for f in unity-editor-part-* UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe \
         EDITOR-SHA256.txt EDITOR-MD5.txt MODULE-SHA256.txt MODULE-MD5.txt; do
  echo "uploading $f ..."
  curl -sS --max-time 1800 -X POST -H "$AUTH" -H "Content-Type: application/octet-stream" \
       --data-binary "@$f" "$UPL?name=$f" -o /dev/null || fail "upload $f failed"
done

echo "=== bridge worker DONE $(date -u) ==="
