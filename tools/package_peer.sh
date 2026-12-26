#!/bin/bash
# Build a local Apple silicon launcher or a Linux deployment archive.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
platform=${1:-darwin-arm64}
case "$platform" in
    darwin-arm64) name=CameraMCP-Mac ;;
    linux-amd64|linux-arm64) name=flowlab-"$platform" ;;
    *) echo "Expected darwin-arm64, linux-amd64 or linux-arm64" >&2; exit 1 ;;
esac
mkdir -p dist
stage=$(mktemp -d "$root/dist/.flowlab.XXXXXX")
trap 'rm -rf "$stage"' EXIT
dest="$stage/$name"
mkdir -p "$dest/web"
cp web/{index.html,mark.svg,style.css,studio.css,icons.js,app.js,devices.js,net.js,studio.js,lake.jpg} "$dest/web/"
(
    cd signal
    CGO_ENABLED=0 GOOS="${platform%-*}" GOARCH="${platform#*-}" go build -trimpath -buildvcs=false -ldflags="-s -w" -o "$dest/flowlab" .
    cp "$(go list -m -f '{{.Dir}}' github.com/coder/websocket)/LICENSE.txt" "$dest/websocket-LICENSE.txt"
    cp assets/qrcode-LICENSE.txt "$dest/"
)
if [[ $platform == darwin-arm64 ]]; then
    cp "signal/deploy/Start CameraMCP.command" "$dest/"
    (cd "$stage" && zip -qr "$name.zip" "$name")
    mv "$stage/$name.zip" dist/
    mkdir -p "dist/$name"
    cp -R "$dest/." "dist/$name/"
    echo "$root/dist/$name/Start CameraMCP.command"
else
    cp signal/deploy/{flowlab.service,Caddyfile} "$dest/"
    tar -C "$stage" -czf "dist/$name.tar.gz" "$name"
    echo "$root/dist/$name.tar.gz"
fi
