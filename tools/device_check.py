#!/usr/bin/env python3
"""Regression checks for the camera engine on a real iPhone, through the app's own MCP hub.

These cover what the Simulator can't show. Each check comes from a bug found on an
iPhone 17 Pro (iOS 27.2.1) on 2026-12-13; the matching unit tests are in
ios/FlowLabTests/DeviceFindingsTests.swift.

Usage (CameraMCP open on its camera screen, phone on the same Wi-Fi):
    python3 tools/device_check.py                     # all checks; adds 1 photo + 1 short clip to Photos
    python3 tools/device_check.py --no-capture        # skip checks that save to Photos
    python3 tools/device_check.py --relaunch UDID     # also relaunch 3× with changes during start-up (launch crash)

Set CAMERAMCP_BUNDLE_ID to the signed app identifier for --relaunch.
Every run also saves the phone's full camera-format dump to camera-formats/ (--no-dump to skip);
publish new ones with tools/publish_camera_formats.sh.

The hub URL comes from $CAMERAMCP_URL, else the "flowlab" MCP server in ~/.claude.json
(http://<phone>:8360/mcp) with a token: CAMERAMCP_TOKEN, made in the app (Hub → Connected → Create
token, admin), or the Authorization header of the flowlab server in ~/.claude.json. Settings are put back afterwards. Exit code 1 if any check fails.
"""
import argparse, json, os, subprocess, sys, time, urllib.request

RESULTS = []


def flowlab_config():
    """The flowlab MCP server's entry in ~/.claude.json, if any."""
    try:
        stack = [json.load(open(os.path.expanduser("~/.claude.json")))]
    except Exception:
        stack = []
    while stack:
        o = stack.pop()
        if isinstance(o, dict):
            for k, v in o.items():
                if k == "flowlab" and isinstance(v, dict) and "url" in v:
                    return v
                stack.append(v)
        elif isinstance(o, list):
            stack.extend(o)
    return {}


def hub_url():
    url = os.environ.get("CAMERAMCP_URL") or flowlab_config().get("url")
    if not url:
        sys.exit("No hub URL: set CAMERAMCP_URL=http://<phone>:8360/mcp and CAMERAMCP_TOKEN=<token>")
    return url.split("?")[0]   # an old ?k= key no longer works


def hub_token():
    if os.environ.get("CAMERAMCP_TOKEN"):
        return os.environ["CAMERAMCP_TOKEN"]
    auth = (flowlab_config().get("headers") or {}).get("Authorization", "")
    if auth.lower().startswith("bearer "):
        return auth[7:].strip()
    sys.exit("No token: make one in CameraMCP (Hub → Connected → Create token, admin) and set CAMERAMCP_TOKEN")


class Hub:
    def __init__(self, url, token):
        self.url, self.token, self.session, self.n = url, token, None, 0
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                "clientInfo": {"name": "device-check", "version": "1"}})
        self.rpc("notifications/initialized", notify=True)

    def rpc(self, method, params=None, notify=False):
        body = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            body["params"] = params
        if not notify:
            self.n += 1
            body["id"] = self.n
        req = urllib.request.Request(self.url, data=json.dumps(body).encode(), method="POST", headers={
            "Content-Type": "application/json", "Accept": "application/json, text/event-stream",
            "Authorization": "Bearer " + self.token})
        if self.session:
            req.add_header("Mcp-Session-Id", self.session)
        with urllib.request.urlopen(req, timeout=120) as r:
            self.session = r.headers.get("Mcp-Session-Id") or self.session
            raw = r.read().decode()
        if notify or not raw.strip():
            return None
        if raw.lstrip().startswith("{"):
            return json.loads(raw)
        return next(json.loads(l[5:]) for l in raw.splitlines() if l.startswith("data:"))

    def call(self, tool, **args):
        """Returns (ok, json_or_text). Images are dropped."""
        r = self.rpc("tools/call", {"name": tool, "arguments": args})["result"]
        texts = [c["text"] for c in r.get("content", []) if c.get("type") == "text"]
        body = texts[0] if texts else ""
        try:
            body = json.loads(body)
        except Exception:
            pass
        return not r.get("isError"), body


def check(name, ok, detail=""):
    RESULTS.append((name, bool(ok)))
    print(f"{'PASS' if ok else 'FAIL'}  {name}" + (f"  ({detail})" if detail and not ok else ""))


def run(hub, capture):
    ok, st = hub.call("camera_status")
    if not (ok and st.get("running")):
        sys.exit("The camera isn't running: open CameraMCP on its camera screen and try again.")
    hub.call("camera_set_mode", mode="video")   # the Log/photo check is about video mode

    # 1. Read-only calls must not report unchanged nested objects as changed.
    hub.call("camera_measure_sharpness")
    ok, r = hub.call("camera_measure_sharpness")
    check("read-only call reports nothing changed", ok and r.get("changed") == {}, json.dumps(r.get("changed"))[:200])

    # 2. 24 MP is not offered (iOS delivers 12 MP without deferred processing).
    ok, f = hub.call("camera_list_formats")
    mps = f.get("photo", {}).get("megapixels", []) if ok else []
    check("list_formats doesn't offer 24 MP", ok and 24 not in mps, f"megapixels={mps}")
    check("list_formats says why 24 MP is missing", ok and "photo_24mp" in f.get("unavailable", {}))

    # 3. Apple Log records as ProRes, and photos are refused while it is on. Phones without Log
    # (anything before iPhone 15 Pro, e.g. the iPhone 13 found 2026-12-13) must say so instead.
    log_missing = ok and "log" in f.get("unavailable", {})
    ok, r = hub.call("camera_set_video_format", format="4K 30", color="log")
    codec = r.get("video_codec", "") if ok else ""
    if log_missing:
        check("Apple Log is refused with a reason on a phone without it", not ok and "Log" in str(r), str(r)[:200])
    else:
        check("Apple Log is accepted", ok, str(r)[:200])
    if ok and not log_missing:
        check("Apple Log records with a codec the phone offers", codec.startswith("prores") or codec == "hevc", codec)
        ok_p, why = hub.call("camera_take_photo", skip_image=True)
        check("photos are refused while Log is on", not ok_p and "Log" in str(why), str(why)[:200])
    hub.call("camera_set_video_format", format="4K 30", color="sdr", codec="hevc", aspect="16:9")

    # 3b. Rates only one lens records (iPhone 13: 4K 60, HD 120/240; found 2026-12-13) are listed
    # and accepted, and a rate the multi-lens camera has brings seamless zoom back.
    hub.call("camera_set_video_format", format="4K 30")
    ok, f = hub.call("camera_list_formats")
    extra = f.get("single_lens_formats", []) if ok else []
    if extra:
        target = "4K 60" if "4K 60" in extra else extra[0]
        ok, r = hub.call("camera_set_video_format", format=target)
        ok_s, st = hub.call("camera_status")
        check(f"{target} (one lens only) is accepted", ok and ok_s and st.get("video_format") == target,
              f"{str(r)[:160]} / video_format={st.get('video_format') if ok_s else '?'}")
        hub.call("camera_set_video_format", format="4K 30")
        lens = hub.call("camera_list_formats")[1].get("lens", "")
        check("4K 30 goes back to the multi-lens camera", "all lenses" in lens, lens)
    else:
        print("SKIP  single-lens rates (the multi-lens camera records every rate here)")

    # 4. Priority modes: native on iOS 27 where the format allows, else the loop with a reason.
    ok, r = hub.call("camera_set_exposure", mode="shutter_priority", shutter_angle=180)
    engine = r.get("changed", {}).get("exposure_priority_engine") if ok else None
    if engine is None:
        engine = hub.call("camera_status")[1].get("exposure_priority_engine")
    check("shutter priority runs", ok and engine in ("native", "loop"), f"engine={engine}")
    if engine == "loop":
        check("loop fallback says why native was refused", "native_priority_refused" in r, str(r)[:200])
    hub.call("camera_set_exposure", mode="auto")

    # 5. Stereo meters two channels (it used to stay mono).
    ok, r = hub.call("camera_set_audio", stereo=True)
    if ok and r.get("audio_stereo"):
        time.sleep(1)
        ok, lv = hub.call("camera_audio_levels")
        check("stereo meters two channels", ok and len(lv.get("channels", [])) == 2, f"channels={len(lv.get('channels', []))}")
        if capture:
            hub.call("camera_start_recording")
            time.sleep(2.5)
            ok, r = hub.call("camera_stop_recording")
            take = r.get("changed", {}).get("last_take", {}) if ok else {}
            check("stereo take file has two channels", take.get("audio_channels") == 2, f"audio_channels={take.get('audio_channels')}")
    else:
        print("SKIP  stereo (this input can't record stereo)")
    hub.call("camera_set_audio", stereo=False)

    # 5b. Stills during a recording all come back quickly. On an iPhone 13 (2026-12-13) a still
    # taken ~2 s into a take sometimes never reported back (2 of ~16 tries): no toast, no file.
    if capture:
        hub.call("camera_start_recording")
        time.sleep(1.5)
        slow = []
        for i in range(4):
            t0 = time.time()
            ok, r = hub.call("camera_take_photo", skip_image=True)
            took = time.time() - t0
            if not ok or took > 5:
                slow.append(f"#{i + 1}: {'ok' if ok else str(r)[:80]} in {took:.1f}s")
        hub.call("camera_stop_recording")
        check("stills during a recording all save within 5 s", not slow, "; ".join(slow))

    # 6. The photo delivered matches the size the state claims.
    if capture:
        hub.call("camera_set_mode", mode="photo")
        hub.call("camera_set_photo_format", format="heif", megapixels=0, quality="balanced")
        claimed = hub.call("camera_status")[1].get("photo_megapixels")
        ok, p = hub.call("camera_take_photo", width=320)
        got = round(p.get("photo_width", 0) * p.get("photo_height", 0) / 1e6) if ok else 0
        check("photo size matches photo_megapixels", ok and claimed is not None and abs(got - claimed) <= 1,
              f"claimed {claimed} MP, got {got} MP")
        hub.call("camera_set_mode", mode="video")


def run_gimbal(hub):
    """Gimbal checks (needs a gimbal add-on). Skipped when no gimbal is connected. The phone
    must be mounted: the gimbal moves it. Button checks need a person: see the README."""
    ok, h = hub.call("hub_status")
    g = next((d for d in h.get("devices", []) if d.get("id") == "gimbal"), None) if ok else None
    if not (g and g.get("state", {}).get("connected")):
        print("SKIP  gimbal (add-on off or not connected)")
        return
    def heading():
        return hub.call("phone_motion")[1].get("heading_deg")
    mode = (g.get("state", {}).get("status") or {}).get("mode_name")
    # In AUTO/follow modes it used to stop ~1.5° short of every upward pitch.
    for yaw, pitch in [(30, 10), (-20, 5), (0, 0)]:
        ok, r = hub.call("gimbal_point_at", yaw=yaw, pitch=pitch)
        check(f"gimbal point_at {yaw},{pitch} reached ({mode} mode)", ok and r.get("reached")
              and abs(r.get("yaw_deg", 99) - yaw) < 1 and abs(r.get("pitch_deg", 99) - pitch) < 1,
              f"got {r.get('yaw_deg')},{r.get('pitch_deg')} {r.get('note', '')}")
    ok, r = hub.call("gimbal_recenter")
    if ok and r.get("yaw_deg") is None:   # an angle read can go unanswered once
        ok, r = hub.call("gimbal_angles")
    check("gimbal recenter brings yaw back", ok and abs(r.get("yaw_deg", 99)) < 3, f"yaw={r.get('yaw_deg')}")
    ok, r = hub.call("gimbal_level")
    tilt = (r.get("camera") or {}).get("tilt_deg") if ok else None
    check("gimbal level leaves the camera level", tilt is not None and abs(tilt) < 2, f"tilt={tilt}")
    hub.call("gimbal_orientation", to="landscape"); time.sleep(1.5)
    roll = hub.call("phone_motion")[1].get("roll_deg")
    landscape = hub.call("camera_status")[1].get("landscape")
    check("gimbal turns the phone to landscape and the camera knows", roll is not None and abs(abs(roll) - 90) < 10 and landscape,
          f"roll={roll} landscape={landscape}")
    hub.call("gimbal_orientation", to="portrait"); time.sleep(1.5)
    before = heading()
    hub.call("gimbal_flip"); time.sleep(1)
    after = heading()
    turn = abs(((after - before) + 180) % 360 - 180) if None not in (before, after) else None
    check("gimbal flip turns the phone about 180°", turn is not None and turn > 160, f"turned {turn}")
    hub.call("gimbal_flip"); time.sleep(1)
    hub.call("gimbal_recenter")


def crash_logs(udid):
    out = subprocess.run(["xcrun", "devicectl", "device", "info", "files", "--device", udid,
                          "--domain-type", "systemCrashLogs"], capture_output=True, text=True).stdout
    return {line.split()[0] for line in out.splitlines() if line.startswith("FlowLab-")}


def relaunch_stress(url, udid, rounds=3):
    """The app crashed at launch when the session was reconfigured while it was starting: saved
    settings (stereo, a format) or a hub call arriving in the first second. Relaunch with stereo
    saved and fire format changes during start-up; no new crash log may appear."""
    before = crash_logs(udid)
    Hub(url, hub_token()).call("camera_set_audio", stereo=True)
    time.sleep(1.5)   # let the saved settings write
    survived = 0
    for _ in range(rounds):
        subprocess.run(["xcrun", "devicectl", "device", "process", "launch", "--terminate-existing",
                        "--device", udid, os.environ.get("CAMERAMCP_BUNDLE_ID", "com.example.FlowLab")], check=True, capture_output=True)
        for _ in range(60):   # hit the hub as early as it answers, while the camera is starting
            try:
                Hub(url, hub_token()).call("camera_set_video_format", format="4K 60")
                break
            except Exception:
                time.sleep(0.25)
        time.sleep(2)
        try:
            if Hub(url, hub_token()).call("camera_status")[1].get("running"):
                survived += 1
        except Exception:
            pass
    check(f"app survives {rounds} relaunches with changes during start-up", survived == rounds, f"{survived}/{rounds}")
    new = crash_logs(udid) - before
    check("no new crash logs", not new, ", ".join(sorted(new)))
    try:
        h = Hub(url, hub_token())
        h.call("camera_set_audio", stereo=False)
        h.call("camera_set_video_format", format="4K 30")
    except Exception:
        pass


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--no-capture", action="store_true", help="skip checks that save a photo or video to Photos")
    ap.add_argument("--relaunch", metavar="UDID", help="also relaunch the app repeatedly, changing settings during start-up (needs devicectl)")
    ap.add_argument("--no-dump", action="store_true", help="don't save this phone's camera-format dump to camera-formats/")
    a = ap.parse_args()
    url = hub_url()
    if a.relaunch:
        relaunch_stress(url, a.relaunch)
    hub = Hub(url, hub_token())
    if not a.no_dump:
        # Every run keeps the phone's full format dump for the public dataset (tools/publish_camera_formats.sh).
        import camera_dump
        path = camera_dump.save(camera_dump.fetch(hub), camera_dump.marketing_name(a.relaunch) if a.relaunch else None)
        camera_dump.build_index()
        print(f"DUMP  {path} (publish: tools/publish_camera_formats.sh)")
    try:
        run(hub, capture=not a.no_capture)
        run_gimbal(hub)
    finally:   # put the camera back the way it usually is
        for tool, args in [("camera_set_mode", {"mode": "video"}),
                           ("camera_set_video_format", {"format": "4K 30", "color": "sdr", "codec": "hevc", "aspect": "16:9"}),
                           ("camera_set_exposure", {"mode": "auto"}), ("camera_set_audio", {"stereo": False})]:
            try:
                hub.call(tool, **args)
            except Exception:
                pass
    failed = [n for n, ok in RESULTS if not ok]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} passed" + (f"; failed: {', '.join(failed)}" if failed else ""))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
