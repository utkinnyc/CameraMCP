#!/bin/bash
# The pinned Swift package distributes its symbols in a separate archive.
set -euo pipefail
archive=${1:?Usage: archive_symbols.sh /path/to/FlowLab.xcarchive [WebRTC-M159-dSYM.zip]}
binary="$archive/Products/Applications/FlowLab.app/Frameworks/WebRTC.framework/WebRTC"
target="$archive/dSYMs/WebRTC.framework.dSYM"
uuid() {
    xcrun dwarfdump --uuid "$1" | awk '$3 == "(arm64)" {print $2}'
}
expected=$(uuid "$binary")
[[ -n "$expected" ]] || { echo "Missing arm64 WebRTC binary" >&2; exit 1; }
if [[ ! -e "$target" ]]; then
    temp=$(mktemp -d)
    trap 'rm -rf "$temp"' EXIT
    zip=${2:-"$temp/WebRTC-M159-dSYM.zip"}
    if [[ $# -lt 2 ]]; then
        curl -fsSL --retry 2 -o "$zip" https://github.com/stasel/WebRTC/releases/download/159.0.0/WebRTC-M159-dSYM.zip
    fi
    sha=$(shasum -a 256 "$zip" | awk '{print $1}')
    [[ "$sha" == a1cbd97b31747fcfce0966b4b7419190b1f91383000b68cd1c09b97520edb372 ]] ||
        { echo "WebRTC symbols checksum mismatch" >&2; exit 1; }
    unzip -q "$zip" 'WebRTC-ios-arm64.dSYM/*' -d "$temp"
    [[ "$(uuid "$temp/WebRTC-ios-arm64.dSYM")" == "$expected" ]] ||
        { echo "WebRTC version mismatch" >&2; exit 1; }
    mv "$temp/WebRTC-ios-arm64.dSYM" "$target"
fi
[[ "$(uuid "$target")" == "$expected" ]] || { echo "Archived WebRTC symbols mismatch" >&2; exit 1; }
echo "Verified WebRTC symbols for $expected"
