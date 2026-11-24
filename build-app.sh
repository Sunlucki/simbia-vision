#!/bin/zsh
set -euo pipefail
swift build -c release
# The app is Simbia Vision (Simbia Captions before). Only its bundle id keeps the old name, so the settings and the
# disk access granted to it carry over; its folders in the Library are moved to the new name by the app (AppData).
APP_DIR="../Simbia Vision.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"
cp .build/release/SimbiaVision "$APP_DIR/Contents/MacOS/SimbiaVision"
# the engine inside the app too: a new workspace's .mcp.json points Claude at it
cp .build/release/simbia "$APP_DIR/Contents/MacOS/simbia"
cp Assets/AppIcon.png "$APP_DIR/Contents/Resources/AppIcon.png"
cp Assets/AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"
# the .simbia files' own icon in Finder (Assets/DocIcon.iconset -> iconutil)
cp Assets/SimbiaDocument.icns "$APP_DIR/Contents/Resources/SimbiaDocument.icns"
cp Assets/LogoWhite.mov "$APP_DIR/Contents/Resources/LogoWhite.mov"
cp Assets/LogoWhiteLoop.mov "$APP_DIR/Contents/Resources/LogoWhiteLoop.mov"
cp -R Assets/Fonts "$APP_DIR/Contents/Resources/Fonts"
# the 3D stage's low-poly people (Quaternius, CC0 — the licence lies with them)
if [ -d Assets/Models ]; then cp -R Assets/Models "$APP_DIR/Contents/Resources/Models"; fi
if [ -d Assets/Brand ]; then cp -R Assets/Brand "$APP_DIR/Contents/Resources/Brand"; fi
# The engine without the window, for Claude and scripts: Portable/bin/simbia
mkdir -p ../bin
cp .build/release/simbia ../bin/simbia
cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SimbiaVision</string>
<key>CFBundleIdentifier</key><string>local.simbia.captions</string>
<key>CFBundleName</key><string>Simbia Vision</string>
<key>CFBundleDisplayName</key><string>Simbia Vision</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>2.0</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>LSApplicationCategoryType</key><string>public.app-category.video</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleLocalizations</key><array><string>en</string><string>ru</string><string>fr</string></array>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>CFBundleDocumentTypes</key><array><dict>
  <key>CFBundleTypeName</key><string>Simbia Project</string>
  <key>CFBundleTypeRole</key><string>Editor</string>
  <key>CFBundleTypeIconFile</key><string>SimbiaDocument</string>
  <key>LSHandlerRank</key><string>Owner</string>
  <key>LSItemContentTypes</key><array><string>local.simbia.project</string></array>
</dict></array>
<key>UTExportedTypeDeclarations</key><array><dict>
  <key>UTTypeIdentifier</key><string>local.simbia.project</string>
  <key>UTTypeDescription</key><string>Simbia Project</string>
  <key>UTTypeIconFile</key><string>SimbiaDocument</string>
  <key>UTTypeConformsTo</key><array><string>public.json</string></array>
  <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>simbia</string></array></dict>
</dict></array>
</dict></plist>
PLIST
# Signed as one app (there is no developer certificate): the helper first, then the bundle with its resources,
# so a copy in /Applications opens as an ordinary app.
# With the local signing identity (Portable/Signing, its own keychain: nothing of the user's is touched) the app is the
# same app to macOS build after build, so the disk access granted once stays; without it, ad hoc as before.
SIGN_KEYCHAIN="$(cd .. && pwd)/Signing/simbia-signing.keychain-db"      # `security` wants the whole path
SIGN_ARGS=(--sign -)
if [ -f "$SIGN_KEYCHAIN" ] && security unlock-keychain -p simbia "$SIGN_KEYCHAIN" 2>/dev/null; then
  SIGN_ARGS=(--keychain "$SIGN_KEYCHAIN" --sign "Simbia Local Signing")
fi
codesign --force "${SIGN_ARGS[@]}" --identifier local.simbia.captions.simbia "$APP_DIR/Contents/MacOS/simbia" \
  || codesign --force --sign - --identifier local.simbia.captions.simbia "$APP_DIR/Contents/MacOS/simbia"
codesign --force "${SIGN_ARGS[@]}" --identifier local.simbia.captions "$APP_DIR" \
  || codesign --force --sign - --identifier local.simbia.captions "$APP_DIR"
# Register the document type with Launch Services so Finder and `open` route .simbia here.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" || true
echo "Created $APP_DIR"
