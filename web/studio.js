"use strict";
(() => {
  const direct = window.BrowserPeer;
  const standalone = !!direct || !location.host || location.protocol === "file:" ||
    document.documentElement.hasAttribute("data-static") || new URLSearchParams(location.search).get("demo") === "1";
  const sample = $("#sample"), stream = direct?.video || $("#stream"), view = $("#view"), scene = $("#scene");
  const shutter = $("#shutter"), setup = $("#setup");
  let hub, online = false, camera, remote = false, nextId = 1, page;
  let paused = false, failed = false, streaming = false, loaded = false;
  let countdown, recordingStart, captureRequest, phoneBattery, streamTimeout;
  let access, dial, monitorTimeout, pointTimeout, formatRequest, formatTimeout, formatLens, photoChoices;
  const resetting = new Set();
  const requestId = () => nextId++;
  const demo = {
    mode: "photo", zoom: 1, zoom_range: [.5, 10], lenses: [.5, 1, 2, 5],
    exposure: "auto", iso: 100, iso_range: [25, 6400], shutter_seconds: 1/125,
    exposure_bias_ev: 0, exposure_bias_range: [-2, 2], focus: "auto", focus_position: .64,
    white_balance: "auto", white_balance_kelvin: 5200, white_balance_tint: 0, facing: "back",
    photo_format: "heif", photo_megapixels: 12, photo_quality: "balanced", video_color: "sdr",
    stabilization: true, video_format: "4K 30", video_formats: ["4K 24","4K 30","4K 60","HD 30","HD 60"]
  };
  const samplePhotoChoices = {formats:["heif","jpeg"], megapixels:[12,48], quality:["speed","balanced","quality"]};
  const sampleState = {...demo};
  const isDemo = () => !camera && !remote;
  const state = () => isDemo() ? sampleState : camera?.state || {};
  const ready = () => isDemo() || (online && (remote || camera?.state.running));
  const canControl = () => ready() && access !== "read";
  const visible = () => page === "camera" && !document.hidden;

  function onMsg(m) {
    if (m.type === "hello" || m.type === "peers") {
      if (m.type === "hello") {
        closeDial();
        resetPoint();
        online = true;
        access = m.access;
        captureRequest = null;
        resetting.clear();
        camera = m.devices?.find(d => d.kind === "camera");
        if (camera?.state.recording) recordingStart = Date.now() - (state().recording_seconds || 0)*1000;
        failed = false;
        phoneBattery = m.phone?.battery_pct;
        stopTimer();
      }
      hub = m.hub || hub;
      const relay = !camera && m.peers?.some(p => p.browser === "Flow Lab app");
      if (!!relay !== remote) stopTimer();
      remote = !!relay;
      $("#netCard").hidden = !!direct || (hub?.kind === "iPhone" && !hub.links?.some(link=>link.url));
      $("#btnPair").disabled = false;
      render();
    } else if (m.type === "device" && m.id === camera?.id && camera) {
      if (m.phone) phoneBattery = m.phone.battery_pct;
      const prev = state();
      camera.state = m.state;
      if (m.state.recording) recordingStart = Date.now() - (m.state.recording_seconds || 0)*1000;
      if (prev.facing !== m.state.facing) resetPoint();
      if (prev.mode !== m.state.mode && dial === "format") closeDial();
      if (prev.mode !== m.state.mode || !m.state.running || m.state.recording) stopTimer();
      if (prev.live_view !== m.state.live_view) failed = false;
      const last = m.state.last_capture;
      if (last && last.seconds_ago <= 2 && (!prev.last_capture || prev.last_capture.seconds_ago > last.seconds_ago ||
          prev.last_capture.result !== last.result)) toast(last.result);
      render();
    } else if (m.type === "result") {
      if (formatRequest && m.id === formatRequest) {
        clearTimeout(formatTimeout);
        formatRequest = null;
        photoChoices = m.ok ? m.result?.photo : null;
        render();
      }
      if (m.id === captureRequest) {
        captureRequest = null;
        // Acknowledgement precedes saving. Only last_capture confirms the Photos result.
        render();
      }
      if (resetting.delete(m.id)) {
        if (!m.ok) resetting.clear();
        else if (!resetting.size) toast("Camera adjustments reset");
      }
    }
  }

  function offline() {
    closeDial();
    access = undefined;
    online = false;
    if (direct) {
      resetPoint();
      camera = hub = undefined;
      paused = failed = false;
      sampleState.recording = false;
      if (setup.open) setup.close();
    }
    resetting.clear();
    captureRequest = null;
    stopTimer();
    $("#btnPair").disabled = true;
    $("#pairBox").classList.add("hidden");
    if (hub && setup.open) setup.close();
    syncRemote([]);
    render();
  }

  function call(name, args = {}) {
    if (isDemo()) {
      simulate(name, args);
      render();
      return;
    }
    if (!ready()) return toast("Open the camera screen in CameraMCP on your iPhone.");
    if (access === "read") return;
    if (remote) {
      if (["zoom_in","zoom_out","next_lens","shutter"].includes(name)) {
        send({op:"remote", action:name});
        if (name === "shutter") toast("Shutter sent to iPhone");
      }
      return;
    }
    const id = requestId();
    send({op:"call", id, device:camera.id, name, args});
    return id;
  }

  // Sample adjustments never contact the hub or the iPhone photo library.
  function simulate(name, a) {
    const s = sampleState;
    switch (name) {
      case "set_mode": s.mode = a.mode; break;
      case "set_zoom": s.zoom = a.zoom; break;
      case "flip_camera": s.facing = s.facing === "back" ? "front" : "back"; break;
      case "set_torch": s.torch = a.on; break;
      case "set_photo_format":
        if (a.format) s.photo_format = a.format;
        if (a.megapixels) s.photo_megapixels = a.megapixels;
        if (a.quality) s.photo_quality = a.quality;
        break;
      case "set_video_format": s.video_format = a.format; break;
      case "set_stabilization": s.stabilization = a.on; break;
      case "set_exposure":
        s.exposure = a.mode;
        if (a.mode === "auto") { s.iso = demo.iso; s.shutter_seconds = demo.shutter_seconds; }
        else { s.iso = a.iso ?? s.iso; s.shutter_seconds = a.shutter_seconds ?? s.shutter_seconds; }
        break;
      case "set_shutter_angle": if (s.exposure !== "shutter_priority") s.exposure = "manual"; s.shutter_seconds = a.degrees / (360 * fps()); break;
      case "set_exposure_bias": s.exposure_bias_ev = a.ev; break;
      case "set_white_balance":
        s.white_balance = a.mode;
        s.white_balance_kelvin = a.kelvin ?? (a.mode === "auto" ? demo.white_balance_kelvin : s.white_balance_kelvin);
        s.white_balance_tint = a.tint ?? (a.mode === "auto" ? 0 : s.white_balance_tint);
        break;
      case "set_focus": s.focus = a.mode; s.focus_position = a.position ?? (a.mode === "auto" ? .64 : s.focus_position); break;
      case "focus_at": s.ae_af_locked = a.lock; s.focus = "auto"; break;
      case "unlock_ae_af": s.ae_af_locked = false; break;
      case "shutter":
        if (s.mode === "video") {
          s.recording = !s.recording;
          recordingStart = Date.now();
          if (!s.recording) toast("Demo recording stopped. No video saved.");
        } else toast("Demo shutter · Connect an iPhone to save photos.");
    }
    const light = s.exposure === "manual" ? s.iso / 100 * s.shutter_seconds * 125 : 2 ** s.exposure_bias_ev;
    const warmth = (s.white_balance_kelvin - 5200) / 4800;
    sample.style.filter = `brightness(${Math.min(5, light ** .65) + (s.torch ? .2 : 0)}) sepia(${Math.abs(warmth) * .65}) hue-rotate(${Math.min(warmth, 0)*-260 - s.white_balance_tint*.38}deg) blur(${s.focus === "auto" ? 0 : Math.abs(s.focus_position-.64)*12}px)`;
    sample.style.transform = `scale(${s.zoom < 1 ? 1 : 1.09*s.zoom}) scaleX(${s.facing === "back" ? 1 : -1})`;
    setTimeout(drawHistogram, 310);
  }

  function updateSource() {
    const s = state();
    const demoMode = isDemo();
    const want = !!camera && online && (s.live_view || (s.running && s.live_view !== false)) && visible() && !paused && !failed;
    if (want !== streaming) {
      streaming = want;
      loaded = false;
      clearTimeout(streamTimeout);
      if (direct) {
        if (online) send({op:"preview",on:want});
        if (want) {
          stream.play().catch(()=>{});
          stream.requestVideoFrameCallback?.(()=>stream.onload());
          streamTimeout = setTimeout(()=>{ if (!loaded) stream.onerror(); }, 12000);
        }
      } else if (want) {
        stream.src = "camera.mjpg?w=1280&fps=12&t=" + Date.now();
        streamTimeout = setTimeout(() => { if (!loaded) stream.onerror(); }, 8000);
      } else stream.removeAttribute("src");
    }
    const picture = demoMode || (streaming && loaded);
    $("#monitor").disabled = !picture;
    if (!picture && dial === "monitor") closeDial();
    stream.hidden = !streaming;
    sample.hidden = !demoMode;
    if (demoMode && !sample.src) sample.src = "lake.jpg";
    scene.hidden = !picture;
    $("#placeholder").hidden = picture;
    $("#retry").hidden = !camera || !online || (!paused && !failed && s.live_view !== false);
    $("#retry").textContent = paused ? "Resume live view" : "Retry live view";
    $("#source").classList.toggle("live", !demoMode && online && picture);
    const label = demoMode ? "Demo mode" : !online ? "Reconnecting" : remote ? "Remote only" : picture ? "Live" : "iPhone";
    $("#source span").textContent = label;
    const connected = !demoMode && online;
    const battery = s.battery_pct ?? phoneBattery;
    $("#connectPhone span").textContent = connected ? "iPhone" + (battery == null ? "" : " · "+battery+"%") : "Connect iPhone";
    // Filled accent only while it is an action to take; once connected it is a status, so it goes quiet.
    $("#connectPhone").classList.toggle("primary", !connected);
    const icon = $("#connectPhone i"), symbol = connected ? "phone" : "plus";
    if (icon.dataset.icon !== symbol) setIcon(icon, symbol);
    if (!picture) {
      const [title, note] = !online ? ["Hub disconnected", "Reopen CameraMCP on your iPhone. Reconnecting automatically…"]
        : remote ? ["iPhone remote", "The Mac hub supports shutter and zoom. Pair your browser with the iPhone for live view and manual controls."]
        : paused ? ["Live view paused", "The camera can still capture photos and video."]
        : failed ? ["No picture received", "Check Live view in CameraMCP settings and keep the camera open."]
        : !want ? ["Live view unavailable", s.unavailable || s.live_view_problem || "In CameraMCP, open Settings and enable Live view for connected devices."]
        : ["Starting live view…", ""];
      $("#placeholder strong").textContent = title;
      $("#placeholder span").textContent = note;
    }
    $("#hist").hidden = !picture || $("#histToggle").ariaPressed !== "true";
    $("#lock").hidden = !picture;
    $("#cameraStatus").textContent = demoMode ? "Pair this browser to see the live view and control the camera."
      : !online ? "Disconnected. Waiting for the hub…" : remote ? "Connected as a remote on the Mac hub."
      : !s.running ? "Open the camera on your iPhone."
      : direct ? "Connected directly to this browser." : "Connected to the iPhone hub.";
    $("#phoneSetup").textContent = camera && online ? "Camera options" : "Connect iPhone";
    if (page === "devices") {
      const rows = camera && online ? [
        ["Access", access === "read" ? "View only" : access], ["Camera", s.facing], ["Mode", s.recording ? "Recording" : s.mode],
        ["Format", formatTitle(s)], ["Zoom", s.zoom != null && s.zoom+"×"],
        ["Battery", battery != null && battery+"%"], ["Free storage", s.storage_free_gb != null && s.storage_free_gb+" GB"]
      ] : [];
      $("#cameraDetails").replaceChildren(...rows.filter(([,v])=>v).flatMap(([key,v])=>[h("dt",{},key),h("dd",{},v)]));
    }
    fitScene();
  }

  stream.onload = () => {
    if (!streaming) return;
    if (!loaded) { clearTimeout(streamTimeout); loaded = true; updateSource(); drawHistogram(); }
    else fitScene();
  };
  if (direct) {
    stream.onplaying = stream.onload;
    stream.onresize = fitScene;
  }
  stream.onerror = () => { if (streaming) { failed = true; updateSource(); } };
  sample.onload = drawHistogram;
  $("#retry").onclick = () => { paused = failed = false; updateSource(); refreshReadings(); };
  function fitScene() {
    const ratio = isDemo() ? 16/9 : direct ? stream.videoWidth / stream.videoHeight : stream.naturalWidth / stream.naturalHeight;
    if (!Number.isFinite(ratio) || !ratio || scene.hidden) return;
    if (isDemo()) { scene.style.width = scene.style.height = "100%"; return; }
    const w = Math.min(view.clientWidth, view.clientHeight * ratio);
    scene.style.width = w+"px";
    scene.style.height = w/ratio+"px";
  }
  new ResizeObserver(() => { fitScene(); drawHistogram(); }).observe(view);

  // Auto readings and frame availability can change without a device event.
  // Never let a slower HTTP reply overwrite newer WebSocket state.
  let refreshing = false;
  async function refreshReadings() {
    if (!camera || !online || document.hidden || page === "lab" || refreshing) return;
    if (direct) return send({op:"readings"});
    const before = camera.state;
    refreshing = true;
    try {
      const res = await fetch("api/status", {cache:"no-store", signal:AbortSignal.timeout(5000)});
      if (!res.ok) return;
      const status = await res.json();
      const latest = status.devices?.find(d => d.kind === "camera");
      if (!latest || !online || camera?.state !== before) return;
      phoneBattery = status.phone?.battery_pct;
      onMsg({type:"device", id:camera.id, state:latest.state});
    } catch { /* The socket handles connection failures. */ }
    finally { refreshing = false; }
  }
  setInterval(refreshReadings, 2000);

  // Sample a small version of the displayed frame locally. No extra HTTP requests.
  const pixels = document.createElement("canvas");
  pixels.width = 240; pixels.height = 135;
  const ctx = pixels.getContext("2d", {willReadFrequently:true});
  const graph = $("#hist").getContext("2d");
  function drawHistogram() {
    if ($("#hist").hidden || !visible()) return;
    const img = isDemo() ? sample : stream;
    const width = img.videoWidth || img.naturalWidth, height = img.videoHeight || img.naturalHeight;
    if (!width || !height || !scene.clientHeight || (img === direct?.video && img.readyState < 2)) return;
    const zoom = isDemo() ? (sampleState.zoom < 1 ? 1 : 1.09 * sampleState.zoom) : 1;
    // The demo fills the viewfinder with object-fit: cover. Meter just the
    // visible crop, including the off-center composition on a phone.
    const aspect = isDemo() ? scene.clientWidth/scene.clientHeight : width/height;
    const cropWidth = Math.min(width,height*aspect), cropHeight = Math.min(height,width/aspect);
    const w = cropWidth/zoom, ht = cropHeight/zoom;
    const align = isDemo() ? parseFloat(getComputedStyle(img).objectPosition)/100 : .5;
    ctx.filter = img.style.filter || "none";
    ctx.drawImage(img,(width-cropWidth)*align+(cropWidth-w)/2,(height-ht)/2,w,ht,0,0,240,135);
    let data;
    try { data = ctx.getImageData(0,0,240,135).data; }
    catch { $("#hist").hidden = true; return; } // local file origins can block pixel access
    const bins = Array(160).fill(0);
    for (let i=0; i<data.length; i+=4) bins[Math.floor((data[i]*.2126+data[i+1]*.7152+data[i+2]*.0722)*.625)]++;
    graph.clearRect(0,0,320,120);
    const max = Math.max(...bins);
    graph.fillStyle = getComputedStyle(view).getPropertyValue("--accent");
    bins.forEach((n,i) => graph.fillRect(i*2,116,2,-Math.sqrt(n/max)*110));
    graph.fillRect(0,116,320,2);
  }
  setInterval(() => { if (streaming) drawHistogram(); }, 400);

  function toggle(button, action) {
    button.onclick = () => { button.ariaPressed = String(button.ariaPressed !== "true"); action(button.ariaPressed === "true"); };
  }
  // Viewer preferences stay in this browser and never change a capture.
  function monitorTools(grid, histogram) {
    $("#gridToggle").ariaPressed = String(grid);
    $("#histToggle").ariaPressed = String(histogram);
    $("#monitor").classList.toggle("active",grid || histogram);
    $("#thirds").hidden = !grid;
    $("#hist").hidden = !histogram || scene.hidden;
    drawHistogram();
  }
  try {
    const saved = JSON.parse(localStorage.getItem("camera.monitor"));
    if (saved) monitorTools(saved.grid === true,saved.histogram === true);
  } catch { /* Storage may be unavailable in private browsing. */ }
  function setMonitor(grid,histogram) {
    monitorTools(grid,histogram);
    try { localStorage.setItem("camera.monitor",JSON.stringify({grid,histogram})); } catch {}
    closeDial();
  }
  toggle($("#gridToggle"), on => setMonitor(on,$("#histToggle").ariaPressed === "true"));
  toggle($("#histToggle"), on => setMonitor($("#gridToggle").ariaPressed === "true",on));
  $("#clearTools").onclick = () => setMonitor(false,false);
  toggle($("#expand"), on => {
    $(".view-card").classList.toggle("expanded",on);
    setIcon($("#expand i"), on ? "shrink" : "expand");
    $("#expand").ariaLabel = $("#expand").title = on ? "Exit expanded view" : "Expand view";
  });
  function resetPoint() {
    clearTimeout(pointTimeout);
    const marker = $("#point");
    marker.hidden = true;
    marker.classList.remove("locked");
    marker.style.left = marker.style.top = "50%";
  }
  function focusAt(x,y,lock) {
    const marker = $("#point");
    marker.hidden = false;
    clearTimeout(pointTimeout);
    pointTimeout = setTimeout(() => { if (!state().ae_af_locked) marker.hidden = true; },1500);
    marker.style.left = x*100+"%"; marker.style.top = y*100+"%";
    marker.animate([{scale:1.3},{scale:1}],{duration:200});
    call("focus_at", {x,y,lock});
  }
  let press;
  scene.onpointerdown = e => {
    if (!e.isPrimary || e.button !== 0 || !canControl()) return;
    scene.setPointerCapture(e.pointerId);
    press = {x:e.clientX,y:e.clientY,start:e.timeStamp};
  };
  scene.onpointercancel = scene.onlostpointercapture = () => { press = null; };
  scene.oncontextmenu = e => e.preventDefault();
  scene.onpointerup = e => {
    if (!e.isPrimary || !press || !canControl()) return;
    const {x,y,start} = press;
    press = null;
    if (Math.hypot(x-e.clientX,y-e.clientY) > 10) return;
    const r = scene.getBoundingClientRect();
    focusAt((x-r.left)/r.width,(y-r.top)/r.height,e.timeStamp-start >= 500);
  };
  $("#lock").onclick = () => {
    if (state().ae_af_locked) call("unlock_ae_af");
    else focusAt(parseFloat($("#point").style.left||50)/100,parseFloat($("#point").style.top||50)/100,true);
  };

  function captureFrame() {
    stopTimer();
    if (!canControl()) return;
    if (state().mode === "photo" && !remote) view.animate([{opacity:.45},{opacity:1}],{duration:210});
    captureRequest = call("shutter");
    if (captureRequest) {
      shutter.disabled = true;
      const id = captureRequest;
      setTimeout(() => {
        if (captureRequest !== id) return;
        captureRequest = null;
        toast("No shutter confirmation. Check the iPhone before trying again.");
        render();
      }, 8000);
    }
  }
  function stopTimer() {
    clearInterval(countdown);
    countdown = null;
    $("#counter").textContent = "";
  }
  shutter.onclick = () => {
    closeDial();
    if (countdown) { stopTimer(); render(); return; }
    let n = Number($("#timer").value);
    if (!n || state().recording || remote) return captureFrame();
    $("#counter").textContent = n;
    shutter.ariaLabel = shutter.title = "Cancel countdown";
    countdown = setInterval(() => {
      if (--n <= 0) captureFrame();
      else $("#counter").textContent = n;
    }, 1000);
  };
  $("#timer").onchange = e => { $(".timer span").textContent = +e.target.value ? e.target.value+"s" : ""; };
  $("#flip").onclick = () => call("flip_camera",{to:"toggle"});
  $("#torch").onclick = () => call("set_torch",{on:!state().torch});
  $$("[data-mode]").forEach(b => b.onclick = () => {
    stopTimer();
    call("set_mode",{mode:b.dataset.mode});
    closeDial();
  });
  function clock() {
    const sec = (Date.now()-recordingStart)/1000;
    $("#record").textContent = [sec/60,sec%60].map(v => String(Math.floor(v)).padStart(2,"0")).join(":");
  }
  setInterval(() => { if (state().recording) clock(); }, 500);

  // Keep native controls in place when the phone pushes readings, including while dragging.
  const fps = () => Number(state().video_format?.split(" ")[1]) || 30;
  const fill = el => el.style.setProperty("--fill", (el.value-el.min)/(el.max-el.min || 1)*100+"%");
  const signed = n => n > 0 ? "+"+n : String(n);
  const sliders = {
    ev: ["set_exposure_bias", v => ({ev:v}), v => (v > 0 ? "+" : "") + v.toFixed(1)+" EV"],
    kelvin: ["set_white_balance", kelvin => ({mode:"manual",kelvin}), v => v+" K"],
    tint: ["set_white_balance", tint => ({mode:"manual",tint}), signed],
    focus: ["set_focus", position => ({mode:"manual",position}), v => Math.round(100*v)+"%"],
    zoom: ["set_zoom", zoom => ({zoom}), v => v+"×"],
    angle: ["set_shutter_angle", degrees => ({degrees}), v => v+"°"]
  };
  const editing = new Set();
  function readout(el) {
    fill(el);
    const output = $('output[for="'+el.id+'"]');
    if (output) output.textContent = sliders[el.id][2](+el.value);
  }
  for (const [key,[name,args]] of Object.entries(sliders)) {
    const el = $("#"+key);
    el.oninput = () => { editing.add(el); readout(el); };
    el.onchange = () => { editing.delete(el); call(name,args(+el.value)); };
    el.onblur = el.onpointercancel = () => editing.delete(el);
  }
  $("#cap").addEventListener("input", e => fill(e.target));
  fill($("#cap"));
  function range(id, value, bounds) {
    const el = $("#"+id);
    if (editing.has(el)) return;
    el.parentElement.hidden = !Number.isFinite(value);
    if (el.parentElement.hidden) return;
    if (bounds) { el.min = bounds[0]; el.max = bounds[1]; }
    el.value = value;
    readout(el);
  }
  function options(el, values, active, label = String) {
    if (active == null) { el.replaceChildren(); delete el.dataset.list; return; }
    const signature = values.join("|");
    if (document.activeElement === el && signature === el.dataset.list) return;
    if (signature !== el.dataset.list) {
      el.replaceChildren(...values.map(v => new Option(label(v),v)));
      el.dataset.list = signature;
    }
    if (el.value === String(active)) return;
    el.querySelector("[data-current]")?.remove();
    el.value = active;
    if (!el.value) {
      const option = new Option(label(active),active);
      option.dataset.current = "";
      el.prepend(option);
      el.value = active;
    }
  }
  for (const el of $$(".controls select")) el.onblur = () => render();
  const exposureMode = s => s.exposure_mode || s.exposure;
  // Found live: choosing Shutter priority, then a speed before the phone's state came back, sent
  // the speed as manual. Until the phone confirms (or 3 s pass), follow the mode just chosen.
  let askedExposure;
  const wantedExposure = () => askedExposure && Date.now() - askedExposure.at < 3000 ? askedExposure.mode : exposureMode(state());
  const keepExposure = (priority, value) => call("set_exposure",{mode:wantedExposure() === priority ? priority : "manual",...value});
  for (const b of $$("[data-exposure]")) b.onclick = () => {
    askedExposure = {mode:b.dataset.exposure, at:Date.now()};
    call("set_exposure",{mode:b.dataset.exposure});
  };
  $("#resetEV").onclick = () => call("set_exposure_bias",{ev:0});
  $("#enableEV").onclick = () => call("set_exposure",{mode:"auto"});
  $("#iso").onchange = e => keepExposure("iso_priority",{iso:+e.target.value});
  $("#duration").onchange = e => keepExposure("shutter_priority",{shutter_seconds:1/+e.target.value});
  $("#photoType").onchange = e => call("set_photo_format",{format:e.target.value});
  $("#photoSize").onchange = e => call("set_photo_format",{megapixels:+e.target.value});
  $("#photoQuality").onchange = e => call("set_photo_format",{quality:e.target.value});
  $("#format").onchange = e => call("set_video_format",{format:e.target.value});
  $("#stabilize").onchange = e => call("set_stabilization",{on:e.target.checked});
  $$("[data-auto]").forEach(b => {
    b.ariaLabel = "Auto "+b.dataset.auto.replace("_"," ");
    b.onclick = () => call("set_"+b.dataset.auto,{mode:state()[b.dataset.auto] === "auto" ? "manual" : "auto"});
  });
  $("#reset").onclick = () => {
    stopTimer();
    for (const [name,args] of [["unlock_ae_af"], ["set_exposure",{mode:"auto"}],
      ["set_white_balance",{mode:"auto"}], ["set_focus",{mode:"auto"}],
      ["set_exposure_bias",{ev:0}], ["set_zoom",{zoom:1}]]) {
      const id = call(name,args);
      if (id) resetting.add(id);
    }
    resetPoint();
    closeDial();
    if (isDemo()) toast("Camera adjustments reset");
  };
  const titles = {
    exposure:"Exposure", iso:"ISO", shutter:"Shutter", white:"White balance", bias:"Exposure compensation",
    focus:"Focus", monitor:"Monitor tools", settings:"Settings", zoom:"Zoom", format:"Capture format"
  };
  const drawer = $("#drawer");
  const dialButtons = $$("[data-dial]");
  function closeDial() {
    if (!dial) return;
    const opener = $('[data-dial="'+dial+'"]');
    if (drawer.contains(document.activeElement)) opener.focus({preventScroll:true});
    opener.setAttribute("aria-expanded","false");
    drawer.hidden = true;
    clearTimeout(monitorTimeout);
    clearTimeout(formatTimeout);
    formatRequest = formatLens = photoChoices = dial = null;
  }
  for (const button of dialButtons) {
    button.setAttribute("aria-controls","drawer");
    button.setAttribute("aria-expanded","false");
    button.onclick = event => {
      const next = button.dataset.dial;
      const same = dial === next;
      closeDial();
      if (same) return;
      dial = next;
      button.setAttribute("aria-expanded","true");
      $("#dialTitle").textContent = titles[dial];
      for (const panel of $$("[data-panel]")) panel.hidden = panel.dataset.panel !== dial;
      drawer.hidden = false;
      drawer.scrollTop = 0;
      render();
      if (event.detail === 0) $("#closeDial").focus();
      else if (dial === "monitor") monitorTimeout = setTimeout(closeDial,5000);
    };
  }
  drawer.onfocusin = () => clearTimeout(monitorTimeout);
  $("#closeDial").onclick = closeDial;
  const photoName = v => ({proraw:"Apple ProRAW",raw:"Bayer RAW"}[v] || v?.toUpperCase());
  function formatTitle(s) {
    return (s.mode === "video" ? [s.video_format,s.video_color?.toUpperCase()]
      : [photoName(s.photo_format),s.photo_megapixels && s.photo_megapixels+" MP"]).filter(Boolean).join(" · ");
  }

  // The camera reports the current format in its state. Ask for the available
  // photo choices only while editing, and ignore replies for a previous lens.
  function renderFormat(s,video) {
    $("#photoFormat").hidden = video;
    $("#videoFormat").hidden = !video;
    $("#dialTitle").textContent = video ? "Video format" : "Photo format";
    const note = $("#formatNote");
    note.textContent = s.photo_quality_note && !video ? s.photo_quality_note : s.format_note || "";
    if (video) return;
    const lens = JSON.stringify([s.facing,s.format_detail?.lens,s.single_lens,s.photo_format]);
    if (lens !== formatLens) {
      formatLens = lens;
      clearTimeout(formatTimeout);
      photoChoices = isDemo() ? samplePhotoChoices : null;
      if (camera?.controls?.some(c=>c.name === "list_formats")) {
        formatRequest = call("list_formats");
        formatTimeout = setTimeout(() => { formatRequest = null; render(); },6000);
      }
    }
    function photoSelect(id,values,active,label) {
      const el = $("#"+id);
      el.parentElement.hidden = active == null;
      el.disabled = !values?.length;
      options(el,values || [],active,label);
    }
    photoSelect("photoType",photoChoices?.formats,s.photo_format,photoName);
    photoSelect("photoSize",photoChoices?.megapixels,s.photo_megapixels,v => v+" MP");
    photoSelect("photoQuality",photoChoices?.quality,s.photo_quality,v => v[0].toUpperCase()+v.slice(1));
    if (formatRequest) note.textContent = "Checking available formats…";
    else if (!photoChoices) note.textContent = "Change photo settings on the iPhone.";
  }
  function renderDials(s,video,disabled) {
    const mode = exposureMode(s);
    const manual = mode === "manual", iso = mode === "iso_priority", shutter = mode === "shutter_priority";
    const speed = s.shutter_seconds;
    const values = {
      exposure: [({auto:"Auto",manual:"M",iso_priority:"ISO",shutter_priority:"S"})[mode],manual || iso || shutter],
      iso: [s.iso,manual || iso],
      shutter: [speed > 0 && (speed >= .5 ? speed.toFixed(1)+"s" : "1/"+Math.round(1/speed)),manual || shutter],
      white: [s.white_balance_kelvin && s.white_balance_kelvin+"K",s.white_balance === "manual"],
      bias: [s.exposure_bias_ev != null && (s.exposure_bias_ev >= 0 ? "+" : "")+s.exposure_bias_ev.toFixed(1),!!s.exposure_bias_ev],
      focus: [s.focus === "manual" ? Math.round(100*s.focus_position)+"%" : s.ae_af_locked ? "Lock" : s.focus && "AF",s.focus === "manual"]
    };
    for (const button of dialButtons) {
      const id = button.dataset.dial;
      if (id !== "monitor") button.disabled = disabled;
      if (id === "iso") button.disabled ||= !s.iso_range;
      if (id === "shutter") button.disabled ||= !speed;
      if (id === "bias") button.disabled ||= !s.exposure_bias_range;
      if (id === "zoom") button.disabled ||= !s.zoom_range;
      if (id === "format") {
        const label = remote ? "Remote" : formatTitle(s) || "Format";
        button.disabled ||= !!s.recording;
        button.querySelector("span").textContent = label;
        button.ariaLabel = "Capture format, "+label;
      }
      if (values[id]) {
        const [value,active] = values[id];
        const label = remote || !value ? "—" : value;
        button.querySelector("strong").textContent = label;
        button.ariaLabel = titles[id]+", "+label;
        button.classList.toggle("manual",!remote && !!active);
      }
      if (dial === id && button.disabled) closeDial();
    }
    for (const b of $$("[data-exposure]")) {
      b.ariaPressed = String(mode === b.dataset.exposure);
      b.hidden = b.dataset.exposure.endsWith("_priority") && !isDemo() && !s.exposure_mode;
    }
    $("#exposureNote").textContent = s.exposure_limit || (iso ? "The camera adjusts shutter speed." :
      shutter ? "The camera adjusts ISO." : manual ? "Set ISO and shutter speed using their readouts." : "The camera adjusts ISO and shutter speed.");
    if (dial === "format") renderFormat(s,video);
  }
  function render() {
    updateSource();
    const s = state(), disabled = !canControl() || remote;
    const video = !remote && s.mode === "video";
    renderDials(s,video,disabled);
    $("#remoteInfo").hidden = !remote || !online;
    $("#timer").disabled = $("#lock").disabled = disabled;
    $("#stabilize").disabled = disabled || !!s.recording || s.stabilization == null;
    $("#format").disabled = disabled || !!s.recording || !s.video_formats?.length;
    $("#torch").disabled = disabled || s.has_torch === false;
    $("#torch").ariaPressed = String(!!s.torch);
    $("#flip").disabled = disabled || s.recording;
    $("#flip").title = s.facing ? "Flip camera · "+s.facing : "Flip camera";
    $("#lock").ariaPressed = String(!!s.ae_af_locked);
    $("#lock").ariaLabel = $("#lock").title = s.ae_af_locked ? "Unlock focus and exposure" : "Lock focus and exposure";
    const marker = $("#point");
    if (s.ae_af_locked && s.focus_point) {
      marker.style.left = s.focus_point[0]*100+"%";
      marker.style.top = s.focus_point[1]*100+"%";
    }
    if (s.ae_af_locked || marker.classList.contains("locked")) marker.hidden = !s.ae_af_locked;
    marker.classList.toggle("locked",!!s.ae_af_locked);
    if ($("#lock i").dataset.icon !== (s.ae_af_locked ? "lock":"unlock")) setIcon($("#lock i"), s.ae_af_locked ? "lock":"unlock");
    shutter.disabled = !canControl() || !!captureRequest;
    shutter.classList.toggle("video",video);
    shutter.classList.toggle("recording",video && s.recording);
    shutter.ariaLabel = shutter.title = countdown ? "Cancel countdown" : remote ? "iPhone shutter" : !video ? "Take photo" : s.recording ? "Stop recording" : "Start recording";
    $(".view-card").classList.toggle("recording",video && !!s.recording);
    $("#record").hidden = !video || !s.recording;
    $("#formatButton").hidden = !$("#record").hidden;
    if (!$("#record").hidden) clock();
    $$("[data-mode]").forEach(b => {
      b.ariaPressed = String(!remote && s.mode === b.dataset.mode);
      b.disabled = disabled || s.recording;
    });
    const lenses = $("#lenses");
    const steps = remote ? ["−","Next lens","+"] : s.lenses || [];
    lenses.hidden = !steps.length && s.zoom == null;
    if (lenses.dataset.steps !== steps.join()) {
      lenses.dataset.steps = steps.join();
      lenses.replaceChildren(...steps.map((v,i) => h("button",{onclick: () => remote ? call(["zoom_out","next_lens","zoom_in"][i]) : call("set_zoom",{zoom:v})},v)));
    }
    const customZoom = !remote && s.zoom != null && !steps.some(step => Math.abs(step-s.zoom) < .01);
    if (customZoom) {
      if (!lenses.querySelector("span")) lenses.append(h("span"));
      lenses.querySelector("span").textContent = s.zoom+"×";
    } else lenses.querySelector("span")?.remove();
    [...lenses.querySelectorAll("button")].forEach((b,i) => {
      b.disabled = !canControl();
      if (remote) return;
      const selected = Math.abs(s.zoom-steps[i]) < .01;
      b.ariaPressed = String(selected);
      b.ariaLabel = steps[i]+"× zoom";
      const label = String(steps[i])+(selected ? "×" : "");
      if (b.textContent !== label) b.textContent = label;
    });
    if (remote) return;
    $$("[data-auto]").forEach(b => b.ariaChecked = String(s[b.dataset.auto] === "auto"));
    const [low,high] = s.iso_range || [s.iso,s.iso];
    const iso = [25,32,50,64,80,100,125,160,200,250,320,400,500,640,800,1000,1250,1600,2000,2500,3200,4000,5000,6400,8000,10000,12800];
    options($("#iso"),[low,...iso.filter(n=>n>low && n<high),high],s.iso);
    const speeds = [2,4,8,15,24,25,30,48,50,60,100,120,125,250,500,1000,2000,4000,8000,16000,20000];
    options($("#duration"),speeds.filter(n=>!video || n>=fps()),s.shutter_seconds > 0 ? Math.max(1,Math.round(1/s.shutter_seconds)) : null,n=>"1/"+n+" s");
    options($("#format"),s.video_formats || [],s.video_format);
    $("#stabilize").checked = !!s.stabilization;
    const limits = s.exposure_bias_range || [0,0];
    if ($("#evScale").dataset.range !== limits.join()) {
      $("#evScale").dataset.range = limits.join();
      $("#evScale").replaceChildren(...Array.from({length:5},(_,i)=>h("span",{},signed(Math.round((limits[0]+(limits[1]-limits[0])*i/4)*10)/10))));
    }
    range("ev",s.exposure_bias_ev,limits);
    const manual = exposureMode(s) === "manual";
    $("#ev").disabled = disabled || manual;
    $("#enableEV").hidden = !manual;
    $("#ev").parentElement.hidden = $("#evScale").hidden = $("#resetEV").hidden = manual || !s.exposure_bias_range;
    range("kelvin",s.white_balance_kelvin);
    range("tint",s.white_balance_tint);
    range("focus",s.focus_position);
    range("zoom",s.zoom,s.zoom_range);
    range("angle",video ? s.shutter_angle ?? s.shutter_seconds*360*fps() : null);
  }

  // Pairing and MCP links stay on this hub and are only shown on request.
  function dialog(title, ...content) {
    stopTimer();
    closeDial();
    joyReset();
    $("#setupTitle").textContent = title;
    $("#setupContent").replaceChildren(...content.filter(Boolean));
    if (!setup.open) setup.showModal();
  }
  const action = (label, fn, primary = false) => h("button",{class:"btn"+(primary?" primary":""),onclick:fn},label);
  const steps = (...lines) => h("ol",{class:"guide"}, lines.map(line => h("li",{},line)));
  const goDevices = () => { setup.close(); location.hash = "devices"; };
  function showGimbal() {
    dialog("Connect gimbal",steps(
      "Open the link from Connect in the CameraMCP app.",
      "Turn on the gimbal and close other gimbal apps to release the Bluetooth connection.",
      "In Devices, select Connect gimbal."),action("Connect iPhone",showPhone,true));
  }
  function showPhone() {
    if (camera && online) {
      dialog("iPhone camera",h("p",{},$("#cameraStatus").textContent),
        action(paused ? "Resume live view" : "Pause live view", () => {
          paused = !paused; failed = false; setup.close(); location.hash = "camera"; updateSource();
        }),page !== "devices" && action("Connect",goDevices), direct && action("Disconnect iPhone",direct.disconnect));
      return;
    }
    if (direct) {
      dialog("Connect iPhone",direct.invite());
      return;
    }
    const entry = h("input",{placeholder:"Paste the iPhone's link",type:"url",required:true,"aria-label":"The iPhone's link",autocomplete:"off",spellcheck:"false"});
    const form = h("form",{class:"join"},entry,h("button",{class:"btn primary"},"Open camera"));
    entry.oninput = () => entry.setCustomValidity("");
    form.onsubmit = e => {
      e.preventDefault();
      try {
        const url = new URL(entry.value.trim());
        if (!["http:","https:"].includes(url.protocol) || url.username || url.password || url.pathname !== "/" || !url.searchParams.get("k")) throw Error();
        location.assign(url.href);
      } catch {
        entry.setCustomValidity("Paste the complete link from the iPhone, including the pairing key.");
        entry.reportValidity();
      }
    };
    dialog("Connect iPhone",steps(
      "Open the local CameraMCP studio on your Mac and select Connect iPhone to display a QR code.",
      "On the iPhone, tap Connect → Pair browser.",
      "Scan the code and tap Allow and return to camera."),
      h("a",{class:"btn primary",href:"http://127.0.0.1:8787/",target:"_blank",rel:"noopener noreferrer"},"Open local studio"),
      h("details",{class:"local-fallback"},h("summary",{},"Have a link from an older hub?"),form),
      online && !camera && action("Pair a controller with the Mac instead", () => {
        goDevices();
        if ($("#pairBox").classList.contains("hidden")) $("#btnPair").click();
      }));
  }
  function copyField(value) {
    const input = h("input",{readonly:true,value,"aria-label":"MCP configuration"});
    const copy = action("Copy", async () => {
      input.select();
      try { await navigator.clipboard.writeText(value); copy.textContent = "Copied"; }
      catch { copy.textContent = document.execCommand("copy") ? "Copied" : "Select & copy"; }
    });
    return h("div",{class:"join"},input,copy);
  }
  $("#aiSetup").onclick = $("#mcp").onclick = () => {
    const links = !direct && online && hub?.links?.filter(l=>l.mcp);
    dialog("Connect an AI app",
      steps("On the iPhone, open CameraMCP → Connect → Connect an AI app.",
        "For internet access, turn on Reach this iPhone over the internet.",
        "Choose Claude, ChatGPT or another MCP client and follow the instructions on your iPhone."),
      h("p",{}, "For Claude Code on the same Wi-Fi, use Connect → Manage access → Create token on your iPhone."),
      h("p",{class:"privacy"},"Review or revoke access in Connect → Manage access."),
      ...(links || []).flatMap(link => [
        h("h3",{},link.via+" · Server URL"),copyField(link.mcp),
        h("h3",{},"Claude Code"),copyField('claude mcp add --transport http cameramcp "'+link.mcp+'"')
      ]));
  };
  $("#dismiss").onclick = () => setup.close();
  $("#gimbalSetup").onclick = showGimbal;
  $("#phoneSetup").onclick = $("#remoteSetup").onclick = $("#source").onclick = showPhone;
  $("#connectPhone").onclick = () => online && !isDemo() ? goDevices() : showPhone();
  function changePage() {
    const lab = !standalone && location.hash === "#lab" && document.documentElement.dataset.gimbal === "on";
    page = location.hash === "#devices" ? "devices" : lab ? "lab" : "camera";
    for (const link of $$("nav a")) {
      const active = link.hash === "#"+page;
      $(link.hash).hidden = !active;
      if (active) link.setAttribute("aria-current","page"); else link.removeAttribute("aria-current");
      if (active) document.title = "CameraMCP · "+link.innerText.trim();
    }
    closeDial();
    if ($(".expanded")) $("#expand").click();
    stopTimer();
    joyReset();
    render();
    drawHistogram();
    window.scrollTo(0,0);
  }
  addEventListener("hashchange", changePage);
  addEventListener("keydown",e => {
    if (e.key !== "Escape" || setup.open) return;
    if (dial) return closeDial();
    stopTimer();
    if ($(".expanded")) $("#expand").click();
    render();
  });
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) stopTimer();
    else failed = false;
    render();
  });
  window.Studio = {onMsg, offline, showGimbal, requestId, standalone};
  if (standalone) $('nav a[href="#lab"]').hidden = true;
  $("#netCard").hidden = true;
  simulate("set_zoom",{zoom:1});
  changePage();
})();
