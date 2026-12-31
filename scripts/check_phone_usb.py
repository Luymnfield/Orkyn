#!/usr/bin/env python3
"""Run the isolated Orkyn device check on one paired iPhone via its wired CoreDevice tunnel."""

import argparse
import http.client
import ipaddress
import json
import re
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

# Exercise the production page's own request, sync, rendering and logout paths.
# Use run() directly for this fixture so the test cannot confirm a native prompt.
DRIVER = r"""
<script>
(async()=>{
 const delay=ms=>new Promise(r=>setTimeout(r,ms))
 const mark=async (event,elapsed=0)=>{
   const r=await fetch("/check",{method:"POST",headers:{"Content-Type":"application/json"},
     body:JSON.stringify({event,elapsed,width:innerWidth,visible:!document.hidden,fit:document.body.scrollWidth<=innerWidth})})
   if(!r.ok)throw Error("check")
 }
 const wait=async(f,n=200)=>{while(n--){if(f())return;await delay(100)}throw Error("timeout")}
 try{
  await wait(()=>!document.hidden&&!busy&&!$("main").hidden&&!$("newTree").hidden&&canWrite&&seq===0)
  await delay(350)
  await mark("paired")
  const goal="Orkyn USB workspace test"
  $("taskGoal").value=goal
  await run({action:"newWorkspace",text:goal},"taskGoal")
  await wait(()=>disconnected&&!$("network").hidden&&$("taskGoal").value===goal)
  await mark("draft-retained")
  await wait(()=>!busy&&!disconnected&&seq===1&&$("newTree").hidden&&$("createdTree").textContent.includes(t("等待 Mac 批准")))
  if($("taskGoal").value||$("reviews").children.length)throw Error("scope")
  await request({action:"newWorkspace",text:goal,sequence:1})
  let refused=false
  try{await request({action:"newWorkspace",text:goal,sequence:2})}catch(e){refused=e.refused}
  if(!refused)throw Error("duplicate")
  await mark("recovered")
  await openFile("shared.txt")
  await wait(()=>!busy&&$("fileText").value==="base\n")
  const draft="iPhone draft\n"
  $("fileText").value=draft
  updateDirty()
  await mark("mac-edit")
  await run()
  await wait(()=>!busy&&!$("fileChanged").hidden)
  if($("fileText").value!==draft)throw Error("lost draft")
  let conflict=false
  try{await request({action:"fileSave",path:activeFile,text:draft,expectedSHA256:activeFileSHA,sequence:2})}
  catch(e){conflict=e.refused}
  if(!conflict||$("fileText").value!==draft)throw Error("conflict")
  await mark("conflict")
  $("fileText").value=activeFileOrig
  await openFile("shared.txt")
  await wait(()=>!busy&&$("fileText").value==="Mac edit\n")
  $("fileText").value="Mac + iPhone\n"
  updateDirty()
  $("fileSave").click()
  await wait(()=>!busy&&seq===2&&$("fileDirty").hidden)
  await showDiff("shared.txt",false)
  if(!$("gitDiff").textContent.includes("+Mac + iPhone"))throw Error("diff")
  await run({action:"gitStage",path:"shared.txt"})
  await wait(()=>!busy&&seq===3&&!$("gitCommitBox").hidden)
  await run({action:"gitCommit",message:"USB collaboration fixture"})
  await wait(()=>!busy&&seq===4&&$("gitCommitBox").hidden)
  await mark("committed")
  // SLEEP_CHECK
  await delay(800)
  await wait(()=>!busy&&!document.hidden)
  $("leave").click()
  await wait(()=>!token&&!store.get()&&$("main").hidden&&!$("createdTree").textContent)
  await mark("signed-out")
  document.body.innerHTML="<h2>Orkyn</h2><p>USB 协同测试已结束，手机已断开。可以关闭此标签页。</p>"
 }catch(e){await mark("failed")}
})()
</script>
"""
SLEEP = r"""
  const notice=document.createElement("section")
  notice.textContent="请锁屏 20 秒，再解锁并返回此页。"
  document.body.prepend(notice)
  const hiddenAt=await new Promise(resolve=>{
    document.addEventListener("visibilitychange",()=>{if(document.hidden)resolve(Date.now())})
  })
  await wait(()=>!document.hidden&&!busy,1200)
  const elapsed=Date.now()-hiddenAt
  await run()
  await wait(()=>!busy&&!disconnected)
  if(seq!==4||!$("createdTree").textContent.includes(t("等待 Mac 批准")))throw Error("resume")
  notice.remove()
  await mark("resumed",elapsed)
"""


def device_info(*args):
    raw = subprocess.check_output(
        ["xcrun", "devicectl", *args, "--json-output", "-"], stderr=subprocess.DEVNULL, timeout=12
    )
    return json.loads(raw)["result"]


def find_device():
    devices = device_info("list", "devices")["devices"]
    phones = [
        d
        for d in devices
        if d["connectionProperties"].get("transportType") == "wired"
        and d["hardwareProperties"].get("deviceType") == "iPhone"
        and d["hardwareProperties"].get("reality") == "physical"
        and d["connectionProperties"].get("pairingState") == "paired"
    ]
    if len(phones) != 1:
        raise SystemExit("Connect one paired, unlocked iPhone over USB.")
    uid = phones[0]["identifier"]
    if device_info("device", "info", "lockState", "--device", uid)["passcodeRequired"]:
        raise SystemExit("Unlock the iPhone and retry.")
    info = device_info("device", "info", "details", "--device", uid)
    peer = ipaddress.IPv6Address(info["connectionProperties"]["tunnelIPAddress"])
    route = subprocess.check_output(["route", "-n", "get", "-inet6", str(peer)], text=True)
    iface = re.search(r"interface:\s+(utun\d+)", route)
    if not iface or not peer.is_private:
        raise SystemExit("No private CoreDevice tunnel.")
    addresses = subprocess.check_output(["ifconfig", iface[1]], text=True)
    (local,) = [
        host
        for host in re.findall(r"inet6 ([a-f0-9:]+) prefixlen 64", addresses)
        if ipaddress.IPv6Address(host) in ipaddress.IPv6Network((peer, 64), strict=False)
    ]
    print(
        info["hardwareProperties"]["marketingName"],
        "iOS",
        info["deviceProperties"]["osVersionNumber"],
        "wired",
        flush=True,
    )
    return uid, str(peer), local, iface[1]


class Tunnel(ThreadingHTTPServer):
    address_family = socket.AF_INET6

    def verify_request(self, request, address):
        return address[0] == self.peer


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def upstream(self, body=None):
        c = http.client.HTTPConnection("127.0.0.1", self.server.port, timeout=10)
        try:
            if body is None:
                c.request("GET", "/")
            else:
                c.request(
                    "POST",
                    "/remote",
                    body,
                    {
                        "Authorization": self.headers.get("Authorization", ""),
                        "Content-Type": "application/json",
                        "Origin": f"http://127.0.0.1:{self.server.port}",
                    },
                )
            r = c.getresponse()
            return r.status, r.read()
        finally:
            c.close()

    def reply(self, status, body=b"", mime="application/json"):
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        s = self.server
        if (
            self.headers.get("Host") != s.host
            or self.path != s.path
            or "iPhone" not in self.headers.get("User-Agent", "")
        ):
            return self.reply(404)
        status, body = self.upstream()
        driver = DRIVER.replace("// SLEEP_CHECK", SLEEP if s.sleep_check else "")
        self.reply(status, body.replace(b"</html>", driver.encode() + b"</html>"), "text/html; charset=utf-8")

    def do_POST(self):
        s = self.server
        if (
            self.headers.get("Host") != s.host
            or self.headers.get("Origin") != "http://" + s.host
            or self.headers.get("Content-Type") != "application/json"
            or self.path not in ["/check", "/remote"]
        ):
            return self.reply(403)
        n = int(self.headers.get("Content-Length", "0"))
        if not 0 < n <= 4096:
            return self.reply(400)
        body = self.rfile.read(n)
        data = json.loads(body)
        if self.path == "/check":
            name = data.get("event")
            if name not in (
                "paired",
                "draft-retained",
                "recovered",
                "mac-edit",
                "conflict",
                "committed",
                "resumed",
                "signed-out",
                "failed",
            ):
                return self.reply(400)
            print("Safari", name, "width", data["width"], "fits", data["fit"], flush=True)
            if name == "mac-edit":
                if s.file.read_bytes() != b"base\n":
                    return self.reply(409)
                s.file.write_bytes(b"Mac edit\n")
            if name == "conflict" and s.file.read_bytes() != b"Mac edit\n":
                s.failed = True
            if name == "resumed":
                print("Safari hidden for", data["elapsed"], "ms", flush=True)
            if name == "failed" or not data["fit"]:
                s.failed = True
            if s.screenshots and name in ("paired", "recovered", "resumed") and data["visible"]:
                subprocess.run(
                    [
                        "xcrun",
                        "devicectl",
                        "device",
                        "capture",
                        "screenshot",
                        "--device",
                        s.uid,
                        "--destination",
                        str(s.screenshots / (name + ".png")),
                    ],
                    capture_output=True,
                    timeout=10,
                    check=True,
                )
            s.events.append(name)
            self.reply(200, b"{}")
            if name in ("signed-out", "failed"):
                s.done.set()
            return
        action = data.get("action")
        if action in ["fileRead", "gitDiff", "fileSave", "gitStage"]:
            if data.get("path") != "shared.txt":
                return self.reply(403)
            if action == "fileSave" and data.get("text") not in ("iPhone draft\n", "Mac + iPhone\n"):
                return self.reply(403)
        elif action == "gitCommit":
            if data.get("message") != "USB collaboration fixture":
                return self.reply(403)
        elif action not in ["pair", "sync", "newWorkspace", "leave"]:
            return self.reply(403)
        if action == "newWorkspace" and data.get("text") != "Orkyn USB workspace test":
            return self.reply(403)
        with s.guard:
            if action == "sync" and time.monotonic() < s.down:
                self.connection.close()
                return
            status, reply = self.upstream(body)
            if action == "newWorkspace" and status == 200 and not s.down:
                # The Mac has accepted the operation. Lose the response, then block
                # synchronization briefly so Safari exercises its reconnect state.
                s.down = time.monotonic() + 4.5
                print("Mac accepted workspace. Dropping reply and subsequent syncs for 4.5s.", flush=True)
                self.connection.close()
                return
            if action in ["fileSave", "gitStage", "gitCommit"]:
                s.files.append((action, status))
                print(action, status, flush=True)
            if action == "newWorkspace":
                s.results.append((data.get("sequence"), status))
            if action == "leave" and status == 200:
                s.revoked = self.upstream(b'{"action":"sync"}')[0] == 401
            self.reply(status, reply)


def run(args):
    uid, peer, local, iface = find_device()
    with Tunnel((local, 0), Handler, bind_and_activate=False) as s:
        s.peer = peer
        s.socket.setsockopt(
            socket.IPPROTO_IPV6, getattr(socket, "IPV6_BOUND_IF", 125), socket.if_nametoindex(iface)
        )
        s.server_bind()
        s.server_activate()
        s.host = f"[{local}]:{s.server_port}"
        s.path = "/" + secrets.token_urlsafe(16)
        s.done, s.guard = threading.Event(), threading.Lock()
        s.events, s.results = [], []
        s.failed, s.revoked = False, False
        s.locked = False
        s.down = 0
        s.uid, s.sleep_check, s.screenshots = uid, args.sleep_check, args.screenshots
        if s.screenshots:
            s.screenshots.mkdir(parents=True, exist_ok=True)
        s.files = []
        with (
            tempfile.TemporaryDirectory(prefix="orkyn-usb-") as work,
            subprocess.Popen(
                [Path("build/phone-check").resolve(), "--usb-test"], cwd=work, stdout=subprocess.PIPE, text=True
            ) as test,
        ):
            try:
                line = test.stdout.readline()
                launch = re.search(r"http://127.0.0.1:(\d+)#(\d{10})", line)
                if not launch:
                    raise RuntimeError("Device fixture failed to start")
                s.port = int(launch[1])
                (s.file,) = Path(work).glob("orkyn-phone-*/repo/shared.txt")
                threading.Thread(target=s.serve_forever, daemon=True).start()
                url = f"http://{s.host}{s.path}#{launch[2]}"
                launch_result = subprocess.run(
                    [
                        "xcrun",
                        "devicectl",
                        "device",
                        "process",
                        "launch",
                        "--device",
                        uid,
                        "--payload-url",
                        url,
                        "com.apple.mobilesafari",
                    ],
                    capture_output=True,
                    timeout=25,
                    check=False,
                )
                if launch_result.returncode:
                    raise RuntimeError("Unlock the phone and open Safari, then retry.")
                deadline = time.monotonic() + (210 if args.sleep_check else 65)
                while not s.done.wait(3):
                    if time.monotonic() > deadline or test.poll() is not None:
                        raise RuntimeError(f"Device timed out. Events {s.events}")
                    if (
                        device_info("device", "info", "lockState", "--device", uid)["passcodeRequired"]
                        and not s.locked
                    ):
                        print("Device locked during test", flush=True)
                        s.locked = True
                expected = (
                    ["paired", "draft-retained", "recovered", "mac-edit", "conflict", "committed"]
                    + (["resumed"] if args.sleep_check else [])
                    + ["signed-out"]
                )
                if args.sleep_check and not s.locked:
                    raise RuntimeError("Physical lock not observed")
                if s.files != [("fileSave", 409), ("fileSave", 200), ("gitStage", 200), ("gitCommit", 200)]:
                    raise RuntimeError(f"Unexpected write history {s.files}")
                if s.failed or s.events != expected or s.results != [(1, 200), (2, 409)] or not s.revoked:
                    raise RuntimeError(f"Events {s.events}, retries {s.results}, revoked {s.revoked}")
                output = test.communicate(timeout=6)[0]
                if test.returncode or "PASS " not in output:
                    raise RuntimeError("Mac did not confirm checkout isolation and approval")
                print(output.strip())
                print(
                    "PASS  iPhone Safari, lost response, replay, second checkout refused, revoked token rejected"
                )
            finally:
                if test.poll() is None:
                    test.terminate()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sleep-check", action="store_true", help="also wait for a manual lock/unlock cycle")
    parser.add_argument("--screenshots", type=Path, help="capture the test page on the device")
    run(parser.parse_args())
