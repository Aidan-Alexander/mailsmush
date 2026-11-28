#!/bin/bash
# Builds MailSmush by copying source to /tmp (avoiding Google Drive node_modules overhead),
# running electron-packager there, then installing the result to /Applications.
# It closes MailSmush while it swaps the app, keeps your accounts signed in, and reopens it.
# Add --default-mail-app to also make it the app that opens email links (mailto:) from other apps.

set -e

DRIVE_SRC="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="/tmp/mailsmush_build"
# Where MailSmush keeps each account's sign-in (MAILSMUSH_PROFILE overrides it, for testing on a copy)
PROFILE="${MAILSMUSH_PROFILE:-$HOME/Library/Application Support/mailsmush}"
APP_BIN="/Applications/MailSmush.app/Contents/MacOS/MailSmush"

echo "==> Syncing source to $BUILD_DIR (excluding node_modules)..."
rsync -a --delete \
  --exclude='node_modules' \
  --exclude='dist' \
  "$DRIVE_SRC/" "$BUILD_DIR/"

# Their own app icon, if they chose one: images/custom-icon.png (a square PNG, kept out of git).
# Swapped in here in the build copy only, so the hedgehog files in the source stay as they are.
if [ -f "$BUILD_DIR/images/custom-icon.png" ]; then
  echo "==> Using your own app icon..."
  ICONSET="$BUILD_DIR/icon.iconset"
  rm -rf "$ICONSET"; mkdir "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$BUILD_DIR/images/custom-icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$BUILD_DIR/images/custom-icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$BUILD_DIR/images/icon.icns"
  sips -z 1024 1024 "$BUILD_DIR/images/custom-icon.png" --out "$BUILD_DIR/images/icon.png" >/dev/null
  rm -rf "$ICONSET"
fi

echo "==> Installing dependencies..."
cd "$BUILD_DIR"
npm install --prefer-offline 2>&1 | tail -5

echo "==> Building..."
npm run build 2>&1 | tail -10

WAS_RUNNING=false
if pgrep -f "$APP_BIN" >/dev/null; then
  WAS_RUNNING=true
  echo "==> Closing MailSmush while it's replaced..."
  osascript -e 'tell application "MailSmush" to quit' >/dev/null 2>&1 || true
  for i in $(seq 1 30); do pgrep -f "$APP_BIN" >/dev/null || break; sleep 1; done
  if pgrep -f "$APP_BIN" >/dev/null; then
    echo "MailSmush didn't close. Quit it (Cmd+Q), then run this again." >&2
    exit 1
  fi
fi

# Keep everyone signed in across big engine updates. A newer Electron deletes a cookie store that is
# too old for it to convert (Electron 45 can't convert one written by Electron 28), which signs every
# account out. So if the sign-ins are stored in an older format, convert them with Electron 38 first.
cookie_versions() {
  for db in "$PROFILE"/Partitions/*/Cookies; do
    [ -f "$db" ] || continue
    sqlite3 -readonly "file:$db?immutable=1" "select value from meta where key='version'" 2>/dev/null || echo 0
  done
}
if cookie_versions | awk '$1 < 24 { found = 1 } END { exit !found }'; then
  echo "==> Converting your sign-ins to the new format, so you stay signed in (one-off)..."
  BACKUP="$BUILD_DIR/profile-backup"
  rm -rf "$BACKUP"
  rsync -a --exclude='Cache' --exclude='Code Cache' --exclude='GPUCache' --exclude='Dawn*' \
    --exclude='CacheStorage' "$PROFILE/" "$BACKUP/"
  CONVERT_DIR="/tmp/mailsmush_convert"
  mkdir -p "$CONVERT_DIR"
  echo '{ "name": "mailsmush-convert", "private": true }' > "$CONVERT_DIR/package.json"
  cat > "$CONVERT_DIR/main.js" <<'EOF'
// Opens each account's cookie store once in Electron 38, which converts it to the format newer
// Electron versions read, then quits. No windows; nothing is sent anywhere.
const { app, session } = require('electron');
const fs = require('fs');
const path = require('path');
app.setPath('userData', process.env.MAILSMUSH_PROFILE);
if (app.dock) app.dock.hide();
app.whenReady().then(async () => {
  const partitions = path.join(process.env.MAILSMUSH_PROFILE, 'Partitions');
  for (const name of fs.readdirSync(partitions)) {
    if (!fs.existsSync(path.join(partitions, name, 'Cookies'))) continue;
    const s = session.fromPartition('persist:' + name);
    console.log(`    ${name}: ${(await s.cookies.get({})).length} cookies kept`);
    await s.cookies.flushStore();
  }
  setTimeout(() => app.quit(), 1500);
});
EOF
  (cd "$CONVERT_DIR" && npm install --prefer-offline --no-audit --no-fund electron@38.8.6 2>&1 | tail -1)
  ELECTRON_38="$(cd "$CONVERT_DIR" && node -p "require('electron')" 2>/dev/null || true)"
  if [ ! -x "$ELECTRON_38" ]; then
    (cd "$CONVERT_DIR" && node node_modules/electron/install.js)
    ELECTRON_38="$(cd "$CONVERT_DIR" && node -p "require('electron')")"
  fi
  MAILSMUSH_PROFILE="$PROFILE" "$ELECTRON_38" "$CONVERT_DIR/main.js" 2>/dev/null | grep 'cookies kept' || true
  if cookie_versions | awk '$1 < 24 { found = 1 } END { exit !found }'; then
    echo "Couldn't convert the sign-ins, so nothing was installed and your current MailSmush is unchanged." >&2
    rsync -a "$BACKUP/" "$PROFILE/"
    exit 1
  fi
fi

echo "==> Installing to /Applications..."
APP=$(ls -d "$BUILD_DIR"/dist/MailSmush-darwin-*/MailSmush.app | head -1)
rm -rf /Applications/MailSmush.app
cp -R "$APP" /Applications/MailSmush.app

echo "==> Patching Info.plist for mailto scheme..."
/usr/libexec/PlistBuddy -c "Delete :CFBundleURLTypes" /Applications/MailSmush.app/Contents/Info.plist 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes array" /Applications/MailSmush.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0 dict" /Applications/MailSmush.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLName string Email" /Applications/MailSmush.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" /Applications/MailSmush.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string mailto" /Applications/MailSmush.app/Contents/Info.plist

echo "==> Registering with LaunchServices..."
/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -f /Applications/MailSmush.app

if [ "${1:-}" = "--default-mail-app" ]; then
  echo "==> Setting as default mailto handler..."
  swift -e '
import AppKit
LSSetDefaultHandlerForURLScheme("mailto" as CFString, "com.electron.mailsmush" as CFString)
print("Done")
' 2>/dev/null
fi

if [ "$WAS_RUNNING" = true ]; then
  echo "==> Reopening MailSmush..."
  open /Applications/MailSmush.app
fi

echo ""
echo "✓ MailSmush built and installed successfully"
