"use strict";
/* CameraMCP web — browser side. Talks to the iPhone hub over /ws. */

const $ = (s) => document.querySelector(s);
const $$ = (s) => [...document.querySelectorAll(s)];
function h(tag, attrs = {}, ...kids) {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v == null || v === false) continue;
    if (k === "class") n.className = v;
    else if (k.startsWith("on")) n.addEventListener(k.slice(2), v);
    else if (k === "html") n.innerHTML = v;
    else n.setAttribute(k, v === true ? "" : v);
  }
  for (const kid of kids.flat()) if (kid != null && kid !== false) n.append(kid.nodeType ? kid : String(kid));
  return n;
}

// ---------------------------------------------------------------- vocab
const PRESS = ["single press", "double press", "triple press", "long press (~1 s) then release"];
const CONTROLS = {
  m:        { name: "M / Power button", gestures: [...PRESS.slice(0, 3), "long press — careful, ≥0.7 s may power off"] },
  switch:   { name: "Switch button", gestures: [...PRESS] },
  shutter:  { name: "Shutter button", gestures: [...PRESS] },
  c:        { name: "C button", gestures: [...PRESS] },
  trigger:  { name: "Trigger (back)", gestures: [...PRESS, "single press, then long press"] },
  joystick: { name: "Joystick", gestures: ["push up", "push down", "push left", "push right", "push up-right (diagonal)", "quick flick & release"] },
  touch:    { name: "Touch panel ring", gestures: ["tap", "touch & hold", "swipe clockwise (half ring)", "swipe counter-clockwise (half ring)", "double-tap left side", "double-tap right side"] },
  zoom:     { name: "Zoom wheel", gestures: ["small nudge clockwise", "small nudge counter-clockwise", "turn clockwise to the end & hold", "turn counter-clockwise to the end & hold", "turn clockwise to the end & release", "turn counter-clockwise to the end & release"] },
};
// What the protocol names suggest (from the app's PtzCmd enum). Unconfirmed until you map them.
const CMD_NAMES = { 160: "MB · main button", 161: "SB · shutter/side", 162: "HOLD · trigger", 163: "MID",
  164: "RC · joystick", 165: "TOUCH", 166: "DW · dial wheel", 167: "PB · power?", 168: "GIMBAL", 177: "EVENT_ENABLE ack" };
const GUESS = { 161: "shutter", 162: "trigger", 164: "joystick", 165: "touch", 166: "zoom", 167: "m" };

const EFFECTS = [
  ["pan_left", "Pan ←"], ["pan_right", "Pan →"], ["tilt_up", "Tilt ↑"], ["tilt_down", "Tilt ↓"],
  ["roll_ccw", "Roll ⟲"], ["roll_cw", "Roll ⟳"], ["portrait_landscape", "Portrait ↔ landscape"],
  ["faced_me", "Spun to face me / away"], ["recentered", "Went back to center"], ["kept_moving", "Kept moving afterwards"],
  ["vibrated", "Vibrated / buzzed"], ["sound", "Beeped"], ["leds", "LEDs changed"], ["mode", "Mode changed"],
  ["zoom", "Zoom changed"], ["phone", "Phone / app reacted"],
  ["nothing", "Nothing happened", "neg"], ["unsure", "Not sure", "neg"],
];
const EFFECT_LABEL = Object.fromEntries(EFFECTS.map(([k, l]) => [k, l]));
const MAGS = ["tiny <10°", "~20°", "~45°", "~90°", "~180°", "full spin", "n/a"];
const NICE = { joystick_drag: "Joystick drag", enable_events: "Enable button events" };

// ---------------------------------------------------------------- state
let ws = null, catalog = [], byName = {}, mapping = { observations: [], buttons: [] };
let conn = "offline";
const txIndex = new Map();      // tx id -> { rec, li }
const labeled = new Map();      // tx id -> short summary
let pending = [];               // tx recs waiting for an observation
let current = null;             // tx being described
let carry = false;              // keep selections when "send again" produces a new tx
let capture = null;             // { control, gesture, frames: [], t0 }
let selectedCtl = null;
const statusPrev = [], statusEver = new Set();

// ---------------------------------------------------------------- socket
function connectWS() {
  // devices paired by QR carry the key in the URL (?k=…); the Mac itself needs none
  const key = new URLSearchParams(location.search).get("k");
  ws = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws${key ? "?k=" + encodeURIComponent(key) : ""}`);
  ws.onmessage = (e) => onMsg(JSON.parse(e.data));
  ws.onclose = () => {
    joyReset();
    window.Studio.offline();
    setConn({ conn: "offline", msg: hubKind === "iPhone" ? "Can't reach the hub — is CameraMCP open on the iPhone?"
      : "Can’t reach the Mac hub. Reconnecting…" });
    setTimeout(connectWS, 2000);
  };
}
function send(obj) {
  if (!ws || ws.readyState !== 1) return toast("Lab server not reachable");
  ws.send(JSON.stringify(obj));
}

let hubKind = "Mac";  // "iPhone" when the hub runs in the CameraMCP app
// Whether to show the gimbal anywhere. The phone hub says so in every hello (`addons`); the Mac
// hub never does and always has the gimbal. Until the first hello: off (index.html).
function setGimbalAvailable(on) {
  document.documentElement.dataset.gimbal = on ? "on" : "off";
  $("#netSvg").setAttribute("aria-label", on ? "Devices, hub and gimbal connection map" : "Connection map");
  if (!on && location.hash === "#lab") location.hash = "camera";
  else if (on && location.hash === "#lab") dispatchEvent(new HashChangeEvent("hashchange"));  // opened on #lab before hello
}
function onMsg(m) {
  if (m.type === "hello") {
    hubKind = (m.hub && m.hub.kind) || "Mac";
    setGimbalAvailable((m.devices || []).some(d => d.kind === "gimbal"));
  }
  window.Studio.onMsg(m);
  if (window.Net) window.Net.onMsg(m);  // live connections map (net.js)
  if (window.Devices) window.Devices.onMsg(m);  // generated device panels (devices.js)
  switch (m.type) {
    case "hello":
      catalog = m.catalog; byName = Object.fromEntries(catalog.map((c) => [c.name, c]));
      renderCatalog(); mapping = m.mapping; renderFindings(); setConn(m); syncRemote(m.peers);
      $("#sessionName").textContent = m.session; break;
    case "state": setConn(m); break;
    case "peers": syncRemote(m.peers); break;
    case "tx": onTx(m); break;
    case "rx": onRx(m); break;
    case "status": onStatus(m); break;
    case "mapping": mapping = m.data; renderFindings(); break;
    case "remote":
      addEv("tx", m.t, h("span", {}, `→ iPhone: ${REMOTE_LABEL[m.action] || m.action}`),
        h("span", { class: "small" }, m.src_label ? ` · from ${m.src_label}` : ""),
        m.phones ? null : h("span", { class: "badge err" }, "no phone"));
      break;
    case "log":
      addEv("log " + (m.level || ""), m.t, h("span", {}, m.msg));
      if (m.level === "error" || m.level === "warn") toast(m.msg);
      break;
  }
}

// ---------------------------------------------------------------- connection
function setConn(s) {
  conn = s.conn;
  const c = $("#conn");
  c.className = "conn " + conn;
  $("#connText").textContent = { connected: s.device || "connected", scanning: "scanning…", connecting: "connecting…",
    disconnected: "disconnected", offline: "server offline" }[conn] || conn;
  $("#connMsg").textContent = s.msg || "";
  $("#battery").textContent = s.battery != null && conn === "connected" ? `Battery ${s.battery}%` : "";
  const live = conn === "connected";
  $("#btnConnect").disabled = live || conn === "scanning" || conn === "connecting" || conn === "offline";
  $("#btnDisconnect").disabled = !live;
  $$(".send").forEach((b) => (b.disabled = !live));
  if (!live) joyReset();
  $("#quickStop").hidden = !live;
  $("#btnStop").disabled = !live;
  $("#rigState").classList.toggle("live", live);
  $("#rigState").textContent = live ? "Connected" : conn === "offline" ? "Disconnected" : conn[0].toUpperCase() + conn.slice(1);
  $("#rigConnect span").textContent = live ? "Manage" : "Connect";
  $("#gimbalSetup").hidden = conn !== "offline";
  $("#btnConnect").hidden = $("#btnDisconnect").hidden = conn === "offline";
  $("#rigConnect").disabled = ["scanning", "connecting"].includes(conn);
  $("#btnRecenter").disabled = !live;
  $("#btnRotate").disabled = !live;
  $("#btnJoySend").disabled = !live;
  $("#btnAngleSend").disabled = !live;
  $("#btnObsRepeat").disabled = !live;
}
$("#btnConnect").onclick = () => send({ op: "connect" });
$("#btnDisconnect").onclick = () => send({ op: "disconnect" });
$("#btnStop").onclick = $("#quickStop").onclick = stopAll;
$("#rigConnect").onclick = () => {
  if (conn === "connected") location.hash = "devices";
  else if (conn === "offline") window.Studio.showGimbal();
  else $("#btnConnect").click();
};
function stopAll() { joyReset(); send({ op: "stop" }); }

// ---------------------------------------------------------------- catalog
function renderCatalog() {
  const box = $("#catalog"); box.innerHTML = "";
  const groups = {};
  for (const c of catalog) (groups[c.group] ||= []).push(c);
  const openByDefault = new Set(["Feedback", "Orientation", "Position", "Motion"]);
  for (const [g, cmds] of Object.entries(groups)) {
    const det = h("details", { class: "group", open: openByDefault.has(g) }, h("summary", {}, g));
    for (const c of cmds) {
      const inputs = {};
      const params = (c.params || []).map((p) => {
        let input;
        if (p.options) {
          input = h("select", {}, p.options.map(([v, l]) => h("option", { value: v, selected: v === p.default }, l)));
        } else if (typeof p.default === "string") {
          input = h("input", { class: "wide mono", value: p.default, placeholder: "hex, e.g. 01 02" });
        } else {
          input = h("input", { type: "number", value: p.default, min: p.min, max: p.max, step: p.step });
        }
        inputs[p.name] = input;
        return h("label", { class: "param" }, `${p.name}${p.unit ? " (" + p.unit + ")" : ""}`, input);
      });
      const btn = h("button", { class: "btn sm send", disabled: conn !== "connected", onclick: () => {
        const args = {};
        for (const [k, inp] of Object.entries(inputs)) args[k] = inp.type === "number" ? Number(inp.value) : inp.value;
        send({ op: "cmd", name: c.name, args });
      } }, "Send");
      det.append(h("div", { class: "cmd" },
        h("div", { class: "cmd-top" }, h("span", { class: "cmd-name" }, c.label), btn),
        c.desc ? h("div", { class: "cmd-desc" }, c.desc) : null,
        params.length ? h("div", { class: "params" }, params) : null));
    }
    box.append(det);
  }
}
const niceName = (n) => NICE[n] || byName[n]?.label || n;
function argStr(name, a) {
  if (!a) return "";
  if (name === "joystick_drag") return `peak x ${a.peak_x}, y ${a.peak_y} · ${a.duration}s`;
  return Object.entries(a).filter(([, v]) => v !== "" && v != null).map(([k, v]) => `${k}=${v}`).join(" ");
}

// ---------------------------------------------------------------- timeline
const fmtT = (t) => new Date(t * 1000).toLocaleTimeString([], { hour12: false });
function addEv(kind, t, ...body) {
  const li = h("li", { class: "ev " + kind, "data-kind": kind.split(" ")[0] },
    h("span", { class: "t" }, fmtT(t || Date.now() / 1000)), h("div", { class: "body" }, body));
  applyFilter(li);
  const tl = $("#timeline");
  tl.prepend(li);
  while (tl.children.length > 600) tl.lastChild.remove();
  return li;
}
function applyFilter(li) {
  const on = Object.fromEntries($$(".filters input").map((i) => [i.dataset.f, i.checked]));
  const k = li.dataset.kind;
  const key = k === "unparsed" || k === "other" ? "other" : k;
  li.hidden = key in on ? !on[key] : false;
}
$$(".filters input").forEach((i) => (i.onchange = () => $$("#timeline .ev").forEach(applyFilter)));
$("#noteForm").onsubmit = (e) => {
  e.preventDefault();
  const text = $("#noteInput").value.trim();
  if (!text) return;
  send({ op: "note", text });
  addEv("note", null, h("span", {}, "✎ " + text));
  $("#noteInput").value = "";
};

function onTx(m) {
  const badges = h("span", { class: "badges" });
  const lab = m.observe ? h("button", { class: "linkbtn", onclick: () => focusObs(m) }, "describe") : null;
  const li = addEv("tx", m.t,
    h("div", {}, h("b", {}, "→ " + niceName(m.name)), " ", h("span", { class: "small" }, argStr(m.name, m.args)), badges, lab),
    h("div", { class: "hex" }, `cmd ${m.cmd}/${m.frame} · ${m.hex}`));
  txIndex.set(m.id, { rec: m, li, badges, lab });
  if (m.observe) {
    pending.push(m);
    const busy = current && !carry && hasSelections();
    if (!busy) setCurrent(m, carry);
    carry = false;
    updateQueue();
  }
}

function onRx(m) {
  if (m.kind === "reply") {
    const tx = txIndex.get(m.reply_to);
    if (tx) {
      const ok = m.ack === "OK" || m.ack === "shake-hand OK";
      tx.badges.append(h("span", { class: "badge " + (ok ? "ok" : m.ack?.startsWith("ERR") ? "err" : "") }, "ack " + m.ack));
      if (m.payload) tx.li.querySelector(".body").append(h("div", { class: "hex" }, "reply payload: " + m.payload));
    }
    addEv("reply", m.t, h("span", {}, `← reply to ${m.reply_to}: cmd ${m.cmd}/${m.frame} (${m.ack})`), m.payload ? h("div", { class: "hex" }, m.payload) : null);
    return;
  }
  if (m.kind === "button") {
    const ctl = ctlForCode(m.cmd);
    addEv("button", m.t, h("b", {}, "← " + m.label), " ",
      h("span", { class: "small" }, ctl ? `(${CONTROLS[ctl.id].name}${ctl.confirmed ? "" : "?"})` : "(unmapped)"),
      h("div", { class: "hex" }, `cmd ${m.cmd}/${m.frame}${m.payload ? " · " + m.payload : ""}`));
    $("#lastEvt").textContent = `${m.label}  ·  cmd ${m.cmd} frame ${m.frame}` +
      (ctl ? `  →  ${CONTROLS[ctl.id].name}${ctl.confirmed ? "" : " (guess)"}` : "  →  not mapped yet");
    if (ctl) flash(ctl.id);
  } else if (m.kind !== "handshake") {
    addEv(m.kind || "other", m.t, h("span", {}, m.kind === "unparsed" ? "← unparsed frame" : `← cmd ${m.cmd} frame ${m.frame}`),
      h("div", { class: "hex" }, m.hex));
  }
  if (capture && m.kind !== "handshake") addCapFrame(m);
}

// ---------------------------------------------------------------- observation card
function buildChips() {
  const ec = $("#effectChips");
  for (const [k, l, neg] of EFFECTS) {
    ec.append(h("button", { class: "chip" + (neg ? " neg" : ""), "data-k": k, onclick: (e) => {
      const b = e.currentTarget, on = !b.classList.contains("on");
      if (on && neg) $$("#effectChips .chip").forEach((c) => c.classList.remove("on"));
      if (on && !neg) $$("#effectChips .chip.neg").forEach((c) => c.classList.remove("on"));
      b.classList.toggle("on", on);
    } }, l));
  }
  const mc = $("#magChips");
  for (const l of MAGS) mc.append(h("button", { class: "chip", "data-k": l, onclick: (e) => {
    const b = e.currentTarget, on = !b.classList.contains("on");
    $$("#magChips .chip").forEach((c) => c.classList.remove("on"));
    b.classList.toggle("on", on);
  } }, l));
}
const hasSelections = () => $$("#effectChips .chip.on, #magChips .chip.on").length > 0 || $("#obsNotes").value.trim() !== "";
function clearSelections() { $$("#effectChips .chip, #magChips .chip").forEach((c) => c.classList.remove("on")); $("#obsNotes").value = ""; }

function setCurrent(tx, keep = false) {
  current = tx;
  if (!keep) clearSelections();
  $("#obsEmpty").classList.toggle("hidden", !!tx);
  $("#obsBody").classList.toggle("hidden", !tx);
  $("#obsCard").classList.toggle("pending", !!tx);
  if (!tx) return;
  $("#obsName").textContent = niceName(tx.name);
  $("#btnObsRepeat").textContent = `Send “${niceName(tx.name)}” again`;
  $("#obsArgs").textContent = argStr(tx.name, tx.args) + `  ·  ${tx.id} @ ${fmtT(tx.t)}`;
}
function focusObs(tx) {
  if (!pending.includes(tx)) pending.push(tx);
  setCurrent(tx); updateQueue();
  $("#obsCard").scrollIntoView({ behavior: "smooth", block: "nearest" });
}
function updateQueue() {
  const others = pending.filter((p) => p !== current).length;
  $("#obsQueue").textContent = others ? `${others} more waiting` : "";
}
function nextPending() {
  pending = pending.filter((p) => p !== current);
  setCurrent(pending.length ? pending[pending.length - 1] : null);
  updateQueue();
}
$("#btnObsSave").onclick = () => {
  if (!current) return;
  const effects = $$("#effectChips .chip.on").map((c) => c.dataset.k);
  const magnitude = $("#magChips .chip.on")?.dataset.k || null;
  const notes = $("#obsNotes").value.trim();
  if (!effects.length && !notes) return toast("Pick at least one effect (or 'Nothing happened').");
  send({ op: "label", ref: current.id, ref_name: current.name, ref_args: current.args, effects, magnitude, notes });
  const tx = txIndex.get(current.id);
  if (tx) {
    tx.badges.append(h("span", { class: "badge lab" }, effects.map((e) => EFFECT_LABEL[e]).join(", ") || "noted"));
    tx.lab?.remove();
  }
  toast("Saved.");
  nextPending();
};
$("#btnObsSkip").onclick = nextPending;
$("#btnObsRepeat").onclick = () => {
  if (!current) return;
  carry = true;
  pending = pending.filter((p) => p !== current);
  if (current.name === "joystick_drag") {
    const a = current.args;
    send({ op: "cmd", name: "joy_pulse", args: { x: a.peak_x, y: a.peak_y, duration: Math.max(0.3, a.duration) } });
  } else if (current.name === "enable_events") {
    carry = false;
  } else {
    send({ op: "cmd", name: current.name, args: current.args || {} });
  }
};

// ---------------------------------------------------------------- wheel + mapping
function ctlForCode(cmd) {
  const counts = {};
  for (const b of mapping.buttons || [])
    for (const f of b.frames || []) if (f.cmd === cmd) counts[b.physical.control] = (counts[b.physical.control] || 0) + 1;
  const best = Object.entries(counts).sort((a, b) => b[1] - a[1])[0];
  if (best) return { id: best[0], confirmed: true };
  return GUESS[cmd] ? { id: GUESS[cmd], confirmed: false } : null;
}
function flash(id) {
  const g = document.querySelector(`#wheel .ctl[data-ctl="${id}"]`);
  if (!g) return;
  g.classList.remove("flash"); void g.getBBox(); g.classList.add("flash");
  clearTimeout(g._t); g._t = setTimeout(() => g.classList.remove("flash"), 650);
}
$$("#wheel .ctl").forEach((g) => (g.onclick = () => selectCtl(g.dataset.ctl)));
function selectCtl(id) {
  selectedCtl = id;
  $$("#wheel .ctl").forEach((g) => g.classList.toggle("selected", g.dataset.ctl === id));
  $("#mapCtl").textContent = CONTROLS[id].name;
  const sel = $("#mapGesture"); sel.innerHTML = "";
  for (const g of CONTROLS[id].gestures) sel.append(h("option", { value: g }, g));
  sel.append(h("option", { value: "__other" }, "something else…"));
  $("#mapGestureOther").classList.add("hidden");
  $("#btnArm").disabled = false;
}
$("#mapGesture").onchange = (e) => $("#mapGestureOther").classList.toggle("hidden", e.target.value !== "__other");
function gestureText() {
  const v = $("#mapGesture").value;
  return v === "__other" ? ($("#mapGestureOther").value.trim() || "other") : v;
}
$("#btnArm").onclick = arm;
$("#btnCapRedo").onclick = arm;
function arm() {
  if (!selectedCtl) return;
  if (conn !== "connected") toast("Not connected — connect first so the gimbal can report presses.");
  capture = { control: selectedCtl, gesture: gestureText(), frames: [], t0: Date.now() };
  $("#capture").classList.remove("hidden", "done");
  $("#capFrames").innerHTML = "";
  $("#capNotes").value = "";
  $("#capTitle").textContent = `Listening — now do: ${CONTROLS[selectedCtl].name} · ${capture.gesture}`;
  $("#capFrames").append(h("div", { class: "small", id: "capEmpty" }, "Nothing received yet. If nothing ever arrives, save anyway — 'this control sends no BLE event' is a finding too."));
}
function addCapFrame(m) {
  $("#capEmpty")?.remove();
  const noise = m.kind === "button" && m.cmd === 165 && capture.control !== "touch";
  const f = { cmd: m.cmd, frame: m.frame, label: m.label || null, payload: m.payload || "", kind: m.kind, dt: (Date.now() - capture.t0) / 1000 };
  const cb = h("input", { type: "checkbox", checked: !noise });
  f._cb = cb;
  capture.frames.push(f);
  $("#capFrames").append(h("label", { class: noise ? "noise" : "" }, cb,
    `+${f.dt.toFixed(2)}s  ${m.label || m.kind}  (cmd ${m.cmd}/${m.frame})${noise ? "  ← touch ring brushed?" : ""}`));
  $("#capTitle").textContent = `Got ${capture.frames.length} frame(s) — ${CONTROLS[capture.control].name} · ${capture.gesture}`;
}
$("#btnCapSave").onclick = () => {
  if (!capture) return;
  const frames = capture.frames.filter((f) => f._cb.checked).map(({ _cb, ...f }) => f);
  send({ op: "label", physical: { control: capture.control, control_name: CONTROLS[capture.control].name, gesture: capture.gesture },
    frames, notes: $("#capNotes").value.trim() });
  toast(`Saved: ${CONTROLS[capture.control].name} · ${capture.gesture} → ${frames.map((f) => f.label || f.cmd + "/" + f.frame).join(", ") || "no event"}`);
  capture = null;
  $("#capture").classList.add("hidden");
};
$("#btnCapCancel").onclick = () => { capture = null; $("#capture").classList.add("hidden"); };

// ---------------------------------------------------------------- status bytes
function onStatus(m) {
  if (m.battery != null) $("#battery").textContent = `Battery ${m.battery}%`;
  const bytes = m.payload ? m.payload.split(" ") : [];
  const grid = $("#statusGrid");
  while (grid.children.length < bytes.length) {
    const i = grid.children.length;
    grid.append(h("div", { class: "byte", title: `byte ${i}` }, h("span", { class: "i" }, i), h("span", { class: "v" }), h("span", { class: "d" })));
  }
  bytes.forEach((b, i) => {
    const cell = grid.children[i];
    cell.querySelector(".v").textContent = b.toUpperCase();
    cell.querySelector(".d").textContent = parseInt(b, 16);
    if (statusPrev[i] !== undefined && statusPrev[i] !== b) {
      statusEver.add(i);
      cell.classList.add("changed", "ever");
      setTimeout(() => cell.classList.remove("changed"), 700);
      if (i !== 0) {
        const x = parseInt(statusPrev[i], 16) ^ parseInt(b, 16);
        const bits = [...Array(8).keys()].filter((k) => x & (1 << k))
          .map((k) => `bit 0x${(1 << k).toString(16).padStart(2, "0")} ${parseInt(b, 16) & (1 << k) ? "on" : "off"}`).join(", ");
        addEv("status", m.t, h("span", {}, `status byte ${i}: ${statusPrev[i]} → ${b}  (${bits})`));
      }
    }
    statusPrev[i] = b;
  });
}

// ---------------------------------------------------------------- findings
function renderFindings() {
  // code map
  const codes = {};
  for (const b of mapping.buttons || []) for (const f of b.frames || []) {
    const c = (codes[f.cmd] ||= { ctl: {}, subs: new Set() });
    c.ctl[b.physical.control_name] = (c.ctl[b.physical.control_name] || 0) + 1;
    c.subs.add(f.label ? f.label.split(":")[1] : "frame " + f.frame);
  }
  const cm = $("#codeMap");
  const codeRows = Object.keys({ ...CMD_NAMES, ...codes }).map(Number).filter((c) => c >= 160 && c <= 168).sort((a, b) => a - b);
  cm.replaceChildren(h("table", { class: "f" },
    h("tr", {}, h("th", {}, "cmd"), h("th", {}, "app name"), h("th", {}, "you mapped it to"), h("th", {}, "sub-events")),
    codeRows.map((c) => h("tr", {}, h("td", { class: "mono" }, c), h("td", {}, CMD_NAMES[c] || "?"),
      h("td", {}, codes[c] ? Object.entries(codes[c].ctl).map(([n, k]) => h("span", { class: "tag" }, `${n} ×${k}`)) : h("span", { class: "small" }, "—")),
      h("td", { class: "small" }, codes[c] ? [...codes[c].subs].join(", ") : "")))));

  const obs = mapping.observations || [];
  $("#obsFindings").replaceChildren(obs.length ? h("table", { class: "f" },
    h("tr", {}, h("th", {}, "command"), h("th", {}, "you saw"), h("th", {}, "notes"), h("th", { class: "x" })),
    obs.map((o, i) => h("tr", {},
      h("td", {}, h("b", {}, niceName(o.ref_name)), h("div", { class: "small" }, argStr(o.ref_name, o.ref_args))),
      h("td", {}, (o.effects || []).map((e) => h("span", { class: "tag" }, EFFECT_LABEL[e] || e)), o.magnitude ? h("span", { class: "tag" }, o.magnitude) : null),
      h("td", { class: "small" }, o.notes || ""),
      h("td", { class: "x" }, h("button", { class: "del", title: "delete", onclick: () => send({ op: "delete_label", bucket: "observations", index: i }) }, "×"))))
  ) : h("div", { class: "small" }, "None yet."));

  const btns = mapping.buttons || [];
  $("#btnFindings").replaceChildren(btns.length ? h("table", { class: "f" },
    h("tr", {}, h("th", {}, "you did"), h("th", {}, "gimbal sent"), h("th", {}, "notes"), h("th", { class: "x" })),
    btns.map((b, i) => h("tr", {},
      h("td", {}, h("b", {}, b.physical.control_name), h("div", { class: "small" }, b.physical.gesture)),
      h("td", { class: "mono small" }, (b.frames || []).length ? b.frames.map((f) => h("div", {}, `${f.label || f.kind} (${f.cmd}/${f.frame})`)) : "no event"),
      h("td", { class: "small" }, b.notes || ""),
      h("td", { class: "x" }, h("button", { class: "del", title: "delete", onclick: () => send({ op: "delete_label", bucket: "buttons", index: i }) }, "×"))))
  ) : h("div", { class: "small" }, "None yet."));
}

// ---------------------------------------------------------------- joystick
const pad = $("#pad"), knob = $("#knob");
let padVec = { x: 0, y: 0 }, padActive = false, keys = new Set(), lastSent = { x: 0, y: 0 };
const cap = () => Number($("#cap").value);
$("#cap").oninput = () => ($("#capOut").textContent = $("#cap").value);
function padMove(e) {
  const r = pad.getBoundingClientRect(), R = (r.width - knob.offsetWidth) / 2;
  let dx = e.clientX - (r.left + r.width / 2), dy = e.clientY - (r.top + r.height / 2);
  const d = Math.hypot(dx, dy);
  if (d > R) { dx *= R / d; dy *= R / d; }
  knob.style.transform = `translate(${dx}px, ${dy}px)`;
  padVec = { x: Math.round((dx / R) * cap()), y: Math.round((-dy / R) * cap()) };
}
pad.addEventListener("pointerdown", (e) => {
  if (conn !== "connected") return toast("Connect the gimbal to use the joystick.");
  if (padActive || e.button !== 0) return;
  padActive = true; pad.classList.add("active"); pad.setPointerCapture(e.pointerId); padMove(e);
});
pad.addEventListener("pointermove", (e) => padActive && padMove(e));
const padUp = () => { if (!padActive) return; padActive = false; pad.classList.remove("active"); knob.style.transform = ""; padVec = { x: 0, y: 0 }; };
pad.addEventListener("pointerup", padUp);
pad.addEventListener("pointercancel", padUp);
pad.addEventListener("lostpointercapture", padUp);
function joyReset() { padUp(); keys.clear(); }

const typing = () => ["INPUT", "TEXTAREA", "SELECT"].includes(document.activeElement?.tagName);
const ARROWS = { ArrowLeft: 1, ArrowRight: 1, ArrowUp: 1, ArrowDown: 1 };
addEventListener("keydown", (e) => {
  if (e.key === "Escape") { if (conn === "connected") stopAll(); return; }
  if (typing() || $("#setup").open || e.metaKey || e.ctrlKey || e.altKey ||
      (e.key === " " && document.activeElement?.matches("button, summary"))) return;
  if (conn !== "connected") return;
  if (ARROWS[e.key]) { e.preventDefault(); keys.add(e.key); }
  else if (e.key === " ") { e.preventDefault(); if (!e.repeat) send({ op: "cmd", name: "back_center", args: {} }); }
  else if (e.key === "r" || e.key === "R") { if (!e.repeat) send({ op: "cmd", name: "toggle_vh", args: {} }); }
});
addEventListener("keyup", (e) => keys.delete(e.key));
addEventListener("blur", joyReset);
document.addEventListener("visibilitychange", joyReset);
$("#btnRecenter").onclick = () => send({ op: "cmd", name: "back_center", args: {} });
$("#btnRotate").onclick = () => send({ op: "cmd", name: "toggle_vh", args: {} });

setInterval(() => {
  let v = padVec;
  if (!padActive && keys.size) {
    const c = cap();
    v = { x: ((keys.has("ArrowRight") ? 1 : 0) - (keys.has("ArrowLeft") ? 1 : 0)) * c,
          y: ((keys.has("ArrowUp") ? 1 : 0) - (keys.has("ArrowDown") ? 1 : 0)) * c };
  }
  const active = v.x !== 0 || v.y !== 0;
  if (conn === "connected" && (active || lastSent.x !== 0 || lastSent.y !== 0)) {
    send({ op: "joy", x: v.x, y: v.y });
    lastSent = v;
  }
  if (active || $("#joyOut").textContent !== "x 0 · y 0") $("#joyOut").textContent = `x ${v.x} · y ${v.y}`;
}, 100);

// ---------------------------------------------------------------- iPhone remote
const REMOTE_LABEL = { shutter: "shutter", zoom_in: "zoom +", zoom_out: "zoom −", next_lens: "next lens" };
$$("[data-remote]").forEach((b) => (b.onclick = () => send({ op: "remote", action: b.dataset.remote })));
function syncRemote(peers) {
  const n = (peers || []).filter((p) => p.browser === "Flow Lab app").length;
  $$("[data-remote]").forEach(b => b.disabled = !n);
  $("#remoteHint").textContent = hubKind === "iPhone" ? "live from the CameraMCP app"
    : n ? `CameraMCP app connected${n > 1 ? " ×" + n : ""}` : "no CameraMCP app connected";
  $("#remoteHint").classList.toggle("warn", !n);
}

// ---------------------------------------------------------------- typed values
const numIn = (id) => Number($(id).value) || 0;
$("#jraw").onchange = () => {
  const raw = $("#jraw").checked;
  $("#lblJx").textContent = raw ? "byte 0" : "x · pan (+ right)";
  $("#lblJy").textContent = raw ? "byte 1" : "y · tilt (+ up)";
};
$("#formJoy").onsubmit = (e) => {
  e.preventDefault();
  if (conn !== "connected") return toast("Connect first.");
  joyReset();
  const a = numIn("#jx"), b = numIn("#jy"), duration = numIn("#jdur") || 1;
  if ($("#jraw").checked) send({ op: "cmd", name: "joy_raw", args: { b0: a, b1: b, duration } });
  else send({ op: "cmd", name: "joy_pulse", args: { x: a, y: b, duration } });
};
$("#formAngle").onsubmit = (e) => {
  e.preventDefault();
  if (conn !== "connected") return toast("Connect first.");
  send({ op: "cmd", name: "move_angle", args: { yaw: numIn("#ayaw"), pitch: numIn("#apitch"), roll: numIn("#aroll") } });
};

// ---------------------------------------------------------------- misc
let toastT;
function toast(msg) {
  const t = $("#toast"); t.textContent = msg; t.classList.add("show");
  clearTimeout(toastT); toastT = setTimeout(() => t.classList.remove("show"), 2600);
}

buildChips();
addEventListener("DOMContentLoaded", () => {
  setConn({ conn: "offline", msg: "Open CameraMCP on the iPhone to connect." });
  syncRemote([]);
  if (!window.Studio.standalone) connectWS();
});
