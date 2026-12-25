#!/bin/zsh
# Compila o SmoothScroll e instala direto em /Applications.
# A compilação acontece numa pasta temporária, que é apagada no fim:
# assim só existe UMA cópia do app no Mac (a instalada).
# Requer Command Line Tools:  xcode-select --install
set -euo pipefail
cd "$(dirname "$0")"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/SmoothScroll.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Ícone: gera o PNG se faltar e monta o .icns
[[ -f Icon/icon_1024.png ]] || swift Icon/make_icon.swift Icon/icon_1024.png
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

swiftc -O -target arm64-apple-macos13 \
  -framework Cocoa -framework ServiceManagement \
  Sources/*.swift -o "$APP/Contents/MacOS/SmoothScroll"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.smoothscroll</string>
  <key>CFBundleName</key><string>SmoothScroll</string>
  <key>CFBundleExecutable</key><string>SmoothScroll</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.3.1</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

# Com o certificado local, o macOS reconhece o app entre versões e mantém as
# permissões. Sem ele, assina ad-hoc (as permissões se perdem a cada build).
CERT="SmoothScroll Local Signing"
IDENTITY=$(security find-identity -p codesigning | awk -v n="\"$CERT\"" 'index($0, n) {print $2; exit}')
[[ -n "$IDENTITY" ]] || echo "Aviso: certificado \"$CERT\" não encontrado; assinando ad-hoc."
codesign --force --sign "${IDENTITY:--}" "$APP"

# Instala: fecha a versão aberta, substitui e abre de novo.
pkill -x SmoothScroll 2>/dev/null || true
rm -rf /Applications/SmoothScroll.app
ditto "$APP" /Applications/SmoothScroll.app
touch /Applications/SmoothScroll.app   # atualiza o ícone no Finder/Dock
open /Applications/SmoothScroll.app
echo "OK: instalado em /Applications/SmoothScroll.app"
