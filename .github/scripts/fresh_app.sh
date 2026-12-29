#!/usr/bin/env bash
# What somebody who installs the package gets: the example's Dart code in a
# brand-new app. The platform folders are created by the Flutter that is in
# PATH, the README's steps are applied to them, and the dependencies are
# resolved anew. Every complete code sample of the README and the skills is
# compiled in it and the sample tests are run.
#
#   fresh_app.sh android
#   fresh_app.sh ios cocoapods|swiftpm
#
# The app is left in $RUNNER_TEMP/mesh_fresh_<platform>[_<packages>], built,
# for the device tests that follow.
set -euo pipefail

platform="$1"
ios_packages="${2:-}"
repo="$(cd "$(dirname "$0")/../.." && pwd)"
app="${RUNNER_TEMP:-/tmp}/mesh_fresh_${platform}${ios_packages:+_$ios_packages}"

if [ "$platform" = ios ]; then
  # An older Flutter may not know the setting: then CocoaPods is all it has.
  if [ "$ios_packages" = swiftpm ]; then
    flutter config --enable-swift-package-manager
  else
    flutter config --no-enable-swift-package-manager || true
  fi
fi

# The example without its platform folders, lockfile and build output.
rm -rf "$app"
mkdir -p "$app"
cp -R "$repo/example/lib" "$repo/example/test" "$repo/example/integration_test" "$app/"
cp "$repo/example/pubspec.yaml" "$repo/example/analysis_options.yaml" "$app/"
python3 - "$app/pubspec.yaml" "$repo" <<'PY'
import pathlib, sys
pubspec, repo = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).resolve()
text = pubspec.read_text(encoding="utf-8")
assert text.count("path: ../") == 1
pubspec.write_text(text.replace("path: ../", f"path: {repo.as_posix()}"), encoding="utf-8")
PY
cd "$app"
flutter create --platforms=android,ios --org com.fluttermeshnetwork \
  --project-name flutter_mesh_network_example . >/dev/null
python3 "$repo/.github/scripts/extract_samples.py" "$repo" .

# README, Android: the two steps.
gradle=android/app/build.gradle.kts
[ -f "$gradle" ] || gradle=android/app/build.gradle
sed -i.bak -E 's/minSdk(Version)?[ =]+flutter\.minSdkVersion/minSdk = 26/' "$gradle"
grep -q 'minSdk = 26' "$gradle"
manifest=android/app/src/main/AndroidManifest.xml
python3 - "$manifest" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
line = '<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />'
head, sep, tail = text.partition(">")  # the end of the <manifest ...> tag
path.write_text(f"{head}{sep}\n    {line}{tail}", encoding="utf-8")
PY
grep -q ACCESS_FINE_LOCATION "$manifest"

# README, iOS: the two Info.plist entries.
python3 - ios/Runner/Info.plist <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    plist = plistlib.load(f)
plist["NSBluetoothAlwaysUsageDescription"] = "Finds and messages nearby devices without internet."
plist["UIBackgroundModes"] = ["bluetooth-central", "bluetooth-peripheral"]
with open(sys.argv[1], "wb") as f:
    plistlib.dump(plist, f)
PY

flutter pub get
# Errors only: an app template's lints differ from one Flutter to the next.
flutter analyze --no-fatal-infos --no-fatal-warnings
flutter test

if [ "$platform" = android ]; then
  # Maven Central now and then answers 429 to a runner that fetches anew.
  log="$app/build.log"
  for attempt in 1 2 3; do
    if flutter build apk --debug 2>&1 | tee "$log"; then break; fi
    [ "$attempt" = 3 ] && exit 1
    sleep 60
  done
  # No warning may name this plugin: about the Kotlin Gradle plugin, the
  # SDK to compile against, or anything else.
  if grep -n 'flutter_mesh_network' "$log" | grep -v 'flutter_mesh_network_example'; then
    echo 'The build output mentions the plugin (see above).' >&2
    exit 1
  fi
  # The plugin's own permissions reached the app's manifest.
  merged="$(find build/app/intermediates -name AndroidManifest.xml -path '*merged_manifest*' -print -quit)"
  grep -q 'android.permission.BLUETOOTH_ADVERTISE' "$merged"
else
  flutter build ios --release --no-codesign
  if [ "$ios_packages" = swiftpm ]; then
    # Built as a Swift package, not through CocoaPods.
    generated="$(find ios -name Package.swift -path '*FlutterGeneratedPluginSwiftPackage*' -print -quit)"
    grep -n 'flutter_mesh_network' "$generated"
    if [ -f ios/Podfile.lock ] && grep -q 'flutter_mesh_network' ios/Podfile.lock; then
      echo 'flutter_mesh_network still came through CocoaPods' >&2
      exit 1
    fi
  else
    grep -n 'flutter_mesh_network' ios/Podfile.lock
  fi
fi
echo "fresh app ($platform ${ios_packages}) on $(flutter --version 2>/dev/null | sed -n 1p): ok"
