"use strict";
/* CameraMCP web — "Live connections" map.
 *
 *   [ Mac · Chrome ]──same Mac──┐
 *                               ├──[ Hub · this Mac ]══Bluetooth LE══[ Gimbal ]
 *   [ iPhone · Safari ]──Wi-Fi──┘
 *
 * Every controller (a browser tab, the CameraMCP app, an MCP agent) is a box on the left; the
 * hub owns the gimbal's single BLE connection. The hub is either the Python server on a Mac
 * or the CameraMCP app on the iPhone (hub.kind says which), and the labels follow. Dots travel the real path each message takes: a command from the iPhone
 * goes iPhone → hub → gimbal; a button press goes gimbal → hub → every device.
 * Uses $, h, toast, niceName and ws from app.js (loaded first).
 */
(() => {
  const NS = "http://www.w3.org/2000/svg";
  const svg = document.getElementById("netSvg");
  if (!svg) return;

  const S = { you: null, hub: null, peers: [], g: { conn: "offline" }, known: null, offline: true };
  let lastRtt = null;

  function s(tag, attrs = {}, ...kids) {
    const n = document.createElementNS(NS, tag);
    for (const [k, v] of Object.entries(attrs)) if (v != null) n.setAttribute(k, v);
    for (const k of kids.flat()) if (k != null) n.append(k.nodeType ? k : document.createTextNode(String(k)));
    return n;
  }
  const gEdges = s("g"), gLabels = s("g"), gNodes = s("g"), gDots = s("g");
  svg.append(gEdges, gLabels, gNodes, gDots);
  const edges = new Map();    // "d:<peer id>" (device → hub) | "ble" (hub → gimbal)  →  <path>
  const nodeEls = new Map();  // "d:<peer id>" | "hub" | "gim"  →  <g>

  const onPhone = () => (S.hub || {}).kind === "iPhone";  // the hub runs in the CameraMCP app
  const isTailscale = (ip) => { const m = /^100\.(\d+)\./.exec(ip || ""); return !!m && m[1] >= 64 && m[1] <= 127; };
  // How a controller reaches the hub, in a word or two.
  function via(p) {
    if (p.via === "app") return "in the app";
    if (p.via === "watch") return "via the iPhone";
    const net = p.local ? (onPhone() ? "same iPhone" : "same Mac") : isTailscale(p.ip) ? "Tailscale" : "Wi-Fi";
    return p.via === "mcp" ? `MCP · ${net}` : net;
  }
  const wsOpen = () => typeof ws !== "undefined" && ws && ws.readyState === 1;
  const rawSend = (o) => { if (wsOpen()) ws.send(JSON.stringify(o)); };

  // ------------------------------------------------------------ who am I
  function detectDevice() {
    const ua = navigator.userAgent;
    const kind = /iPhone/.test(ua) ? "iPhone" : /iPad/.test(ua) ? "iPad" : /Android/.test(ua) ? "Android"
      : /Macintosh/.test(ua) ? (navigator.maxTouchPoints > 1 ? "iPad" : "Mac") : /Windows/.test(ua) ? "Windows PC" : "Device";
    const browser = /CriOS/.test(ua) ? "Chrome" : /FxiOS/.test(ua) ? "Firefox" : /EdgiOS|Edg\//.test(ua) ? "Edge"
      : /Firefox/.test(ua) ? "Firefox" : /Chrome/.test(ua) ? "Chrome" : /Safari/.test(ua) ? "Safari" : "browser";
    return { kind, browser, screen: `${screen.width}×${screen.height}` };
  }

  // ------------------------------------------------------------ messages
  function onMsg(m) {
    switch (m.type) {
      case "hello":
        S.you = m.you; S.hub = m.hub; S.peers = m.peers || []; S.offline = false;
        S.known = new Set(S.peers.map((p) => p.id));
        setGimbal(m);
        rawSend({ op: "whoami", ...detectDevice() });
        updatePair(); render(); break;
      case "state": setGimbal(m); render(); break;
      case "peers": onPeers(m); break;
      case "pong": if (typeof m.t === "number") lastRtt = performance.now() - m.t; break;
      case "tx": toGimbal(m.src, "cmd", 5); break;
      case "pulse": onPulse(m); break;
      case "rx":
        if (m.kind === "button") fromGimbal("btnev", 5.5);
        else if (m.kind !== "handshake") fromGimbal("reply", 4);
        break;
      case "status": fromGimbal("status", 3); break;
    }
  }
  function setGimbal(m) {
    for (const k of ["conn", "device", "address", "battery", "since", "rssi", "link_by", "msg"]) if (k in m) S.g[k] = m[k];
  }
  function onPeers(m) {
    S.hub = m.hub || S.hub;
    const prev = S.known || new Set();
    for (const p of m.peers) {
      if (!prev.has(p.id) && p.id !== S.you && S.known) {
        toast(`${label(p)} joined (${via(p)})`);
        if (!p.local) setPair(false);
      }
    }
    S.known = new Set(m.peers.map((p) => p.id));
    S.peers = m.peers;
    updatePair(); render();
  }
  function onPulse(m) {
    if (m.kind === "hb") addDot([{ key: "ble", onEnd: () => ping("gim", "soft") }], "hb", 2.5, 380);
    else if (m.kind === "hb_reply") addDot([{ key: "ble", rev: true }], "hb", 2.5, 380);
    else if (m.kind === "stream") toGimbal(m.src, "stream", 3.2);
  }

  // ------------------------------------------------------------ layout & drawing
  const label = (p) => p.name || `${p.kind} · ${p.browser}`;
  function ago(t) {
    if (!t) return "";
    const d = Math.max(0, Date.now() / 1000 - t);
    return d < 5 ? "just now" : d < 60 ? `${Math.round(d)}s ago` : d < 3600 ? `${Math.floor(d / 60)}m ago` : `${Math.floor(d / 3600)}h ago`;
  }
  function dur(t) {
    if (!t) return "";
    const d = Math.max(0, Math.floor(Date.now() / 1000 - t));
    return d < 60 ? `${d}s` : d < 3600 ? `${Math.floor(d / 60)}m ${d % 60}s` : `${Math.floor(d / 3600)}h ${Math.floor((d % 3600) / 60)}m`;
  }
  const fit = (t, px, cw) => { t = String(t ?? ""); const n = Math.max(4, Math.floor(px / cw)); return t.length > n ? t.slice(0, n - 1) + "…" : t; };
  const peersSorted = () => [...S.peers].sort((a, b) => (b.id === S.you) - (a.id === S.you) || (b.local - a.local) || (a.since - b.since));

  const gimbalShown = () => document.documentElement.dataset.gimbal === "on";
  function layout() {
    const W = Math.max(280, Math.round(svg.parentElement.clientWidth || 600));
    const ps = peersSorted();
    const n = Math.max(1, ps.length);
    const L = { W, wide: W >= 640, dev: [] };
    if (L.wide) {
      const w = Math.min(250, Math.floor((W - 120) / 3)), dh = 66, gap = 12;
      const colH = n * dh + (n - 1) * gap, H = Math.max(colH, 120) + 28;
      const top = (H - colH) / 2;
      ps.forEach((p, i) => L.dev.push({ p, x: 2, y: top + i * (dh + gap), w, h: dh }));
      L.hub = { x: Math.round((W - w) / 2), y: H / 2 - 50, w, h: 100 };
      L.gim = { x: W - 2 - w, y: H / 2 - 50, w, h: 100 };
      L.H = H;
    } else {
      const cols = Math.min(n, 2), dh = 66, gap = 10, dw = Math.floor((W - 4 - (cols - 1) * gap) / cols);
      ps.forEach((p, i) => {
        const r = Math.floor(i / cols), c = i % cols, inRow = Math.min(cols, n - r * cols);
        const x0 = (W - (inRow * dw + (inRow - 1) * gap)) / 2;
        L.dev.push({ p, x: x0 + c * (dw + gap), y: 2 + r * (dh + gap), w: dw, h: dh });
      });
      const rows = Math.max(1, Math.ceil(ps.length / cols));
      const hw = Math.min(320, W - 4), yHub = 2 + rows * (dh + gap) + 44;
      L.hub = { x: (W - hw) / 2, y: yHub, w: hw, h: 86 };
      L.gim = { x: (W - hw) / 2, y: yHub + 86 + 70, w: hw, h: 86 };
      L.H = gimbalShown() ? L.gim.y + L.gim.h + 4 : L.hub.y + L.hub.h + 4;
    }
    return L;
  }

  function icon(kind, cx, cy) {
    const g = s("g", { class: "nic" });
    if (kind === "phone") {
      g.append(s("rect", { x: cx - 7, y: cy - 12, width: 14, height: 24, rx: 3 }), s("path", { d: `M${cx - 2} ${cy + 8}h4` }));
    } else if (kind === "tablet") {
      g.append(s("rect", { x: cx - 10, y: cy - 12, width: 20, height: 24, rx: 3 }));
    } else if (kind === "watch") {
      g.append(s("rect", { x: cx - 7, y: cy - 8, width: 14, height: 16, rx: 4 }),
        s("path", { d: `M${cx - 4} ${cy - 8}v-4h8v4M${cx - 4} ${cy + 8}v4h8v-4` }));
    } else if (kind === "laptop") {
      g.append(s("rect", { x: cx - 11, y: cy - 9, width: 22, height: 14, rx: 2 }), s("path", { d: `M${cx - 14} ${cy + 9}h28` }));
    } else if (kind === "hub") {
      g.append(s("rect", { x: cx - 11, y: cy - 9, width: 22, height: 14, rx: 2 }), s("path", { d: `M${cx - 14} ${cy + 9}h28` }),
        s("path", { d: `M${cx - 4} ${cy - 2}a4 4 0 0 1 8 0M${cx - 7} ${cy - 4}a8 8 0 0 1 14 0` }));
    } else { // gimbal: handle, arm, phone clamp
      g.append(s("rect", { x: cx - 3.5, y: cy + 1, width: 7, height: 12, rx: 2.5 }),
        s("path", { d: `M${cx} ${cy + 1}v-9h8v4` }), s("rect", { x: cx + 3, y: cy - 4, width: 12, height: 7, rx: 1.5 }));
    }
    return g;
  }
  const iconFor = (p) => (p.kind === "iPhone" || p.kind === "Android" ? "phone" : p.kind === "iPad" ? "tablet"
    : p.kind === "Apple Watch" ? "watch" : "laptop");
  const hubIcon = () => (onPhone() ? "phone" : "hub");

  function node(key, box, cls, ic, lines) {
    const g = s("g", { class: "nn " + cls, transform: `translate(${box.x} ${box.y})` });
    g.append(s("rect", { width: box.w, height: box.h, rx: 10, class: "nbox" }), icon(ic, 22, box.h / 2));
    const y0 = (box.h - lines.length * 16) / 2 + 12;
    lines.forEach((ln, i) => {
      const t = typeof ln === "string" ? { text: ln } : ln;
      g.append(s("text", { x: 42, y: y0 + i * 16, class: t.cls || (i === 0 ? "nt" : "ns") }, fit(t.text, box.w - 50, i === 0 ? 7.6 : 6.4)));
    });
    nodeEls.set(key, g);
    gNodes.append(g);
    return g;
  }
  function edge(key, d, cls) {
    const p = s("path", { d, class: "e " + cls });
    gEdges.append(p);
    edges.set(key, p);
    return p;
  }
  function edgeLabel(path, at, text, cls = "", dy = 0) {
    const L = path.getTotalLength(), pt = path.getPointAtLength(L * at);
    gLabels.append(s("text", { x: pt.x, y: pt.y + dy, class: "el " + cls, "text-anchor": "middle" }, text));
  }

  function render() {
    if (!svg.parentElement.clientWidth) return;
    const L = layout();
    svg.setAttribute("viewBox", `0 0 ${L.W} ${L.H}`);
    svg.style.height = L.H + "px";
    gEdges.replaceChildren(); gLabels.replaceChildren(); gNodes.replaceChildren();
    edges.clear(); nodeEls.clear();
    const down = S.offline;
    const hub = S.hub || {};
    const g = S.g, conn = down ? "offline" : g.conn || "disconnected";

    // device → hub links
    for (const d of L.dev) {
      const p = d.p, hb = L.hub;
      let path;
      if (L.wide) {
        const x1 = d.x + d.w, y1 = d.y + d.h / 2, x2 = hb.x, y2 = hb.y + hb.h / 2, mx = (x1 + x2) / 2;
        path = edge("d:" + p.id, `M${x1} ${y1}C${mx} ${y1} ${mx} ${y2} ${x2} ${y2}`, "dev" + (down ? " down" : ""));
      } else {
        const x1 = d.x + d.w / 2, y1 = d.y + d.h, x2 = hb.x + hb.w / 2, y2 = hb.y, my = (y1 + y2) / 2;
        path = edge("d:" + p.id, `M${x1} ${y1}C${x1} ${my} ${x2} ${my} ${x2} ${y2}`, "dev" + (down ? " down" : ""));
      }
      const how = via(p);
      const rtt = p.rtt != null ? ` · ${p.rtt < 1 ? "<1" : Math.round(p.rtt)} ms` : "";
      edgeLabel(path, L.wide ? 0.5 : 0.45, down ? "hub offline" : how + rtt, p.local ? "" : "strong", L.wide ? -6 : 4);
    }

    // hub → gimbal link (the single Bluetooth slot), with the gimbal add-on on
    const hb = L.hub, gm = L.gim;
    if (gimbalShown()) {
      const ble = L.wide
        ? edge("ble", `M${hb.x + hb.w} ${hb.y + hb.h / 2}L${gm.x} ${gm.y + gm.h / 2}`, "ble " + conn)
        : edge("ble", `M${hb.x + hb.w / 2} ${hb.y + hb.h}L${gm.x + gm.w / 2} ${gm.y}`, "ble " + conn);
      const bleTxt = { connected: "Bluetooth LE", scanning: "scanning…", connecting: "handshaking…",
        disconnected: "no Bluetooth link", offline: "—" }[conn] || conn;
      const bleSub = conn === "connected" ? "1 of 1 slot · hub holds it" : conn === "disconnected" ? "slot free" : "";
      if (L.wide) {
        edgeLabel(ble, 0.5, bleTxt, conn === "connected" ? "strong ok" : "", -8);
        if (bleSub) edgeLabel(ble, 0.5, bleSub, "", 16);
      } else {
        edgeLabel(ble, 0.5, bleSub ? `${bleTxt} · ${bleSub}` : bleTxt, conn === "connected" ? "strong ok" : "", 4);
      }
    }

    // nodes
    for (const d of L.dev) {
      const p = d.p, me = p.id === S.you;
      const where = (me ? "you · " : "") + (p.via === "app" ? "the CameraMCP app" : p.via === "watch" ? "CameraMCP on the wrist" : p.local ? (onPhone() ? "on the iPhone" : "on this Mac (localhost)")
        : `${isTailscale(p.ip) ? "Tailscale" : "Wi-Fi"} ${p.ip || "?"}`);
      const act = p.tx ? `${p.tx} cmd${p.tx > 1 ? "s" : ""} · last: ${niceName(p.last)} ${ago(p.last_t)}` : `joined ${ago(p.since)}`;
      node("d:" + p.id, d, "dev" + (me ? " you" : "") + (down ? " down" : ""), iconFor(p),
        [label(p), me ? { text: where, cls: "ns nyou" } : where, act]);
    }
    node("hub", hb, "hub" + (down ? " down" : ""), hubIcon(), [
      onPhone() ? "Hub · iPhone (CameraMCP)" : "Hub · this Mac",
      hub.hostname || "lab server",
      down ? { text: onPhone() ? "not reachable" : "not running", cls: "ns nwarn" }
        : hub.ip ? `${hub.ip}:${hub.port}` : hub.lan === false ? "local only (127.0.0.1)" : "no Wi-Fi address",
      down ? "" : `${S.peers.length} device${S.peers.length === 1 ? "" : "s"} connected`,
    ].filter(Boolean));
    const gl = conn === "connected" ? [
      g.device || "Gimbal",
      { text: `live for ${dur(g.since)}`, cls: "ns nok" },
      `battery ${g.battery ?? "?"}%` + (g.rssi != null ? ` · ${g.rssi} dBm` : ""),
      g.link_by ? `connected from ${g.link_by}` : "",
    ] : conn === "scanning" || conn === "connecting" ? [
      g.device || "Gimbal",
      { text: conn === "scanning" ? "looking for it…" : "handshaking…", cls: "ns nwarn" },
      g.link_by ? `asked by ${g.link_by}` : "",
    ] : [
      "Gimbal",
      down ? "hub offline" : "not connected",
      down ? "" : "press Connect on any device",
    ];
    if (gimbalShown()) node("gim", gm, "gim " + conn, "gimbal", gl.filter(Boolean));
  }

  // ------------------------------------------------------------ moving dots
  const dots = [];
  let raf = 0;
  function addDot(segs, cls, r, ms) {
    if (!svg.clientWidth || document.hidden || dots.length > 90 || !segs.length) return;
    const c = s("circle", { r, class: "dot " + cls, cx: -99, cy: -99 });
    gDots.append(c);
    dots.push({ c, segs, i: 0, t0: performance.now(), ms });
    if (!raf) raf = requestAnimationFrame(tick);
  }
  function tick(now) {
    for (let k = dots.length - 1; k >= 0; k--) {
      const d = dots[k], seg = d.segs[d.i], path = seg && edges.get(seg.key);
      if (!path) { d.c.remove(); dots.splice(k, 1); continue; }
      const f = (now - d.t0) / d.ms;
      if (f >= 1) {
        seg.onEnd?.();
        d.i++; d.t0 = now;
        if (d.i >= d.segs.length) { d.c.remove(); dots.splice(k, 1); }
        continue;
      }
      const e = f < 0.5 ? 2 * f * f : 1 - (-2 * f + 2) ** 2 / 2;
      const L = path.getTotalLength(), pt = path.getPointAtLength((seg.rev ? 1 - e : e) * L);
      d.c.setAttribute("cx", pt.x); d.c.setAttribute("cy", pt.y);
    }
    raf = dots.length ? requestAnimationFrame(tick) : 0;
  }
  function ping(key, soft) {
    const g = nodeEls.get(key);
    if (!g) return;
    const cls = soft ? "pingsoft" : "ping";
    g.classList.remove(cls); void g.getBBox(); g.classList.add(cls);
  }
  // device → hub → gimbal
  function toGimbal(src, cls, r) {
    if (!edges.has("ble")) return;
    const segs = [];
    if (src && edges.has("d:" + src)) { ping("d:" + src, true); segs.push({ key: "d:" + src, onEnd: () => ping("hub", true) }); }
    segs.push({ key: "ble", onEnd: () => ping("gim", cls === "stream") });
    addDot(segs, cls, r, cls === "stream" ? 300 : 450);
  }
  // gimbal → hub → every device
  function fromGimbal(cls, r) {
    if (!edges.has("ble")) return;
    const ms = cls === "status" ? 380 : 450;
    addDot([{ key: "ble", rev: true, onEnd: () => {
      ping("hub", true);
      for (const p of S.peers) addDot([{ key: "d:" + p.id, rev: true, onEnd: () => ping("d:" + p.id, cls !== "btnev") }], cls, r, ms);
    } }], cls, r, ms);
  }

  // ------------------------------------------------------------ pairing panel
  function setPair(open) {
    $("#pairBox").classList.toggle("hidden", !open);
    $("#btnPair").textContent = open ? "Hide QR code" : pairLabel();
    if (open) updatePair(true);
  }
  const pairLabel = () => {
    if (onPhone()) return "Connect a device";
    const me = S.peers.find((p) => p.id === S.you);
    return me && !me.local ? "Pair another device" : "Pair controller";
  };
  // The phone hub lists one link per way of reaching it (Wi-Fi, Tailscale) plus the MCP command.
  function phonePair(hub) {
    $("#pairSteps").replaceChildren(
      h("li", {}, "Open one of these links on the other device, or scan the code with its camera."),
      h("li", {}, "On the same Wi-Fi use the Wi-Fi link. From anywhere else use the Tailscale link (Tailscale on both devices)."),
      h("li", {}, "The device pops up in the map below. The key at the end of the link is the password, so share it with care."));
    const copy = (text) => h("button", { class: "btn sm", onclick: async () => {
      try { await navigator.clipboard.writeText(text); toast("Copied."); } catch { toast("Select the text and copy it."); } } }, "Copy");
    const links = hub.links || [];
    $("#pairLinks").replaceChildren(
      ...links.map((l) => h("div", { class: "pair-url" }, h("b", {}, l.via), h("code", { class: "mono" }, l.url), copy(l.url))),
      links.length ? h("p", { class: "small" }, "AI agents (MCP), e.g. Claude Code:") : null,
      ...links.map((l) => { const cmd = `claude mcp add --transport http cameramcp "${l.mcp}"`;
        return h("div", { class: "pair-url" }, h("b", {}, l.via), h("code", { class: "mono" }, cmd), copy(cmd)); }));
    $("#pairNote").textContent = "The iPhone holds the gimbal's only Bluetooth connection, so keep other gimbal apps closed.";
  }
  function updatePair(reloadQr) {
    const hub = S.hub || {};
    if ($("#pairBox").classList.contains("hidden")) $("#btnPair").textContent = pairLabel();
    if (onPhone()) phonePair(hub);
    $("#pairUrl").parentElement.classList.toggle("hidden", onPhone());  // the phone lists its links itself
    $("#pairUrl").textContent = hub.url || "—";
    $("#pairAlt").textContent = hub.url_mdns ? `If the address changes, this one keeps working: ${hub.url_mdns}` : "";
    const qr = $("#pairQr");
    if (hub.qr && (reloadQr || !qr.querySelector("img"))) {
      qr.replaceChildren(h("img", { src: "qr.svg?ts=" + Date.now(), alt: "QR code: open the Lab on your iPhone", width: 180, height: 180 }));
    } else if (!hub.qr) {
      qr.replaceChildren();
    }
    const warn = $("#pairWarn");
    const msg = onPhone() ? (hub.ip ? "" : "The iPhone has no network address right now. Join Wi-Fi or turn on Tailscale.")
      : hub.lan === false ? "This Lab was started with --local-only, so nothing on Wi-Fi can reach it. Restart it without that flag."
      : hub.lan && !hub.ip ? "This Mac doesn't have a Wi-Fi/network address right now. Join a network, then reopen this panel."
      : hub.lan && !hub.qr ? "QR code unavailable (pip install segno). Type the address above into Safari on the iPhone instead."
      : "";
    warn.textContent = msg;
    warn.classList.toggle("hidden", !msg);
  }
  $("#btnPair").onclick = () => setPair($("#pairBox").classList.contains("hidden"));
  $("#btnCopyUrl").onclick = async () => {
    const url = $("#pairUrl").textContent;
    try { await navigator.clipboard.writeText(url); toast("Link copied."); }
    catch { const r = document.createRange(); r.selectNodeContents($("#pairUrl")); getSelection().removeAllRanges(); getSelection().addRange(r); toast("Selected — copy it."); }
  };

  // ------------------------------------------------------------ timers
  setInterval(() => { // round-trip time to the hub, per device
    if (wsOpen()) rawSend({ op: "ping", t: performance.now(), rtt: lastRtt });
  }, 2000);
  setInterval(() => { // hub up/down + refresh "x s ago" texts
    const off = !wsOpen();
    if (off !== S.offline) { S.offline = off; if (off) S.g.conn = "offline"; }
    render();
  }, 1000);
  new ResizeObserver(() => render()).observe(svg.parentElement);

  window.Net = { onMsg };
  render();
})();
