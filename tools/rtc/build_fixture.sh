#!/bin/bash
# Run at repo root after xcodebuild -resolvePackageDependencies -derivedDataPath "$RTC_TMP/build"
set -euo pipefail
: "${RTC_TMP:?Set RTC_TMP to the temporary build directory}"
framework="$RTC_TMP/build/SourcePackages/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64"
kit=ios/Packages/CameraMCPKit
swift build --package-path "$kit"
bin=$(swift build --package-path "$kit" --show-bin-path)
if [[ -d "$bin/CameraHub.swiftmodule" ]]; then
  modules=(-I "$bin" "$bin/CameraHub.o" "$bin/DeviceContracts.o")
else
  modules=(-I "$bin/Modules" "$bin"/{DeviceContracts,CameraHub}.build/*.swift.o)
fi
swiftc -emit-library -static -emit-module -module-name CameraKit tools/rtc/FixtureFrames.swift \
  -emit-module-path "$RTC_TMP/CameraKit.swiftmodule" -o "$RTC_TMP/libCameraKit.a"
swiftc -parse-as-library -F "$framework" -Xlinker -rpath -Xlinker "$framework" \
  -I "$RTC_TMP" "$RTC_TMP/libCameraKit.a" "${modules[@]}" \
  ios/FlowLab/Peer/*.swift tools/rtc/PhoneFixture.swift -o "$RTC_TMP/phone"
(cd signal && go build -o "$RTC_TMP/flowlab" .)
