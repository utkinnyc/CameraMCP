"use strict";
// Only the hosted studio loads this transport. The phone and Mac pages retain /ws.
(() => {
  const host = document.documentElement.dataset.pairing;
  const dialog = $("#setup");
  const video = h("video", {id:"peerVideo", hidden:true, autoplay:true, playsinline:true});
  video.muted = true;
  $("#stream").after(video);
  let active;
  const utf8 = new TextEncoder();
  const base64 = bytes => btoa(String.fromCharCode(...bytes));

  function close(reason) {
    const session = active;
    if (!session) return;
    active = null;
    clearTimeout(session.timeout);
    session.socket?.close();
    session.channel?.close();
    session.pc?.close();
    video.srcObject = null;
    if (session.connected) {
      ws = null;
      joyReset();
      Studio.offline();
      setConn({conn:"offline",msg:"Pair an iPhone to connect the gimbal."});
      toast(reason || "iPhone disconnected");
    } else if (reason) {
      session.fail(reason);
    }
  }

  async function start(session) {
    if (!window.isSecureContext) throw Error("Open this site over HTTPS or use localhost on the Mac.");
    if (!window.RTCPeerConnection || !crypto.subtle) throw Error("This browser needs WebRTC and Web Crypto.");
    const raw = crypto.getRandomValues(new Uint8Array(32));
    const key = await crypto.subtle.importKey("raw",raw,"AES-GCM",false,["encrypt","decrypt"]);
    const hash = new Uint8Array(await crypto.subtle.digest("SHA-256",raw));
    const room = Array.from(hash,n=>n.toString(16).padStart(2,"0")).join("");
    if (active !== session) return;

    const pc = session.pc = new RTCPeerConnection({
      iceServers:host === "cameramcp.example.invalid" ? [{urls:"stun:stun.l.google.com:19302"}] : []
    });
    const receiver = pc.addTransceiver("video",{direction:"recvonly"});
    const codecs = RTCRtpReceiver.getCapabilities("video")?.codecs;
    if (receiver.setCodecPreferences && codecs?.length) {
      const rank = c => c.mimeType.toLowerCase() === "video/h264" ? 0 : 1;
      receiver.setCodecPreferences([...codecs].sort((a,b)=>rank(a)-rank(b)));
    }
    pc.ontrack = e => {
      if (active === session && e.track.kind === "video") video.srcObject = new MediaStream([e.track]);
    };
    const lost = () => {
      if (active === session) close("Direct connection lost. Scan a new code to reconnect.");
    };
    pc.onconnectionstatechange = () => {
      if (["failed","disconnected","closed"].includes(pc.connectionState)) lost();
    };
    const channel = session.channel = pc.createDataChannel("flowlab");
    channel.onclose = channel.onerror = lost;
    channel.onmessage = e => {
      if (active !== session) return;
      const message = JSON.parse(e.data);
      if (!session.connected) {
        if (message.type !== "hello") return;
        session.connected = true;
        clearTimeout(session.timeout);
        // Present the same JSON interface to the existing device and joystick handlers.
        ws = {
          get readyState() { return channel.readyState === "open" ? 1 : 3; },
          send(text) {
            if (channel.readyState !== "open" || channel.bufferedAmount > 65536) return lost();
            channel.send(text);
          }
        };
        dialog.close();
        location.hash = "camera";
        toast("iPhone connected directly");
      }
      onMsg(message);
    };

    await pc.setLocalDescription(await pc.createOffer());
    if (pc.iceGatheringState !== "complete") {
      await new Promise(resolve => {
        const timer = setTimeout(resolve,5000);
        pc.onicegatheringstatechange = () => {
          if (pc.iceGatheringState === "complete") { clearTimeout(timer); resolve(); }
        };
      });
    }
    if (active !== session) return;
    const iv = crypto.getRandomValues(new Uint8Array(12));
    const body = await crypto.subtle.encrypt({name:"AES-GCM",iv,additionalData:utf8.encode("offer")},
      key, utf8.encode(pc.localDescription.sdp));
    const box = base64([...iv, ...new Uint8Array(body)]);
    if (active !== session) return;
    const url = new URL("/signal",location.origin);
    url.protocol = location.protocol === "https:" ? "wss:" : "ws:";
    const socket = session.socket = new WebSocket(url);
    socket.onopen = () => socket.send(JSON.stringify({role:"browser", room, box}));
    socket.onclose = () => {
      if (active === session && !session.answered) close("Code expired or unavailable. Generate a new code.");
    };
    socket.onmessage = async event => {
      if (active !== session) return;
      try {
        const reply = JSON.parse(event.data);
        if (reply.status === "ready") {
          session.show("flowlab:1:"+host+":"+base64(raw));
          clearTimeout(session.timeout);
          session.timeout = setTimeout(()=>close("Code expired. Generate a new code."),120000);
          return;
        }
        session.answered = true;
        clearTimeout(session.timeout);
        session.timeout = setTimeout(lost,25000);
        session.connecting();
        const data = Uint8Array.from(atob(reply.box), ch=>ch.charCodeAt(0));
        const answer = await crypto.subtle.decrypt({name:"AES-GCM",iv:data.slice(0,12),additionalData:utf8.encode("answer")},
          key, data.slice(12));
        if (active === session) await pc.setRemoteDescription({type:"answer",sdp:new TextDecoder().decode(answer)});
      } catch {
        if (active === session) close("Couldn’t verify the connection. Generate a fresh code.");
      }
    };
  }

  function invite() {
    close();
    const status = h("p",{role:"status"},"Preparing a secure pairing code…");
    const image = h("img",{alt:"Scan in CameraMCP on the iPhone",hidden:true});
    const again = h("button",{class:"btn",hidden:true,onclick:() => panel.replaceWith(invite())},"New code");
    const copy = h("button",{class:"btn",hidden:true},"Copy pairing code");
    const panel = h("div",{class:"rtc-pair"}, image, status, again, copy);
    const session = active = {
      show(code) {
        const qr = qrcode(0,"M");
        qr.addData(code);
        qr.make();
        image.src = qr.createDataURL(6,24);
        image.hidden = copy.hidden = false;
        status.textContent = "On your iPhone, open CameraMCP → Connect → Pair browser. Scan this code within two minutes, then tap Allow and return to camera.";
        copy.onclick = async () => {
          try { await navigator.clipboard.writeText(code); copy.textContent = "Copied"; }
          catch { copy.replaceWith(h("input",{value:code,readonly:true,"aria-label":"Pairing code",onclick:e=>e.target.select()})); }
        };
      },
      connecting() {
        image.hidden = copy.hidden = true;
        status.textContent = "Establishing a direct connection…";
      },
      fail(reason) {
        image.hidden = copy.hidden = true;
        again.hidden = false;
        status.textContent = reason;
      }
    };
    session.timeout = setTimeout(()=>close("Couldn’t reach the pairing service."),15000);
    start(session).catch(error=>{if (active === session) close(error.message);});
    return panel;
  }
  dialog.addEventListener("close",()=>{ if (!active?.connected) close(); });
  addEventListener("pagehide",()=>close());
  window.BrowserPeer = {video,invite,disconnect:()=>close()};
})();
