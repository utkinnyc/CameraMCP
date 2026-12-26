#!/bin/bash
# End-to-end relay test: the Go relay on this Mac (private test CA, loopback only) and the
# app's real relay code in the iOS Simulator. Run from the repository root.
#   tools/relay_test.sh ["iPhone 17"]
set -euo pipefail
sim="${1:-iPhone 17}"
tmp="$(mktemp -d)"
trap 'kill $relay 2>/dev/null || true; wait $relay 2>/dev/null || true; rm -rf "$tmp"' EXIT
(cd signal && go build -o "$tmp/cameramcp" .)
"$tmp/cameramcp" -web web -port 18790 -relay-addr 127.0.0.1:18791 -relay-domain cameramcp.test \
  -relay-dev-ca "$tmp/ca.pem" 2>"$tmp/relay.log" &
relay=$!
for _ in $(seq 50); do [[ -s "$tmp/ca.pem" ]] && break; sleep 0.1; done
ca="$(openssl x509 -in "$tmp/ca.pem" -outform DER | base64)"
(cd ios && xcodegen >/dev/null)
status=0
TEST_RUNNER_RELAY_BASE=ws://127.0.0.1:18790 TEST_RUNNER_RELAY_TLS_PORT=18791 TEST_RUNNER_RELAY_CA="$ca" \
  xcodebuild test -project ios/FlowLab.xcodeproj -scheme FlowLab -destination "platform=iOS Simulator,name=$sim" \
  -only-testing:FlowLabTests/RelayTests -derivedDataPath "$tmp/build" 2>&1 | grep -E "Test Case|error:|XCTAssert|\*\* TEST" || status=${PIPESTATUS[0]}
echo "--- relay log"; cat "$tmp/relay.log"
exit $status
