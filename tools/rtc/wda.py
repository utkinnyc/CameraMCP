"""Minimal WebDriverAgent client for the live studio test (tools/rtc/live_phone.test.cjs).

Reads and taps the CameraMCP camera screen on a real iPhone. Set WDA_URL to the phone’s
WebDriverAgent URL on the LAN. Commands (all print JSON):
  state            the camera screen: readouts, capture format, selected lens and mode
  tap <label>      tap the first hittable element with this accessibility label
  pair <code>      Connect → Pair browser → paste the code → Allow and return to camera
  shot <file.png>  screenshot
"""
import base64, json, os, sys, time, urllib.request

BASE = os.environ.get("WDA_URL")
if not BASE:
    sys.exit("Set WDA_URL to your phone’s WebDriverAgent URL before running this test.")


def req(method, path, body=None, timeout=60):
    r = urllib.request.Request(BASE + path, method=method, headers={"Content-Type": "application/json"},
                               data=None if body is None else json.dumps(body).encode())
    with urllib.request.urlopen(r, timeout=timeout) as f:
        return json.loads(f.read())


def session():
    # Attach to whatever is on screen. Never launch the app from a WDA session: closing that
    # session would terminate CameraMCP.
    sid = req("GET", "/status").get("sessionId")
    return sid or req("POST", "/session", {"capabilities": {"alwaysMatch": {}}})["sessionId"]


def elements(sid, predicate):
    v = req("POST", f"/session/{sid}/elements", {"using": "predicate string", "value": predicate})["value"]
    return [e["ELEMENT"] for e in v]


def wait_for(sid, predicate, timeout=10):
    end = time.time() + timeout
    while time.time() < end:
        found = elements(sid, predicate)
        if found:
            return found[0]
        time.sleep(.4)
    raise SystemExit(f"Not on screen: {predicate}")


def tap(sid, label, timeout=10):
    el = wait_for(sid, f"label == '{label}' AND hittable == 1", timeout)
    req("POST", f"/session/{sid}/element/{el}/click", {})


def nodes(sid):
    out = []

    def walk(n):
        if n.get("label"):
            out.append({"type": n.get("type"), "label": n["label"], "value": n.get("value")})
        for c in n.get("children") or []:
            walk(c)
    walk(req("GET", f"/session/{sid}/source?format=json")["value"])
    return out


def state(sid):
    buttons = {n["label"]: n["value"] for n in nodes(sid) if n["type"] == "Button"}
    return {
        "exposure": buttons.get("Exposure"), "iso": buttons.get("ISO"), "shutter": buttons.get("Shutter"),
        "white": buttons.get("White balance"), "bias": buttons.get("Exposure compensation"),
        "focus": buttons.get("Focus"), "format": buttons.get("Capture format"),
        "lens": next((k.split(" ")[0] for k, v in buttons.items() if k.endswith(" lens") and v == "1"), None),
        "lenses": [k.split(" ")[0] for k in buttons if k.endswith(" lens")],
        "mode": "video" if buttons.get("Video mode") == "1" else "photo" if buttons.get("Photo mode") == "1" else None,
        "recording": "Stop recording" in buttons,
        "buttons": sorted(buttons),
    }


def pair(sid, code):
    tap(sid, "Connect")
    # One browser at a time: while one is paired, Connect offers "Disconnect browser" instead.
    wait_for(sid, "(label == 'Pair browser' OR label == 'Disconnect browser') AND hittable == 1")
    if elements(sid, "label == 'Disconnect browser' AND hittable == 1"):
        tap(sid, "Disconnect browser")
    tap(sid, "Pair browser")
    field = wait_for(sid, "type == 'XCUIElementTypeSecureTextField'")
    req("POST", f"/session/{sid}/element/{field}/click", {})
    req("POST", f"/session/{sid}/element/{field}/value", {"value": list(code)})
    tap(sid, "Check code")
    tap(sid, "Allow and return to camera")
    # Pairing returns to Connect; close it so the camera screen is back.
    for label in ("Done",):
        if elements(sid, f"label == '{label}' AND hittable == 1"):
            tap(sid, label)


if __name__ == "__main__":
    sid, cmd = session(), sys.argv[1]
    if cmd == "state":
        print(json.dumps(state(sid)))
    elif cmd == "tap":
        tap(sid, sys.argv[2])
        print("{}")
    elif cmd == "pair":
        pair(sid, sys.argv[2])
        print("{}")
    elif cmd == "shot":
        open(sys.argv[2], "wb").write(base64.b64decode(req("GET", "/screenshot")["value"]))
        print("{}")
