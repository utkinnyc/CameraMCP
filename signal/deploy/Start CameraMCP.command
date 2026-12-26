#!/bin/bash
set -eu
cd "$(dirname "$0")"
nic=$(route -n get default 2>/dev/null | awk '/interface:/{print $2; exit}')
ip=${FLOWLAB_IP:-}
for candidate in "$nic" en0 en1; do
    if [[ -n "$ip" ]]; then break; fi
    address=$(ipconfig getifaddr "$candidate" 2>/dev/null || true)
    case "$address" in
        192.168.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) ip="$address" ;;
    esac
done
if [[ -z "$ip" ]]; then
    echo "Connect this Mac to the same Wi-Fi as the iPhone, then try again."
    exit 1
fi
echo "Open http://127.0.0.1:8787 on this Mac and choose Connect iPhone."
echo "In CameraMCP on the iPhone, choose Hub → Pair browser and scan the code."
echo "Pairing listens on your local network. Press Control-C here to stop it."
exec ./flowlab -web web -lan-ip "$ip"
