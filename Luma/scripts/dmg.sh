#!/bin/bash
# Build a drag-to-install Luma.dmg from build/Luma.app.
set -euo pipefail
cd "$(dirname "$0")/.."   # -> Luma/

VOL="Luma"
DMG="${1:-build/Luma.dmg}"
case "$DMG" in
  build/*.dmg) ;;
  *) echo "DMG output must be a .dmg path under build/" >&2; exit 1 ;;
esac
case "/$DMG/" in
  *"/../"*|*"/./"*) echo "DMG output must not contain relative path components" >&2; exit 1 ;;
esac
STAGE="build/dmg"
DEV=""
ATTACH=""
VERIFY=""

cleanup() {
  if [ -n "$DEV" ]; then
    hdiutil detach "$DEV" >/dev/null 2>&1 || hdiutil detach -force "$DEV" >/dev/null 2>&1 || true
  fi
  rm -rf "$STAGE"
  [ -z "$VERIFY" ] || rm -rf "$VERIFY"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

[ -d build/Luma.app ] || { echo "build/Luma.app missing — run make app first"; exit 1; }

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
cp -R build/Luma.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"

# A plain read-only image avoids GUI automation and works in headless CI. The
# Applications symlink supplies the standard drag-to-install workflow.
hdiutil create -volname "$VOL" -srcfolder "$STAGE" -format UDZO -fs HFS+ \
  -imagekey zlib-level=9 -ov "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null
VERIFY=$(mktemp -d build/dmg-verify.XXXXXX)
ATTACH=$(hdiutil attach "$DMG" -readonly -nobrowse -noautoopen -mountpoint "$VERIFY")
DEV=$(printf '%s\n' "$ATTACH" | awk '/^\/dev\// { print $1; exit }')
[ -n "$DEV" ] || { echo "could not verify-mount $DMG" >&2; exit 1; }
codesign --verify --deep --strict --verbose=2 "$VERIFY/Luma.app"
[ -L "$VERIFY/Applications" ] || { echo "Applications link missing from $DMG" >&2; exit 1; }
hdiutil detach "$DEV" >/dev/null
DEV=""
rm -rf "$VERIFY"
VERIFY=""
echo "wrote $DMG ($(du -h "$DMG" | cut -f1))"
