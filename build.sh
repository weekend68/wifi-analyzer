#!/bin/bash
# Bygger WiFiAnalyzer.app från WiFiAnalyzer.swift
# Kör: bash build.sh
# Kräver: Xcode Command Line Tools  (xcode-select --install)

set -e
APP="WiFiAnalyzer.app"
BIN="$APP/Contents/MacOS/WiFiAnalyzer"

# Verify swiftc is available
if ! command -v swiftc &>/dev/null; then
    echo "Fel: swiftc hittades inte."
    echo "Installera Xcode Command Line Tools:  xcode-select --install"
    exit 1
fi

echo "Bygger $APP …"

# Create bundle structure
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"

# Compile
swiftc -framework Cocoa -framework CoreWLAN -framework CoreLocation \
       -framework UserNotifications \
       -O \
       WiFiAnalyzer.swift \
       -o "$BIN"

# Copy plist and PkgInfo
cp Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

chmod +x "$BIN"

# Ad-hoc code sign with entitlements.
# Without this the app never appears in System Settings → Location Services.
echo "Signerar med entitlements …"
codesign --force --deep --sign - \
         --entitlements entitlements.plist \
         "$APP"

echo ""
echo "Klart!  →  $APP"
echo ""
echo "Starta appen:"
echo "  open $APP"
echo ""
echo "Första gången kan macOS blockera den. Lös det med:"
echo "  Systeminställningar → Integritet och säkerhet → 'Öppna ändå'"
echo ""
echo "Appen ber om platstillstånd direkt vid start."
