#!/bin/sh
# Keeps the device layer's walls up (docs/designs/cameramcp, "many connectors"):
#   - the camera module never names a connector
#   - only the app's composition root (App/) names connectors
#   - DeviceContracts never names a connector
#   - each connector depends on DeviceContracts only (Package.swift), never on the app or the hub
#   - CameraHub (the remote door) names no connector and no app type: it knows DeviceContracts only
# Connectors are read from Package.swift: every target other than DeviceContracts and CameraHub.
# Run from the repo root. Exit 1 on any violation.
set -u
fail=0
kit=ios/Packages/CameraMCPKit

check() {   # check "<what>" <pattern> <paths...>
    what=$1; pattern=$2; shift 2
    hits=$(grep -rnE "$pattern" "$@" 2>/dev/null | grep -vE '^\S+:[0-9]+:\s*//')
    if [ -n "$hits" ]; then echo "FAIL  $what"; echo "$hits" | sed 's/^/      /'; fail=1; else echo "PASS  $what"; fi
}

targets=$(grep -E '^[[:space:]]*[.]target[(]name: "[^"]+"' $kit/Package.swift | grep -vE 'name: "(DeviceContracts|CameraHub)"')
names=$(echo "$targets" | sed -E 's/.*name: "([^"]+)".*/\1/' | grep -v '^$')
if [ -z "$names" ]; then echo "FAIL  no connector targets found in Package.swift"; exit 1; fi
alt=$(echo "$names" | paste -sd'|' -)
# A connector's module, and the types it exports by convention (<Name>Connector).
named="import ($alt)\b|($alt)Connector\b"

check "camera module doesn't name a connector" "$named" ios/FlowLab/Camera
# Only the composition root (ios/FlowLab/App) may name a connector; every shared layer sees
# accessories through DeviceContracts (Accessory, GimbalControl).
shared=$(ls -d ios/FlowLab/*/ | grep -v '/App/$')
check "shared app layers don't name a connector (only App/ may)" "$named" $shared
check "DeviceContracts doesn't name a connector" "$named" $kit/Sources/DeviceContracts
connectors=$(echo "$names" | sed "s|^|$kit/Sources/|")
check "connectors don't import the app or the hub" \
    'import FlowLab|import CameraHub|LabHub|HubPeer|CameraController|PhoneSensorsDevice|DeviceManager' $connectors
check "CameraHub names no connector and no app type" \
    "$named|import FlowLab|import UIKit|LabHub|DeviceManager|CameraController|PhoneSensorsDevice|HubServer|HubOAuth|RelayLink|BrowserLink" \
    $kit/Sources/CameraHub
grep -qE '[.]target[(]name: "CameraHub", dependencies: [[]"DeviceContracts"[]]' $kit/Package.swift \
    && echo "PASS  CameraHub depends on DeviceContracts only" || { echo "FAIL  CameraHub must depend on DeviceContracts only"; fail=1; }
# Every connector target depends on DeviceContracts only.
echo "$targets" | while IFS= read -r line; do
    name=$(echo "$line" | sed -E 's/.*name: "([^"]+)".*/\1/')
    case "$line" in
        *'dependencies: ["DeviceContracts"]'*) echo "PASS  connector $name depends on DeviceContracts only" ;;
        *) echo "FAIL  connector $name: $line"; exit 1 ;;
    esac
done || fail=1
exit $fail
