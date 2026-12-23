#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
APP="build/RoomyDisk.app"
# A universal app: Apple silicon (arm64) and Intel (x86_64), each built on its own and joined with lipo. An Apple
# silicon Mac builds the Intel half too, no Intel Mac needed. ROOMY_ARCHS=arm64 ./scripts/build-app.sh builds one, faster.
ARCHS="${ROOMY_ARCHS:-arm64 x86_64}"
# On CI, SwiftPM must not look in the keychain for github.com credentials when it downloads Sparkle: the self-hosted
# runner is a background service whose keychain is locked, and the lookup then fails the build ("Failed to find
# credentials for 'https://github.com' in keychain: status -25308"). Sparkle's download needs no credentials.
SWIFTPM_FLAGS=()
[[ "${CI:-}" == "true" ]] && SWIFTPM_FLAGS=(--disable-keychain)
BINARIES=()
WIDGET_BINARIES=()
for arch in $ARCHS; do
    swift build ${SWIFTPM_FLAGS[@]+"${SWIFTPM_FLAGS[@]}"} -c release --product Roomy --arch "$arch"
    swift build ${SWIFTPM_FLAGS[@]+"${SWIFTPM_FLAGS[@]}"} -c release --product RoomyWidget --arch "$arch"
    BINARIES+=("$(swift build ${SWIFTPM_FLAGS[@]+"${SWIFTPM_FLAGS[@]}"} -c release --arch "$arch" --show-bin-path)/Roomy")
    WIDGET_BINARIES+=("$(swift build ${SWIFTPM_FLAGS[@]+"${SWIFTPM_FLAGS[@]}"} -c release --arch "$arch" --show-bin-path)/RoomyWidget")
done
# The first architecture's build folder gives Sparkle (a universal framework) and the Shortcuts metadata inputs.
BIN_DIR="$(dirname "${BINARIES[0]}")"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
lipo -create "${BINARIES[@]}" -output "$APP/Contents/MacOS/RoomyDisk"
# Sparkle (automatic updates) ships inside the app; ditto keeps the framework's symlinks.
ditto "$BIN_DIR/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
if ! otool -l "$APP/Contents/MacOS/RoomyDisk" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/RoomyDisk"
fi
cp Resources/Info.plist "$APP/Contents/Info.plist"
# The desktop widget, an app extension: macOS finds it in PlugIns and offers it in the widget gallery.
WIDGET="$APP/Contents/PlugIns/RoomyWidget.appex"
mkdir -p "$WIDGET/Contents/MacOS"
lipo -create "${WIDGET_BINARIES[@]}" -output "$WIDGET/Contents/MacOS/RoomyWidget"
cp Resources/RoomyWidget-Info.plist "$WIDGET/Contents/Info.plist"
# The background check's launch agent: once a day it runs `RoomyDisk --background-check` from this bundle. The app
# registers it with SMAppService only when the person turns background checks on in Settings.
AGENT="$APP/Contents/Library/LaunchAgents/io.github.hoangtuanbs.Roomy.background.plist"
mkdir -p "$(dirname "$AGENT")"
cat > "$AGENT" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>io.github.hoangtuanbs.Roomy.background</string>
    <key>BundleProgram</key><string>Contents/MacOS/RoomyDisk</string>
    <key>ProgramArguments</key>
    <array>
        <string>RoomyDisk</string>
        <string>--background-check</string>
    </array>
    <key>StartInterval</key><integer>86400</integer>
    <key>ProcessType</key><string>Background</string>
    <key>LowPriorityIO</key><true/>
    <key>Nice</key><integer>10</integer>
</dict>
</plist>
PLIST
plutil -lint "$AGENT" > /dev/null
[[ -f Resources/AppIcon.icns ]] || swift scripts/make-icon.swift
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Translations: one <lang>.lproj folder per language, read by SwiftUI and AppKit from the main bundle.
# The widget is a bundle of its own, so it gets a copy: macOS reads its texts from its bundle, not the app's.
mkdir -p "$WIDGET/Contents/Resources"
for lproj in Localization/*.lproj; do
    [[ -d "$lproj" ]] && cp -R "$lproj" "$APP/Contents/Resources/" && cp -R "$lproj" "$WIDGET/Contents/Resources/"
done
printf 'APPL????' > "$APP/Contents/PkgInfo"
# The Shortcuts actions' metadata, which Xcode would make; never fails the build.
./scripts/app-intents-metadata.sh "$BIN_DIR" "$APP"
# Optional version stamping, used by the release workflow: VERSION=1.2.3 BUILD_NUMBER=42 ./scripts/build-app.sh
if [[ -n "${VERSION:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
fi
if [[ -n "${BUILD_NUMBER:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
fi
# The widget carries the app's version: macOS warns about, and may skip, an extension whose version differs.
for key in CFBundleShortVersionString CFBundleVersion; do
    /usr/libexec/PlistBuddy -c "Set :$key $(/usr/libexec/PlistBuddy -c "Print :$key" "$APP/Contents/Info.plist")" \
        "$WIDGET/Contents/Info.plist"
done
# The update key is added only by scripts/release.sh; without it the app never looks for updates.
if [[ -n "${SPARKLE_PUBLIC_KEY:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$APP/Contents/Info.plist"
fi
# Signing: ad hoc by default (local use only). SIGN_IDENTITY="Developer ID Application: …" signs for
# distribution with the hardened runtime, inside out as Sparkle's documentation describes.
IDENTITY="${SIGN_IDENTITY:--}"
# Local builds sign with your "Apple Development" certificate when the keychain has one. macOS remembers what
# you allowed (Full Disk Access, folders, Automation) by the app's signature: an ad hoc signature changes with every
# build, so each new build would ask for everything again. CI, and LOCAL_SIGN=adhoc, keep the ad hoc signature.
DEV_IDENTITY=""
if [[ "$IDENTITY" == "-" && -z "${CI:-}" && "${LOCAL_SIGN:-}" != "adhoc" ]]; then
    DEV_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/"Apple Development: / && !found { print $2; found = 1 }') || DEV_IDENTITY=""
fi
if [[ -n "$DEV_IDENTITY" ]]; then
    echo "Signing with $DEV_IDENTITY so macOS keeps its permissions across builds (LOCAL_SIGN=adhoc to skip)"
    codesign --force --deep --sign "$DEV_IDENTITY" "$APP/Contents/Frameworks/Sparkle.framework"
    codesign --force --sign "$DEV_IDENTITY" --entitlements Resources/RoomyWidget.entitlements "$WIDGET"
    codesign --force --sign "$DEV_IDENTITY" --identifier io.github.hoangtuanbs.Roomy "$APP"
elif [[ "$IDENTITY" == "-" ]]; then
    codesign --force --deep --sign - "$APP/Contents/Frameworks/Sparkle.framework"
    codesign --force --sign - --entitlements Resources/RoomyWidget.entitlements "$WIDGET"
    codesign --force --sign - --identifier io.github.hoangtuanbs.Roomy "$APP"
else
    SIGN=(codesign --force --timestamp --options runtime --sign "$IDENTITY")
    FW="$APP/Contents/Frameworks/Sparkle.framework"
    [[ -d "$FW/Versions/B/XPCServices/Installer.xpc" ]] && "${SIGN[@]}" "$FW/Versions/B/XPCServices/Installer.xpc"
    [[ -d "$FW/Versions/B/XPCServices/Downloader.xpc" ]] && \
        "${SIGN[@]}" --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
    "${SIGN[@]}" "$FW/Versions/B/Autoupdate"
    "${SIGN[@]}" "$FW/Versions/B/Updater.app"
    "${SIGN[@]}" "$FW"
    "${SIGN[@]}" --entitlements Resources/RoomyWidget.entitlements "$WIDGET"
    "${SIGN[@]}" --identifier io.github.hoangtuanbs.Roomy --entitlements Resources/RoomyDisk.entitlements "$APP"
fi
codesign --verify --deep --strict "$APP"
touch "$APP"
rm -f build/RoomyDisk.zip
ditto -c -k --keepParent "$APP" build/RoomyDisk.zip
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/RoomyDisk")) and build/RoomyDisk.zip"
if [[ "${1:-}" == "--install" ]]; then
    rm -rf /Applications/RoomyDisk.app
    cp -R "$APP" /Applications/RoomyDisk.app
fi
