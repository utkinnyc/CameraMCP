// Live end-to-end test: the studio in Chrome paired over WebRTC with CameraMCP on a real iPhone.
// Every change made in the browser is checked on the phone's own camera screen (WebDriverAgent),
// and changes made on the phone are checked in the browser.
//
// Needs: CameraMCP open on the camera screen, WebDriverAgent running on the phone (WDA_URL),
// the signaling service with this Mac's LAN IP, and Chrome with remote debugging:
//   (cd signal && go build -o /tmp/flowlab .) && /tmp/flowlab -web web -lan-ip <mac-ip>
//   "Google Chrome" --headless=new --remote-debugging-port=9333 --user-data-dir=<tmp>
//   NODE_PATH=<playwright-core> node --test tools/rtc/live_phone.test.cjs
// The studio is opened at 127.0.0.1 (a secure context, so WebCrypto works); the invite still
// names the LAN IP, which is what the phone connects to. LIVE_CAPTURE=1 also takes one photo and
// records a 2 s video, both saved on the phone.
const {test} = require("node:test");
const assert = require("node:assert/strict");
const {execFileSync} = require("node:child_process");
const path = require("node:path");
const {chromium} = require("playwright-core");

const CDP = process.env.CDP_URL || "http://127.0.0.1:9333";
const STUDIO = process.env.STUDIO_URL || "http://127.0.0.1:8787/";
const wda = (...args) => JSON.parse(execFileSync("python3",[path.join(__dirname,"wda.py"),...args],{encoding:"utf8"}).trim().split("\n").at(-1));
const phone = () => wda("state");
const sleep = ms => new Promise(r => setTimeout(r, ms));

async function until(what, read, check, timeout = 8000) {
  const end = Date.now() + timeout;
  let last;
  while (Date.now() < end) {
    last = await read();
    if (check(last)) return last;
    await sleep(400);
  }
  assert.fail(what+": last saw "+JSON.stringify(last));
}

async function web(page) {
  return page.evaluate(() => {
    const out = {};
    for (const b of document.querySelectorAll(".readouts [data-dial]")) out[b.dataset.dial] = b.querySelector("strong").textContent;
    out.format = document.querySelector("#formatButton span").textContent;
    out.lens = [...document.querySelectorAll("#lenses button")].find(b => b.getAttribute("aria-pressed") === "true")?.textContent;
    out.mode = document.querySelector("[data-mode][aria-pressed=true]")?.dataset.mode;
    out.recording = document.querySelector("#shutter").classList.contains("recording");
    return out;
  });
}

// Lens labels differ only in the "×" the selected one carries ("1×" vs "2").
const lensValue = label => label && parseFloat(label);
// In auto modes ISO, shutter and white balance follow the light, and the two screens are read a
// moment apart: compare those within 20%. Everything else must match exactly.
const number = text => /^1\/\d/.test(text) ? 1/+text.slice(2) : parseFloat(text);
const near = (a,b) => a === b || Math.abs(number(a)-number(b)) <= .2*Math.max(number(a),number(b));
function matches(w,p) {
  for (const k of ["exposure","bias","focus","format","mode"]) if (w[k] !== p[k]) return false;
  return ["iso","shutter","white"].every(k => near(w[k],p[k])) && lensValue(w.lens) === lensValue(p.lens);
}

test("studio and iPhone stay in sync over a live WebRTC pairing", {timeout:240000}, async t => {
  const browser = await chromium.connectOverCDP(CDP);
  t.after(() => browser.close().catch(() => {}));
  const context = browser.contexts()[0] || await browser.newContext();
  const page = await context.newPage();
  t.after(() => page.close().catch(() => {}));
  const errors = [];
  page.on("pageerror", e => errors.push(e.message));
  page.setDefaultTimeout(10000);
  await page.addInitScript(() => {
    Object.defineProperty(navigator,"clipboard",{value:{writeText:async text => { window.pairCode = text; }}});
    window.RTCPeerConnection = class extends RTCPeerConnection {
      constructor(...args) { super(...args); window.testPC = this; }
    };
  });
  await page.setViewportSize({width:1440,height:900});
  await page.goto(STUDIO);

  // 1. Pair: the browser's code, entered on the phone, gives live video with no server in between.
  await page.click("#connectPhone");
  await page.getByRole("button",{name:"Copy pairing code"}).click({timeout:15000});
  const code = await page.evaluate(() => window.pairCode);
  assert.match(code,/^flowlab:1:(10|172|192)\.[\d.]+:[A-Za-z0-9+/=]{44}$/);
  wda("pair",code);
  await page.waitForSelector("#source.live",{timeout:30000});
  assert.match(await page.textContent("#connectPhone span"),/^iPhone · \d+%$/);
  const frames = () => page.evaluate(async () => [...(await testPC.getStats()).values()]
    .find(r => r.type === "inbound-rtp" && r.kind === "video")?.framesDecoded || 0);
  const start = await frames();
  await until("live video keeps decoding",frames,n => n > start + 30);
  assert(await page.evaluate(() => document.querySelector("video").videoWidth > 0));

  // 2. On connect the browser shows exactly what the phone shows.
  const original = phone();
  await until("browser readouts match the phone", () => web(page), w => matches(w,phone()));
  const dial = async name => { await page.click(`[data-dial=${name}]`); await page.waitForSelector("#drawer:not([hidden])"); };
  const close = () => page.click("#closeDial");
  t.after(async () => {
    // Put the phone back the way it was, from the phone's own screen where the web can't.
    for (const [mode,label] of [["photo","Photo mode"],["video","Video mode"]])
      if (original.mode === mode && phone().mode !== mode) wda("tap",label);
    if (original.lens && phone().lens !== original.lens) wda("tap",original.lens+" lens");
  });

  // 3. Browser → phone: lens.
  const other = original.lenses.find(l => l !== original.lens);
  if (other) {
    await page.locator("#lenses button",{hasText:String(lensValue(other))}).click();
    await until("phone switched lens",phone,p => p.lens === other);
    await page.locator("#lenses button",{hasText:String(lensValue(original.lens))}).click();
    await until("phone switched back",phone,p => p.lens === original.lens);
  }

  // 4. Browser → phone: exposure mode and manual ISO / shutter.
  await dial("exposure");
  await page.click("[data-exposure=manual]");
  await until("phone in manual exposure",phone,p => p.exposure === "M");
  await close();
  await dial("iso");
  const isoChoices = await page.locator("#iso option").evaluateAll(o => o.map(x => x.value));
  const iso = isoChoices.find(v => +v >= 200 && v !== original.iso) || isoChoices[1];
  await page.selectOption("#iso",iso);
  await until("phone ISO follows the browser",phone,p => p.iso === iso);
  await close();
  await dial("shutter");
  await page.selectOption("#duration","250");
  await until("phone shutter follows the browser",phone,p => p.shutter === "1/250");
  await close();
  await until("browser shows the phone's manual values", () => web(page), w => w.exposure === "M" && w.iso === iso && w.shutter === "1/250");

  // 4b. Shutter priority, then a speed straight away (before the phone's state comes back):
  // the phone must stay in shutter priority, not drop to manual.
  await dial("exposure");
  await page.click("[data-exposure=shutter_priority]");
  await close();
  await dial("shutter");
  await page.selectOption("#duration","125");
  await close();
  await until("phone in shutter priority at the chosen speed",phone,p => p.exposure === "S" && p.shutter === "1/125");

  // 5. Browser → phone: auto exposure with compensation.
  await dial("exposure");
  await page.click("[data-exposure=auto]");
  await until("phone back to auto exposure",phone,p => p.exposure !== "M");
  await close();
  await dial("bias");
  await page.locator("#ev").evaluate(el => { el.value = "0.7"; el.dispatchEvent(new Event("input")); el.dispatchEvent(new Event("change")); });
  await until("phone EV follows the browser",phone,p => p.bias === "+0.7");
  await page.locator("#ev").evaluate(el => { el.value = "0"; el.dispatchEvent(new Event("input")); el.dispatchEvent(new Event("change")); });
  await until("phone EV reset",phone,p => p.bias === "+0.0");
  await close();

  // 6. Browser → phone: white balance.
  await dial("white");
  const wbAuto = page.locator("[data-auto=white_balance]");
  if (await wbAuto.getAttribute("aria-checked") === "true") await wbAuto.click();
  await page.locator("#kelvin").evaluate(el => { el.value = "5000"; el.dispatchEvent(new Event("input")); el.dispatchEvent(new Event("change")); });
  await until("phone white balance follows the browser",phone,p => p.white === "5000K");
  await wbAuto.click();
  await until("browser shows auto WB again", () => wbAuto.getAttribute("aria-checked"), v => v === "true");
  await close();

  // 7. Browser → phone: photo format (from the formats this lens reports).
  await page.click("#formatButton");
  await page.waitForSelector("#photoType:enabled");
  const types = await page.locator("#photoType option").evaluateAll(o => o.map(x => x.value));
  const current = await page.inputValue("#photoType");
  const otherType = types.find(v => v !== current);
  if (otherType) {
    await page.selectOption("#photoType",otherType);
    await until("phone format follows the browser",phone,p => p.format.startsWith(otherType.toUpperCase()));
    await page.selectOption("#photoType",current);
    await until("phone format restored",phone,p => p.format === original.format);
  }
  await close();

  // 8. Browser → phone: video mode, and the format pill follows it on both.
  await page.click("[data-mode=video]");
  const video = await until("phone in video mode",phone,p => p.mode === "video");
  await until("browser shows the phone's video format", () => web(page), w => w.mode === "video" && w.format === video.format);
  await page.click("[data-mode=photo]");
  await until("phone back in photo mode",phone,p => p.mode === "photo");

  // 9. Phone → browser: lens and mode tapped on the iPhone.
  if (other) {
    wda("tap",other+" lens");
    await until("browser follows the phone's lens", () => web(page), w => lensValue(w.lens) === lensValue(other));
    wda("tap",original.lens+" lens");
    await until("browser follows the lens back", () => web(page), w => lensValue(w.lens) === lensValue(original.lens));
  }
  wda("tap","Video mode");
  await until("browser follows the phone into video", () => web(page), w => w.mode === "video");
  wda("tap","Photo mode");
  await until("browser follows the phone into photo", () => web(page), w => w.mode === "photo");

  // 10. Optional: capture from the browser (saves to the phone's library).
  if (process.env.LIVE_CAPTURE === "1") {
    const toast = () => page.evaluate(() => document.querySelector(".toast")?.textContent || "");
    await page.click("#shutter");
    await until("photo confirmed", toast, t => /saved|photo/i.test(t), 15000);
    await page.click("[data-mode=video]");
    await until("phone in video mode",phone,p => p.mode === "video");
    await page.click("#shutter");
    await until("phone recording", phone, p => p.recording);
    assert((await web(page)).recording);
    await sleep(2000);
    await page.click("#shutter");
    await until("phone stopped recording", phone, p => !p.recording, 15000);
    await page.click("[data-mode=photo]");
    await until("phone back in photo mode",phone,p => p.mode === "photo");
  }

  // 11. Restore the original exposure mode on the phone (the browser had changed it).
  if (original.exposure === "S" || original.exposure === "M") {
    await dial("exposure");
    await page.click(`[data-exposure=${original.exposure === "S" ? "shutter_priority" : "manual"}]`);
    await close();
    if (original.shutter) {
      const denominator = original.shutter.split("/")[1];
      if (denominator) {
        await dial("shutter");
        await page.selectOption("#duration",denominator).catch(() => {});
        await close();
      }
    }
    await until("phone exposure restored",phone,p => p.exposure === original.exposure);
  }

  // 12. Disconnect from the browser; the phone drops the link.
  await page.click("#source");
  await page.getByRole("button",{name:"Disconnect iPhone"}).click();
  await page.waitForSelector("#sample:visible");
  assert.deepEqual(errors,[]);
});
