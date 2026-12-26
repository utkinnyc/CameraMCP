"use strict";
/* CameraMCP — device panels.
 *
 * On the phone hub every device (the iPhone camera, the gimbal, later other accessories) lists
 * its controls once, and the hub sends that list in `hello.devices`. This file draws a panel
 * from the list, so a control added to a driver shows up here with no change to the page.
 * The gimbal keeps its own richer cards (joystick, command catalog), so it is skipped here.
 * The Mac Lab sends no `devices`, and then this file does nothing.
 * Uses $, h, send and toast from app.js (loaded first).
 */
(() => {
  const box = document.getElementById("devicePanel");
  if (!box) return;
  let devices = [];
  const SKIP_STATE = new Set(["zoom_range", "exposure_bias_range", "iso_range", "video_formats", "shutter_seconds",
    "has_torch", "lenses", "unavailable", "running"]);

  function onMsg(m) {
    if (m.type === "hello") {
      devices = (m.devices || []).filter((d) => d.id !== "gimbal");
      render();
    } else if (m.type === "device") {
      const d = devices.find((x) => x.id === m.id);
      if (d) { d.state = m.state; renderState(d); }
    } else if (m.type === "result" && m.ok === false) {
      toast(m.error);
    }
  }

  const nice = (k) => k.replace(/_/g, " ");
  function fmt(v) {
    if (v === true) return "on";
    if (v === false) return "off";
    if (typeof v === "number") return String(Math.round(v * 100) / 100);
    return String(v);
  }

  function renderState(d) {
    const el = box.querySelector(`[data-state="${d.id}"]`);
    if (!el) return;
    const s = d.state || {};
    const chips = [];
    if (s.running === false) chips.push(h("span", { class: "chip warn" }, s.unavailable || "not running: open the camera screen in the app"));
    for (const [k, v] of Object.entries(s)) {
      if (SKIP_STATE.has(k) || v === null || typeof v === "object") continue;
      chips.push(h("span", { class: "chip" + (k === "recording" && v ? " rec" : "") }, h("i", {}, nice(k)), " ", fmt(v)));
    }
    el.replaceChildren(...chips);
  }

  function input(p) {
    if (p.type === "boolean") return h("select", { "data-p": p.name }, h("option", { value: "true" }, "on"), h("option", { value: "false" }, "off"));
    if (p.type === "choice") return h("select", { "data-p": p.name }, (p.choices || []).map((c) => h("option", { value: c }, c)));
    if (p.options) return h("select", { "data-p": p.name }, p.options.map(([v, l]) => h("option", { value: v, selected: v === p.default ? "" : null }, l)));
    if (p.type === "string") return h("input", { "data-p": p.name, type: "text", value: p.default ?? "", placeholder: p.name });
    return h("input", { "data-p": p.name, type: "number", value: p.default ?? "", min: p.min, max: p.max, step: p.step < 1 ? "any" : p.step, placeholder: p.name });
  }
  function readArgs(row, c) {
    const args = {};
    for (const p of c.params || []) {
      const el = row.querySelector(`[data-p="${p.name}"]`);
      if (!el || el.value === "") continue;
      args[p.name] = p.type === "boolean" ? el.value === "true" : p.type === "choice" || p.type === "string" ? el.value : Number(el.value);
    }
    return args;
  }

  function render() {
    const card = box.closest(".card");
    card.classList.toggle("has-devices", devices.length > 0);
    box.replaceChildren(...devices.map((d) => {
      const groups = {};
      for (const c of d.controls) if (!c.read_only) (groups[c.group] ||= []).push(c);
      return h("div", { class: "device" },
        devices.length > 1 ? h("h3", {}, d.title) : null,
        h("div", { class: "dev-state", "data-state": d.id }),
        Object.entries(groups).map(([g, list]) => h("div", { class: "dev-group" },
          h("div", { class: "group-h" }, g),
          h("div", { class: "dev-ctls" }, list.map((c) => {
            const row = h("div", { class: "dev-ctl" + (c.params ? " with-params" : ""), title: c.desc || "" });
            const go = h("button", { class: "btn sm" + (c.name === "shutter" ? " primary" : "") }, c.label);
            go.onclick = () => send({ op: "call", id: window.Studio.requestId(), device: d.id, name: c.name, args: readArgs(row, c) });
            row.append(go, ...(c.params || []).map((p) => h("label", { class: "dev-p" }, h("span", {}, nice(p.name) + (p.unit ? ` (${p.unit})` : "")), input(p))));
            return row;
          })))));
    }));
    devices.forEach(renderState);
  }

  window.Devices = { onMsg };
})();
