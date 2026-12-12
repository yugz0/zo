#!/bin/zsh
# Compile Hey Zo et assemble build/Hey Zo.app (sans Xcode projet, juste SwiftPM).
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --arch arm64
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"

APP="build/Hey Zo.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/HeyZo" "$APP/Contents/MacOS/HeyZo"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp -R Resources/Fonts "$APP/Contents/Resources/Fonts" # Patrick Hand (OFL) pour les cartes

# Assistant du trousseau : compilé et signé UNE fois, puis recopié tel quel (mêmes octets, même empreinte),
# pour que l'autorisation du trousseau survive aux recompilations de l'app. Recompilé seulement si sa source change.
HELPER_SRC="Helpers/heyzo-keys/main.swift"
HELPER="build/helper-cache/heyzo-keys-$(shasum -a 256 "$HELPER_SRC" | cut -c1-16)"
if [[ ! -x "$HELPER" ]]; then
  mkdir -p build/helper-cache
  swiftc -O "$HELPER_SRC" -o "$HELPER"
  if security find-identity -p codesigning 2>/dev/null | grep -q "Hey Zo Dev"; then
    codesign --force --sign "Hey Zo Dev" --identifier com.enzo.heyzo.keys "$HELPER"
  else
    codesign --force --sign - --identifier com.enzo.heyzo.keys "$HELPER"
  fi
  echo "Assistant du trousseau compilé : $HELPER"
fi
cp -p "$HELPER" "$APP/Contents/MacOS/heyzo-keys"

# Signature stable si le certificat local « Hey Zo Dev » existe (les permissions macOS survivent
# alors aux recompilations). Sinon signature ad hoc : il faudra réautoriser après chaque build.
if security find-identity -p codesigning 2>/dev/null | grep -q "Hey Zo Dev"; then
  codesign --force --sign "Hey Zo Dev" --identifier com.enzo.heyzo "$APP"
  echo "Signé avec Hey Zo Dev"
else
  codesign --force --sign - --identifier com.enzo.heyzo "$APP"
  echo "Signé ad hoc (permissions à redonner après chaque build)"
fi
echo "OK : $APP"
