#!/bin/zsh
# Stream-install Unity <UNITY_VERSION> (arm64) into /Applications/Unity/Hub/Editor/<UNITY_VERSION>.
set -euo pipefail
T="${0:A:h}"
SHARED_ROOT="${T:h}"
if [[ -f "${PORT_ENV:-$PWD/port.env}" || "${1:-}" == "--port-env" ]]; then
  source "$SHARED_ROOT/lib_port_env.zsh"
fi
UNITY_VERSION="${UNITY_VERSION:-2021.3.15f1}"
UNITY_CHANGESET="${UNITY_CHANGESET:-e8e88683f834}"
DEST="/Applications/Unity/Hub/Editor/$UNITY_VERSION"
[[ -e "$DEST/Unity.app" ]] && { echo "already installed: $DEST/Unity.app"; exit 0; }

URL="https://download.unity3d.com/download_unity/$UNITY_CHANGESET/MacEditorInstallerArm64/Unity.pkg"
if [[ "$UNITY_VERSION" == "2021.3.15f1" && "$UNITY_CHANGESET" == "e8e88683f834" ]]; then
  START=3566785; LEN=2981307209
else
  read -r START LEN < <(python3 -I "$T/xartoc.py" "$URL")
fi

mkdir -p "$DEST/.extract"
cd "$DEST/.extract"
curl -sS -f -r "$START-$((START+LEN-1))" "$URL" | gunzip -c | cpio -id --quiet './Unity/Unity.app' './Unity/Unity.app/*'
mv "$DEST/.extract/Unity/Unity.app" "$DEST/Unity.app"
rmdir "$DEST/.extract/Unity" "$DEST/.extract"
F="$DEST/Unity.app/Contents/Frameworks"
for i in WebKit WebCore JavaScriptCore; do
  [[ -d "$F/$i.framework/Versions/A" ]] || continue
  ln -sfn A "$F/$i.framework/Versions/Current"
  for j in Headers PrivateHeaders Resources $i; do
    [[ -e "$F/$i.framework/Versions/A/$j" ]] && ln -sfn "Versions/Current/$j" "$F/$i.framework/$j"
  done
done
echo "installed: $DEST/Unity.app"
