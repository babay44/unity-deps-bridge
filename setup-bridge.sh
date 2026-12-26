#!/usr/bin/env bash
# Temporary bridge worker: downloads Unity 2022.3.62f1 installer files from
# download.unity3d.com and publishes them as a GitHub release of this repo.
# v4: fixed HTTP status parsing (HTTP/2 + CRLF), token redaction in logs,
# fixed asset counting. No python3 dependency.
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

publish_failed() {
  if [ -f /tmp/publish_failed.done ]; then exit 1; fi
  touch /tmp/publish_failed.done
  set +e
  set +x
  AUTH="Authorization: Bearer ${GITHUB_TOKEN}"
  log=$(tail -c 60000 "$LOG" 2>/dev/null)
  log=$(printf '%s' "$log" | sed -E 's/gh[uo]_[A-Za-z0-9]+/***REDACTED***/g; s/ghp_[A-Za-z0-9]+/***REDACTED***/g; s/github_pat_[A-Za-z0-9]+/***REDACTED***/g')
  log=$(printf '%s' "$log" | tr -d '\001-\010\013\014\016-\037')
  s="$log"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  BODY="{\"tag_name\":\"$FAILTAG\",\"name\":\"bridge failed\",\"body\":\"$s\"}"
  curl -sS -X POST -H "$AUTH" -H "Accept: application/vnd.github+json" \
       "$API/releases" -d "$BODY" -o /tmp/rel.json --connect-timeout 30 --max-time 120
  curl -sS -H "$AUTH" -H "Accept: application/vnd.github+json" \
       "$API/releases/tags/$FAILTAG" -o /tmp/rel2.json --connect-timeout 30 --max-time 60
  RID=$(grep -oE '"id":[[:space:]]*[0-9]+' /tmp/rel2.json | head -1 | grep -oE '[0-9]+')
  if [ -n "$RID" ]; then
    UPL=$(grep -oE '"upload_url":[[:space:]]*"[^"]+"' /tmp/rel2.json | head -1 | grep -oE 'https://[^"]+' | sed 's/{?name,label}//')
    if [ -n "$UPL" ]; then
      printf '%s' "$log" > /tmp/bridge-failed-redacted.log
      curl -sS -X POST -H "$AUTH" -H "Content-Type: text/plain" \
           --data-binary @/tmp/bridge-failed-redacted.log "$UPL?name=bridge-failed.log" \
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
  info=$({ curl -sIL --connect-timeout 30 --max-time 90 "$u" | awk '{gsub(/\r/,"")} tolower($1) ~ /^http\//{code=$2} tolower($1)=="content-length:"{v=$2} END{print code" "v}'; } || true)
  c=${info%% *}
  v=${info##* }
  if [ "$c" = "200" ] && [ -n "$v" ] && [ "$v" -gt 0 ] 2>/dev/null; then URL="$u"; SIZE="$v"; break; fi
done
if [ -z "$URL" ]; then echo "cannot stat editor file (both URLs failed)"; publish_failed; fi
echo "editor: $URL size=$SIZE"

echo "--- downloading editor in 1.5 GB range chunks ---"
download_parts() {
  chunk=$((1500*1024*1024))
  i=0
  start=0
  while [ "$start" -lt "$SIZE" ]; do
    end=$((start+chunk-1))
    if [ "$end" -ge "$SIZE" ]; then end=$((SIZE-1)); fi
    part=$(printf 'unity-editor-part-%02d' "$i")
    CODE=$(curl -sS -L --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 30 -r "$start-$end" -o "$part" -w '%{http_code}' "$URL") || true
    got=$(stat -c%s "$part" 2>/dev/null || echo 0)
    want=$((end-start+1))
    if [ "$got" -eq "$want" ]; then
      echo "part $part ok ($got bytes, http $CODE)"
      start=$((end+1))
      i=$((i+1))
    else
      echo "part $part FAILED (http $CODE got=$got want=$want)"
      return 1
    fi
  done
  return 0
}
if ! download_parts; then
  echo "range download failed; falling back to whole file"
  rm -f unity-editor-part-*
  CODE=$(curl -sS -L --retry 3 --retry-delay 5 --retry-all-errors --connect-timeout 30 -o editor.whole -w '%{http_code}' "$URL") || true
  if [ "$CODE" != "200" ]; then echo "whole download http $CODE"; publish_failed; fi
  split -b 1500M -d editor.whole unity-editor-part-
  rm -f editor.whole
fi
ls -la unity-editor-part-*

echo "--- downloading Android Build Support module ---"
CODE=$(curl -sS -L --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 30 -o UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe -w '%{http_code}' "$MODURL") || true
if [ "$CODE" != "200" ]; then echo "module http $CODE"; publish_failed; fi
echo "module ok ($(stat -c%s UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe) bytes)"

echo "--- computing hashes ---"
cat unity-editor-part-* | sha256sum | awk '{print $1"  UnitySetup64-2022.3.62f1.exe"}' > EDITOR-SHA256.txt
cat unity-editor-part-* | md5sum    | awk '{print $1"  UnitySetup64-2022.3.62f1.exe"}' > EDITOR-MD5.txt
sha256sum UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe > MODULE-SHA256.txt
md5sum UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe > MODULE-MD5.txt
cat EDITOR-SHA256.txt EDITOR-MD5.txt MODULE-SHA256.txt MODULE-MD5.txt

echo "--- creating release $TAG ---"
ESHA=$(awk '{print $1}' EDITOR-SHA256.txt)
EMD5=$(awk '{print $1}' EDITOR-MD5.txt)
MSHA=$(awk '{print $1}' MODULE-SHA256.txt)
MMD5=$(awk '{print $1}' MODULE-MD5.txt)
REL_BODY="{\"tag_name\":\"$TAG\",\"name\":\"Unity 2022.3.62f1 files\",\"body\":\"editor_sha256=$ESHA\neditor_md5=$EMD5\nmodule_sha256=$MSHA\nmodule_md5=$MMD5\"}"
AUTH="Authorization: Bearer ${GITHUB_TOKEN}"
CODE=$(curl -sS -o /tmp/rel.json -w '%{http_code}' -X POST -H "$AUTH" -H "Accept: application/vnd.github+json" "$API/releases" -d "$REL_BODY" --connect-timeout 30 --max-time 120) || true
curl -sS -H "$AUTH" -H "Accept: application/vnd.github+json" "$API/releases/tags/$TAG" -o /tmp/rel2.json --connect-timeout 30 --max-time 60
RID=$(grep -oE '"id":[[:space:]]*[0-9]+' /tmp/rel2.json | head -1 | grep -oE '[0-9]+')
if [ -z "$RID" ]; then echo "release create failed (http $CODE)"; cat /tmp/rel.json; cat /tmp/rel2.json; publish_failed; fi
UPL=$(grep -oE '"upload_url":[[:space:]]*"[^"]+"' /tmp/rel2.json | head -1 | grep -oE 'https://[^"]+' | sed 's/{?name,label}//')
echo "release id=$RID upload=$UPL"

echo "--- uploading assets ---"
for f in unity-editor-part-* UnitySetup-Android-Support-for-Editor-2022.3.62f1.exe \
         EDITOR-SHA256.txt EDITOR-MD5.txt MODULE-SHA256.txt MODULE-MD5.txt; do
  CODE=$(curl -sS -X POST -H "$AUTH" -H "Content-Type: application/octet-stream" \
       -T "$f" "$UPL?name=$f" -o /tmp/up.json -w '%{http_code}' \
       --connect-timeout 30 --max-time 3600) || true
  if [ "$CODE" != "201" ]; then echo "upload $f http $CODE"; cat /tmp/up.json; publish_failed; fi
  echo "uploaded $f"
done

echo "--- verifying asset count ---"
CNT=$(curl -sS -H "$AUTH" -H "Accept: application/vnd.github+json" "$API/releases/tags/$TAG" | grep -o '"browser_download_url"' | wc -l)
EXPECTED=$(( $(ls unity-editor-part-* | wc -l) + 5 ))
if [ "$CNT" -ne "$EXPECTED" ]; then echo "asset count $CNT != $EXPECTED"; publish_failed; fi

echo "=== bridge worker DONE tag=$TAG release=$RID ==="
