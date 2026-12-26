// Browser smoke tests. Run with node --test tools/test_web.cjs and Chrome + playwright-core.
// Intercept the hub in the browser so no action can reach hardware.
const { test } = require("node:test");
const assert = require("node:assert/strict");
const path = require("node:path");
const { chromium } = require("playwright-core");

test("CameraMCP camera, remote and gimbal", {timeout: 20000}, async t => {
  const browser = await chromium.launch({ channel: "chrome" });
  t.after(() => browser.close());
  const page = await browser.newPage();
  page.setDefaultTimeout(4000);
  const web = path.resolve(__dirname, "../web");
  const errors = [], sent = [];
  let socket, onReconnect, onStop;
  const reconnected = new Promise(resolve => { onReconnect = resolve; });
  const stopped = new Promise(resolve => { onStop = resolve; });
  const state = {
    running: true, live_view: true, mode: "photo", recording: false,
    zoom: 1, zoom_range: [.5, 10], lenses: [.5, 1, 2, 3], iso: 150, iso_range: [40, 800],
    exposure: "auto", exposure_bias_ev: 0, exposure_bias_range: [-3, 3], shutter_seconds: 1/60,
    white_balance: "auto", white_balance_kelvin: 5000, white_balance_tint: 15,
    focus: "auto", focus_position: .3, video_format: "HD 24", video_formats: ["HD 24","4K 30"]
  };
  const phone = {id:"camera", kind:"camera", title:"iPhone camera", controls:[], state};
  const gimbal = {id:"gimbal", kind:"gimbal", title:"Gimbal", controls:[], state:{}};
  const hello = {type:"hello", hub:{kind:"iPhone"}, conn:"connected", catalog:[], devices:[phone, gimbal], peers:[], mapping:{}};
  page.on("pageerror", e => errors.push(e.message));
  await page.route("**/*", route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    if (file === "api/status") return route.fulfill({json:{devices:[phone]}});
    if (file.startsWith("img/")) return route.abort();
    return route.fulfill({path:path.join(web, file === "camera.mjpg" ? "lake.jpg" : file || "index.html")});
  });
  await page.routeWebSocket("**/ws*", ws => {
    if (socket) onReconnect();
    socket = ws;
    ws.onMessage(raw => {
      const msg = JSON.parse(raw);
      if (!["ping","whoami"].includes(msg.op)) sent.push(msg);
      if (msg.op === "stop") onStop();
      if (msg.op === "call" && msg.name !== "list_formats") ws.send(JSON.stringify({type:"result", id:msg.id, ok:true}));
    });
  });
  await page.goto("https://flow.test/");
  const click = selector => page.click(selector);
  for (const width of [320,390,768,1024,1280,1440,1920]) {
    await page.setViewportSize({width,height:850});
    assert(await page.evaluate(() => document.body.scrollWidth <= innerWidth), "Overflow at "+width);
  }
  await click("[data-dial=iso]");
  await page.selectOption("#iso","400");
  assert.equal(await page.textContent("[data-dial=exposure] strong"),"M");
  await click("#settings");
  await click("#reset");
  await click("#shutter");
  await click("[data-mode=video]");
  await click("#shutter");
  await page.waitForSelector("#record");
  await click("#shutter");
  await click("[data-mode=photo]");
  assert.deepEqual(sent, [], "Demo controls must remain local");

  socket.send(JSON.stringify(hello));
  await page.waitForSelector("#source.live");
  await click("#lenses button:last-child");
  await click("#lock");
  await click("#shutter");
  await click("[data-dial=shutter]");
  await page.selectOption("#duration","125");
  await click("#closeDial");
  await click("#btnRecenter");
  await click("#btnRotate");
  await click("#btnStop");
  await stopped;
  assert.deepEqual(sent.map(m => m.name || m.op),
    ["set_zoom","focus_at","shutter","set_exposure","back_center","toggle_vh","stop"]);
  assert.deepEqual(sent[0].args, {zoom:3});
  assert.deepEqual(sent[1].args, {x:.5,y:.5,lock:true});
  assert.deepEqual(sent[3].args, {mode:"manual",shutter_seconds:.008});

  // A camera can report different capabilities after changing lenses. A stale
  // list_formats reply must not put back resolutions from the previous lens.
  phone.controls = [{name:"list_formats",read_only:true}];
  Object.assign(state,{facing:"back",photo_format:"heif",photo_megapixels:48,photo_quality:"balanced",
    exposure_mode:"iso_priority",battery_pct:72,storage_free_gb:21.5});
  socket.send(JSON.stringify({...hello,access:"control"}));
  await page.getByText("HEIF · 48 MP",{exact:true}).waitFor();
  assert.equal(await page.textContent("[data-dial=exposure] strong"),"ISO");
  await click("#formatButton");
  const first = sent.find(m=>m.name === "list_formats");
  assert(first);
  Object.assign(state,{facing:"front",photo_megapixels:12,lenses:[1],has_torch:false});
  socket.send(JSON.stringify({type:"device",id:"camera",state}));
  await page.getByText("HEIF · 12 MP",{exact:true}).waitFor();
  const latest = sent.at(-1);
  assert.equal(latest.name,"list_formats");
  assert.notEqual(latest.id,first.id);
  const formats = (id,sizes) => socket.send(JSON.stringify({type:"result",id,ok:true,result:{
    photo:{formats:["heif","jpeg"],megapixels:sizes,quality:["speed","balanced"]}
  }}));
  formats(latest.id,[12]);
  formats(first.id,[12,48]);
  await page.waitForSelector("#photoType:enabled");
  assert.deepEqual(await page.locator("#photoSize option").allTextContents(),["12 MP"]);
  assert(await page.isDisabled("#torch"));
  assert.equal(await page.locator("#lenses button").count(),1);
  await page.selectOption("#photoType","jpeg");
  await click("#closeDial");
  assert.equal(sent.at(-1).name,"set_photo_format");
  assert.deepEqual(sent.at(-1).args,{format:"jpeg"});
  // Found live: a speed picked right after Shutter priority, before the phone's state came
  // back, was sent as manual. This mock never echoes state, so it is always "before".
  await click("[data-dial=exposure]");
  await click("[data-exposure=shutter_priority]");
  await click("#closeDial");
  await click("[data-dial=shutter]");
  await page.selectOption("#duration","250");
  await click("#closeDial");
  assert.deepEqual(sent.slice(-2).map(m => m.args),
    [{mode:"shutter_priority"},{mode:"shutter_priority",shutter_seconds:.004}]);

  await click("nav a[href='#devices']");
  await page.waitForSelector("#devices:visible");
  assert.equal(await page.getAttribute("#stream","src"),null);
  assert.match(await page.innerText("#cameraDetails"),/72%/);
  assert.match(await page.innerText("#cameraDetails"),/21.5 GB/);
  await click("nav a[href='#camera']");
  await page.waitForSelector("#source.live");
  await page.selectOption("#timer","3");
  await click("#shutter");
  await page.waitForSelector("#counter:not(:empty)");
  await socket.close();
  await page.waitForSelector("#shutter:disabled");
  assert.equal(await page.textContent("#counter"),"");

  await reconnected;
  socket.send(JSON.stringify({...hello, hub:{kind:"Mac"}, devices:[], peers:[{browser:"Flow Lab app",kind:"iPhone",id:"f"}]}));
  await page.waitForSelector("#remoteInfo:visible");
  await click("#shutter");
  await click("#lenses button:last-child");
  await click("#remoteSetup");
  await page.waitForSelector("#setup[open]");
  assert.deepEqual(sent.slice(-2), [{op:"remote",action:"shutter"},{op:"remote",action:"zoom_in"}]);
  assert.deepEqual(errors,[]);
});

// The gimbal add-on (docs/designs/camera-first-cut.md): off on the public demo and on a phone
// hub that says so; a later hello can switch it on.
test("No gimbal anywhere while the add-on is off", {timeout: 20000}, async t => {
  const browser = await chromium.launch({ channel: "chrome" });
  t.after(() => browser.close());
  const page = await browser.newPage();
  page.setDefaultTimeout(4000);
  const web = path.resolve(__dirname, "../web");
  const errors = [];
  let socket;
  page.on("pageerror", e => errors.push(e.message));
  await page.route("**/*", route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    if (file.startsWith("img/") || file === "camera.mjpg" || file.startsWith("api/")) return route.abort();
    return route.fulfill({path:path.join(web, file || "index.html")});
  });
  await page.routeWebSocket("**/ws*", ws => { socket = ws; ws.onMessage(() => {}); });
  const camera = {id:"camera", kind:"camera", title:"iPhone camera", controls:[], state:{running:true, live_view:false}};
  const hello = {type:"hello", hub:{kind:"iPhone", links:[{via:"Wi-Fi", url:"http://10.0.0.2:8360/?k=x", mcp:"http://10.0.0.2:8360/mcp?k=x"}]},
    conn:"disconnected", catalog:[], devices:[camera], peers:[], mapping:{}, addons:{}};
  const visibleText = () => page.evaluate(() => document.body.innerText);
  const noGimbal = async where => {
    const text = await visibleText();
    for (const word of [/gimbal/i]) assert.doesNotMatch(text, word, where);
  };

  await page.goto("https://flow.test/#lab");
  for (let i = 0; !socket && i < 50; i++) await new Promise(r => setTimeout(r, 50));
  await noGimbal("before the first hello");
  socket.send(JSON.stringify(hello));
  await page.waitForFunction(() => document.documentElement.dataset.gimbal === "off");
  assert.equal(new URL(page.url()).hash, "#camera", "the Lab page is not reachable");
  await noGimbal("camera page");
  await page.click("nav a[href='#devices']");
  await page.waitForSelector("#devices:visible");
  assert.equal((await page.innerText("nav a[href='#devices']")).trim(), "Connect");
  await noGimbal("connect page");
  await page.click("#mcp");
  await page.waitForSelector("#setup[open]");
  await noGimbal("MCP setup");
  await page.click("#dismiss");

  const gimbal = {id:"gimbal", kind:"gimbal", title:"Gimbal", controls:[], state:{}};
  socket.send(JSON.stringify({...hello, devices:[camera, gimbal], addons:{testgimbal:true}}));
  await page.waitForFunction(() => document.documentElement.dataset.gimbal === "on");
  assert.equal((await page.innerText("nav a[href='#devices']")).trim(), "Devices");
  assert(await page.isVisible("nav a[href='#lab']"));
  await page.click("nav a[href='#camera']");
  await page.waitForSelector("section.rig", {state:"visible"});
  assert.deepEqual(errors, []);
});

test("Camera layout, monitor preferences and format changes stay local in demo mode", async t => {
  const browser = await chromium.launch({channel:"chrome"});
  t.after(() => browser.close());
  const page = await browser.newPage();
  page.setDefaultTimeout(3000);
  const errors = [];
  page.on("pageerror", e => errors.push(e.message));
  await page.route("**/*", route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    if (file.startsWith("img/")) return route.abort();
    return route.fulfill({path:path.resolve(__dirname,"../web", file || "index.html")});
  });
  await page.routeWebSocket("**/*", () => errors.push("Unexpected socket in demo mode"));
  await page.goto("https://flow.test/?demo=1");
  const shutter = page.locator("#shutter");
  for (const [width,height] of [[320,568],[390,844],[568,320],[844,390],[1440,900]]) {
    await page.setViewportSize({width,height});
    const before = await shutter.boundingBox();
    assert(before.y + before.height <= height, "Shutter clipped at "+width);
    const first = await page.locator("[data-dial=exposure]").boundingBox();
    const last = await page.locator("[data-dial=focus]").boundingBox();
    assert.equal(first.y === last.y,width < height,"Readout orientation at "+width);
    await page.click("[data-dial=white]");
    assert(await page.isVisible("#kelvin"));
    await page.click("[data-dial=shutter]");
    assert(await page.isHidden("#kelvin"));
    assert(await page.isHidden("#angle"));
    assert.deepEqual(await shutter.boundingBox(),before);
    await page.keyboard.press("Escape");
    assert(await page.isHidden("#drawer"));
    // Found live on a 390-wide phone: "iPhone connected directly" covered the format pill.
    // Messages sit at the top of the viewfinder, clear of the camera header.
    await page.evaluate(() => { const t = document.querySelector("#toast"); t.textContent = "iPhone connected directly"; t.classList.add("show"); });
    const message = await page.locator("#toast").boundingBox(), view = await page.locator("#view").boundingBox();
    for (const pill of ["#source","#formatButton"]) {
      const box = await page.locator(pill).boundingBox();
      assert(message.y >= box.y + box.height, `Message covers ${pill} at ${width}x${height}`);
    }
    assert(message.y + message.height <= view.y + view.height, "Message below the viewfinder at "+width);
    await page.evaluate(() => document.querySelector("#toast").classList.remove("show"));
  }
  await page.click("#formatButton");
  await page.selectOption("#photoSize","48");
  assert.equal(await page.textContent("#formatButton span"),"HEIF · 48 MP");
  await page.click("[data-mode=video]");
  await page.click("#formatButton");
  await page.selectOption("#format","HD 60");
  assert.equal(await page.textContent("#formatButton span"),"HD 60 · SDR");
  await shutter.click();
  assert(await page.isHidden("#drawer"));
  assert(await page.isHidden("#formatButton"));
  assert(await page.isDisabled("[data-mode=photo]"));
  await shutter.click();
  await page.click("#monitor");
  await page.click("#gridToggle");
  assert(await page.isHidden("#drawer"));
  await page.reload();
  assert(await page.isVisible("#thirds"));
  await page.click("#monitor");
  await page.click("#clearTools");
  assert(await page.isHidden("#thirds"));
  assert.deepEqual(errors,[]);
});
