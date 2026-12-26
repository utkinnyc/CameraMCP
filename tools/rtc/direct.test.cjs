// From the root after build_fixture.sh, with playwright-core and Chrome installed.
const {test} = require("node:test");
const assert = require("node:assert/strict");
const {spawn} = require("node:child_process");
const {once} = require("node:events");
const {chromium} = require("playwright-core");
const fs = require("node:fs");
const tmp = process.env.RTC_TMP;

test("pair from a QR, stream from Swift and drive the phone without signaling", {timeout:45000}, async t => {
  const service = process.env.RTC_LAUNCHER
    ? spawn(process.env.RTC_LAUNCHER,[],{env:{...process.env,FLOWLAB_IP:"127.0.0.1"}})
    : spawn(tmp+"/flowlab",["-web","web","-lan-ip","127.0.0.1"]);
  t.after(()=>service.kill());
  const [line] = await once(service.stderr,"data");
  assert.match(line.toString(), /CameraMCP on/);
  const browser = await chromium.launch({channel:"chrome"});
  t.after(()=>browser.close());
  const page = await browser.newPage();
  const errors = [], requests = [];
  page.on("pageerror",e=>{console.error(e);errors.push(e.message);});
  page.on("request",r=>requests.push(new URL(r.url()).pathname));
  await page.addInitScript(() => {
    window.RTCPeerConnection = class extends RTCPeerConnection {
      constructor(...args) { super(...args); window.testPC = this; }
    };
  });
  await page.goto("http://127.0.0.1:8787");
  await page.click("#connectPhone");
  await page.waitForSelector(".rtc-pair img:visible");
  await page.click("#dismiss");
  await page.click("#connectPhone");
  const path = tmp+"/invite.png";
  t.after(()=>fs.rmSync(path,{force:true}));
  await page.locator(".rtc-pair img").screenshot({path,timeout:10000});
  const phone = spawn(tmp+"/phone",[path],{stdio:"inherit"});
  const exit = once(phone,"exit");
  t.after(()=>phone.kill());
  await page.waitForSelector("#source.live",{timeout:18000});
  assert.equal(await page.evaluate(()=>hubKind),"iPhone");
  assert.equal(await page.evaluate(()=>document.body.innerText.includes("PRIVATE")),false);
  // Make the signaling service completely unavailable for the rest of the test.
  const stopped = once(service,"exit");
  service.kill();
  await stopped;
  const {codec, frames} = await page.evaluate(async () => {
    const stats = await testPC.getStats();
    const video = [...stats.values()].find(r=>r.type==="inbound-rtp" && r.kind==="video");
    return {codec:stats.get(video.codecId).mimeType, frames:video.framesDecoded};
  });
  assert.equal(codec.toLowerCase(),"video/h264");
  await page.waitForFunction(async frames=>[...(await testPC.getStats()).values()]
    .some(r=>r.type==="inbound-rtp" && r.framesDecoded > frames+10),frames);
  assert.equal(await page.evaluate(()=>document.querySelector("video").videoWidth),640);
  await page.click("#shutter");
  await page.waitForFunction(()=>document.querySelector("#connText").textContent==="Shutter received");
  await page.click("#btnRecenter");
  await page.waitForFunction(()=>document.querySelector("#connText").textContent==="Gimbal centered");
  await page.click("#source");
  await page.getByRole("button",{name:"Pause live view"}).click();
  await page.waitForSelector("#placeholder:visible");
  await page.click("#retry");
  await page.waitForSelector("#source.live");
  await page.waitForFunction(()=>document.querySelector("#connectPhone span").textContent.includes("88%"));
  assert(!requests.some(url=>["/api/status","/camera.mjpg","/ws"].includes(url)));
  await page.click("#source");
  await page.getByRole("button",{name:"Disconnect iPhone"}).click();
  await page.waitForSelector("#sample:visible");
  assert.deepEqual(errors,[]);
  assert.equal((await exit)[0],0);
});
