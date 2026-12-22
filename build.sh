#!/bin/bash
# Builds Context.app. Needs only the Command Line Tools (swiftc) and Node for the
# one-off asset bundle — no Xcode.
set -euo pipefail

cd "$(dirname "$0")"
ROOT="$PWD"
APP="$ROOT/build/Context.app"
CONTENTS="$APP/Contents"
RES="$CONTENTS/Resources"
WEB="$RES/app"

VERSION="0.1.0"
BUILD_NUMBER="1"
BUNDLE_ID="com.timbode.context"
MIN_MACOS="14.0"

ESBUILD="$ROOT/node_modules/.bin/esbuild"
KATEX="$ROOT/node_modules/katex/dist"

if [ ! -x "$ESBUILD" ]; then
  echo "error: dependencies missing — run 'npm install' first" >&2
  exit 1
fi

# The macOS 27 SDK makes SwiftUI's @State a macro, and the Command Line Tools
# ship no plugin to expand it, so every @State fails to compile against it.
# Build against the macOS 26 SDK, which the same Tools install beside it, unless
# SDKROOT names another.
SDK="${SDKROOT:-$(xcrun --show-sdk-path)}"
if [ -z "${SDKROOT:-}" ] && [ "$(xcrun --show-sdk-version | cut -d. -f1)" -ge 27 ]; then
  SDK="$(dirname "$SDK")/MacOSX26.sdk"
  if [ ! -d "$SDK" ]; then
    echo "error: SwiftUI's @State does not compile against the macOS 27 SDK without" >&2
    echo "       Xcode, and there is no macOS 26 SDK at $SDK — set SDKROOT to one" >&2
    exit 1
  fi
fi

echo "==> Cleaning"
rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$WEB/katex/fonts"

echo "==> Bundling web assets"
"$ESBUILD" "$ROOT/Web/preview-entry.js" \
  --bundle --minify --format=iife --target=safari17 \
  --outfile="$WEB/preview.js" \
  --log-level=warning

cp "$ROOT/Web/index.html" "$ROOT/Web/style.css" "$WEB/"
cp "$KATEX/katex.min.css" "$WEB/katex/"
# woff2 only: WebKit prefers it and it is listed first in KaTeX's @font-face
# stacks, so shipping woff/ttf as well would just be dead weight.
cp "$KATEX"/fonts/*.woff2 "$WEB/katex/fonts/"

echo "==> Compiling Swift against $(basename "$(realpath "$SDK")")"
# -module-name matters here: swiftc otherwise names the module after the output
# binary, and a module called "Context" shadows the `Context` typealias that
# NSViewRepresentable gives every makeNSView(context:). Any module name that
# isn't also a type in this target will do.
swiftc -O -parse-as-library \
  -sdk "$SDK" \
  -module-name ContextReader \
  -target "arm64-apple-macos$MIN_MACOS" \
  -o "$CONTENTS/MacOS/Context" \
  "$ROOT"/Sources/*.swift

echo "==> Writing Info.plist"
cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Context</string>
  <key>CFBundleDisplayName</key><string>Context</string>
  <key>CFBundleExecutable</key><string>Context</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSSupportsAutomaticTermination</key><true/>
  <key>NSSupportsSuddenTermination</key><false/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Markdown Document</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <!-- Alternate, not Default: Context offers itself in "Open With" without
           quietly taking over every .md on the machine. -->
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>net.daringfireball.markdown</string>
        <string>public.plain-text</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST

if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
  echo "==> Adding icon"
  cp "$ROOT/Resources/AppIcon.icns" "$RES/AppIcon.icns"
fi

echo "==> Signing (ad-hoc)"
codesign --force --deep --sign - "$APP"

echo "==> Packaging"
# ditto, not zip: an app bundle carries extended attributes and a signature that
# plain zip does not preserve, and an archive that arrives with a broken seal is
# worse than none. Verified with `codesign --verify --deep --strict` after a
# round-trip.
ZIP="$ROOT/build/Context-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> Built $APP"
du -sh "$APP" | sed 's/^/    /'
du -h "$ZIP" | sed 's/^/    /'
