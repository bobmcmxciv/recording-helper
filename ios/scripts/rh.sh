#!/bin/bash
# Build helpers for the iOS app. Run on a Mac with Xcode 26 or later.
#
#   scripts/rh.sh check          generate the project and run iOS Simulator unit tests; missing runtime is an error
#   scripts/rh.sh host-test      run portable model/data/audio regressions without simulator or signing
#   scripts/rh.sh devices        list connected / paired iPhones
#   scripts/rh.sh install [ID]   build signed for a device and install it (needs Config/Local.xcconfig)
#
# Free Apple ID: the installed app stops launching 7 days after signing. Running `install` again
# re-signs and replaces it in place; the app's data is kept.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/bin:$PATH"

XCODEGEN=${XCODEGEN:-xcodegen}
DERIVED=build/DerivedData

generate() {
  command -v "$XCODEGEN" >/dev/null || { echo "xcodegen not found (install: https://github.com/yonaskolb/XcodeGen/releases)"; exit 1; }
  "$XCODEGEN" generate --quiet
}

sim_destination() {
  local out udid
  out=$(xcrun simctl list devices available -j 2>&1 || true)
  if echo "$out" | grep -q "CoreSimulator is out of date"; then
    return 0
  fi
  udid=$(printf "%s" "$out" | /usr/bin/python3 -c '
import json,sys
try:
  d=json.load(sys.stdin).get("devices",{})
  c=[x for k,v in d.items() if "iOS" in k for x in v if x.get("name","").startswith("iPhone") and x.get("isAvailable",True)]
  print(c[0]["udid"] if c else "")
except Exception:
  print("")
' || true)
  if [ -n "$udid" ]; then
    echo "id=$udid"
  fi
}

run_host_xctest() {
  local plat
  plat=$(xcrun --sdk macosx --show-sdk-platform-path)
  mkdir -p build/HostTests.xctest/Contents/MacOS
  mkdir -p build/HostTests.xctest/Contents/Resources
  cp RecordingHelperTests/TestData/*.json build/HostTests.xctest/Contents/Resources/
  sed 's/@testable import RecordingHelper//' RecordingHelperTests/*.swift > build/HostTests.swift
  xcrun --sdk macosx swiftc \
    -target arm64-apple-macosx26.0 \
    -F "$plat/Developer/Library/Frameworks" \
    -I "$plat/Developer/usr/lib" \
    -L "$plat/Developer/usr/lib" \
    -Xlinker -rpath -Xlinker "$plat/Developer/Library/Frameworks" \
    -Xlinker -rpath -Xlinker "$plat/Developer/usr/lib" \
    -Xlinker -bundle \
    -module-name RecordingHelperHostTests \
    RecordingHelper/Model/Items.swift \
    RecordingHelper/Model/Store.swift \
    RecordingHelper/Processing/BackgroundTaskLease.swift \
    RecordingHelper/Settings/AppSettings.swift \
    RecordingHelper/AI/Analysis.swift \
    RecordingHelper/AI/PeopleCatalog.swift \
    RecordingHelper/AI/TranscriptCorrections.swift \
    RecordingHelper/AI/PeopleLibrary.swift \
    RecordingHelper/AI/CorrectionStore.swift \
    RecordingHelper/AI/WorkingMemory.swift \
    RecordingHelper/AI/TodoAdvisor.swift \
    RecordingHelper/Speech/LiveTranscript.swift \
    RecordingHelper/Speech/SenseVoiceAsyncQueue.swift \
    RecordingHelper/Speech/SenseVoiceFrontend.swift \
    RecordingHelper/Speech/SenseVoiceService.swift \
    RecordingHelper/AI/ModelPackage.swift \
    RecordingHelper/Audio/PCMReader.swift \
    RecordingHelper/Speech/SpeechService.swift \
    RecordingHelper/Speech/LiveSpeechSession.swift \
    RecordingHelper/Audio/AudioCapture.swift \
    RecordingHelper/Voice/VoiceMatcher.swift \
    RecordingHelper/Voice/VoiceLibrary.swift \
    RecordingHelper/Voice/VoiceFrontend.swift \
    RecordingHelper/Voice/VoiceRelations.swift \
    RecordingHelper/Voice/VoiceAudioIdentity.swift \
    build/HostTests.swift \
    -o build/HostTests.xctest/Contents/MacOS/HostTests
  cat > build/HostTests.xctest/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>HostTests</string>
  <key>CFBundleIdentifier</key><string>com.example.recordinghelper.hosttests</string>
  <key>CFBundleName</key><string>HostTests</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
</dict>
</plist>
PLIST
  xcrun xctest build/HostTests.xctest 2>&1 | tee build/xctest.log
  grep -q "Executed [0-9]* tests, with 0 failures" build/xctest.log
}

case "${1:-check}" in
  check)
    [ -f Native/iphonesimulator/libllama_ios.a ] || {
      echo "Missing Native/iphonesimulator/libllama_ios.a. Provision the simulator runtime; host-test is a separate, narrower check."
      exit 1
    }
    dest=$(sim_destination)
    [ -n "$dest" ] || { echo "No available iOS Simulator. No tests were run."; exit 1; }
    generate
    mkdir -p build
    xcodebuild -project RecordingHelper.xcodeproj -scheme RecordingHelper -derivedDataPath "$DERIVED" \
      -destination "$dest" CODE_SIGNING_ALLOWED=NO test 2>&1 | tee build/check.log
    ;;
  host-test)
    run_host_xctest
    ;;
  devices)
    xcrun devicectl list devices
    ;;
  install)
    [ -f Config/Local.xcconfig ] || { echo "Create Config/Local.xcconfig with RH_TEAM_ID and RH_BUNDLE_ID first (see README)"; exit 1; }
    generate
    device=${2:-}
    if [ -z "$device" ]; then
      device=$(xcrun devicectl list devices --json-output /tmp/rh-devices.json >/dev/null 2>&1; /usr/bin/python3 -c '
import json
d=json.load(open("/tmp/rh-devices.json"))["result"]["devices"]
c=[x for x in d if x.get("hardwareProperties",{}).get("platform")=="iOS" and x.get("hardwareProperties",{}).get("reality")=="physical"]
print(c[0]["identifier"] if c else "")')
    fi
    [ -n "$device" ] || { echo "no paired iPhone found; connect it by USB once and trust this Mac"; exit 1; }
    udid=$(/usr/bin/python3 -c '
import json,sys
d=json.load(open("/tmp/rh-devices.json"))["result"]["devices"]
for x in d:
  if x["identifier"]==sys.argv[1]: print(x.get("hardwareProperties",{}).get("udid",""))' "$device" 2>/dev/null || true)
    dest="${udid:+id=$udid}"
    dest="${dest:-generic/platform=iOS}"
    mkdir -p build
    if [ -n "${SSH_CONNECTION:-}" ] && [ -z "${RH_IN_GUI:-}" ]; then
      uid=$(id -u)
      plist="$HOME/Library/LaunchAgents/com.rh.guibuild.plist"
      rm -f build/install.log build/install.rc
      cat > build/gui-build.sh <<EOF
#!/bin/bash
cd "$PWD"
xcodebuild -project RecordingHelper.xcodeproj -scheme RecordingHelper -configuration Debug -derivedDataPath "$DERIVED" -destination "$dest" -allowProvisioningUpdates build > build/install.log 2>&1
echo \$? > build/install.rc
EOF
      chmod +x build/gui-build.sh
      cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.rh.guibuild</string>
  <key>ProgramArguments</key><array><string>$PWD/build/gui-build.sh</string></array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
EOF
      launchctl bootout "gui/$uid/com.rh.guibuild" 2>/dev/null || true
      launchctl bootstrap "gui/$uid" "$plist"
      while [ ! -f build/install.rc ]; do sleep 1; done
      launchctl bootout "gui/$uid/com.rh.guibuild" 2>/dev/null || true
      rm -f "$plist" build/gui-build.sh
      grep -E "error:|BUILD (SUCCEEDED|FAILED)|Signing|provision" build/install.log || true
    else
      xcodebuild -project RecordingHelper.xcodeproj -scheme RecordingHelper -configuration Debug -derivedDataPath "$DERIVED" \
        -destination "$dest" -allowProvisioningUpdates build 2>&1 | tee build/install.log \
        | grep -E "error:|BUILD (SUCCEEDED|FAILED)|Signing|provision" || true
    fi
    grep -q "BUILD SUCCEEDED" build/install.log
    app="$DERIVED/Build/Products/Debug-iphoneos/RecordingHelper.app"
    xcrun devicectl device install app --device "$device" "$app"
    bundle=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app/Info.plist")
    xcrun devicectl device process launch --terminate-existing --device "$device" "$bundle"
    echo "Installed and launched on $device."
    ;;
  *) echo "usage: $0 check|host-test|devices|install [device]"; exit 2 ;;
esac
