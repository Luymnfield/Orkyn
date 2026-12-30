extension RemoteWorkspace {
    /// The page on the phone. It speaks the phone's language and pairs by itself when it was opened from the QR code.
    static let page = #"""
    <!doctype html>
    <html lang="zh"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'">
    <meta name="referrer" content="no-referrer"><title>Orkyn</title>
    <style>
    :root{color-scheme:light dark;--paper:#fbfcfd;--card:#fff;--soft:#f0f3f4;--ink:#202327;--quiet:#62686f;--accent:#2d6b60;--on:#fff;--line:#e2e5e8;--warn:#8c5a10}
    @media(prefers-color-scheme:dark){:root{--paper:#191c20;--card:#24272b;--soft:#303439;--ink:#f3f4f5;--quiet:#adb4ba;--accent:#8bd7c5;--on:#141312;--line:#3a3f45;--warn:#e0b46c}}
    *{box-sizing:border-box}[hidden]{display:none!important}
    body{max-width:680px;margin:auto;padding:16px 16px calc(24px + env(safe-area-inset-bottom));background:var(--paper);color:var(--ink);font:16px/1.5 system-ui;-webkit-text-size-adjust:100%}
    header,nav{display:flex;align-items:center;justify-content:space-between;gap:10px}h1{font-size:20px;margin:4px 0}h2{font-size:17px;margin:0 0 10px}
    section,article{background:var(--card);border:1px solid var(--line);border-radius:16px;padding:16px;margin:12px 0}
    article{border-color:var(--warn)}article button{margin-top:10px}
    pre{white-space:pre-wrap;overflow-wrap:anywhere;font:13px/1.5 ui-monospace,monospace;max-height:46vh;overflow:auto;margin:0}
    #messages{max-height:56vh;overflow:auto;overflow-wrap:anywhere}#messages>div{white-space:pre-wrap;margin:0 0 12px}
    .user{background:var(--soft);border-radius:14px;padding:10px 12px;margin-left:12%!important}.tool{color:var(--quiet);font-size:14px}.failure{color:var(--warn)}
    button,input,textarea{font:inherit;padding:11px 16px;border:1px solid var(--line);border-radius:12px}
    input,textarea{width:100%;margin:6px 0 12px;background:var(--paper);color:var(--ink)}button{border:0;color:var(--on);background:var(--accent);font-weight:600;min-height:44px}
    button.secondary{background:var(--soft);color:inherit}small{color:var(--quiet)}label{color:var(--quiet);font-size:14px}p,h2{overflow-wrap:anywhere}
    </style>
    <header><h1>Orkyn</h1><small id="status" role="status"></small></header>
    <section id="pairing"><h2 data-t="连接这台 Mac"></h2>
    <label><span data-t="两分钟内输入 Mac 上的配对码"></span><input id="code" inputmode="numeric" maxlength="10" autocomplete="off"></label>
    <label><span data-t="这台手机叫什么"></span><input id="device" maxlength="40"></label>
    <button id="pair" data-t="连接"></button></section>
    <main hidden id="main">
    <nav><small id="access"></small><button class="secondary" id="leave" data-t="断开"></button></nav>
    <div id="reviews"></div>
    <section id="chat"><h2 id="title"></h2><div id="messages"></div>
    <p id="pending" hidden></p>
    <div id="compose"><textarea id="prompt" rows="3" data-t="继续这段对话"></textarea><nav><button id="send" data-t="发送"></button><button id="stopTurn" class="secondary" hidden data-t="停止本轮"></button></nav></div></section>
    <section id="shell"><h2 data-t="终端"></h2><pre id="screen"></pre>
    <div id="editor"><input data-t="输入一行命令" id="line" autocapitalize="off" autocomplete="off" spellcheck="false">
    <nav><button id="interrupt" class="secondary">Ctrl+C</button><button id="write" data-t="执行"></button></nav></div></section>
    </main>
    <script>
    const words={
    "加入队列":["Queue","Einreihen"],"停止本轮":["Stop turn","Runde stoppen"],"停止当前任务？":["Stop the current task?","Aktuelle Aufgabe stoppen?"],
    "队列中的消息":["Messages in queue","Nachrichten in der Warteschlange"],
    "连接这台 Mac":["Connect to this Mac","Mit diesem Mac verbinden"],
    "两分钟内输入 Mac 上的配对码":["Enter the code from the Mac within two minutes","Gib den Code vom Mac innerhalb von zwei Minuten ein"],
    "这台手机叫什么":["Name of this phone","Name dieses Telefons"],"连接":["Connect","Verbinden"],"断开":["Disconnect","Trennen"],
    "继续这段对话":["Continue this conversation","Unterhaltung fortsetzen"],"发送":["Send","Senden"],"终端":["Terminal","Terminal"],
    "输入一行命令":["Enter one command","Einen Befehl eingeben"],"执行":["Run","Ausführen"],"等待连接":["Not connected","Nicht verbunden"],
    "请重新连接":["Please connect again","Bitte neu verbinden"],"请检查配对码":["Check the code","Prüfe den Code"],
    "操作未完成，请刷新确认":["Not completed. Refresh to check.","Nicht abgeschlossen. Lade neu, um es zu prüfen."],"已连接":["Connected","Verbunden"],
    "可以操作":["Can send and approve","Darf senden und freigeben"],"只能查看":["View only","Nur ansehen"],"进行中":["Working","In Arbeit"],
    "运行请求":["Request","Anfrage"],"允许这一次":["Allow once","Einmal erlauben"],"拒绝":["Decline","Ablehnen"],
    "确认允许这条请求？":["Allow this request?","Diese Anfrage erlauben?"],"没有确认，请核对后重试":["Not confirmed. Check and try again.","Nicht bestätigt. Prüfe es und versuche es erneut."],
    "正在重新连接":["Reconnecting","Verbindung wird wiederhergestellt"],"连接不上，请检查配对码":["Could not connect. Check the code.","Verbindung nicht möglich. Prüfe den Code."],
    "在共享的终端里执行这行命令？":["Run this command in the shared terminal?","Diesen Befehl im freigegebenen Terminal ausführen?"]}
    const lang=(navigator.language||"").slice(0,2), t=s=>lang==="zh"||!words[s]?s:words[s][lang==="de"?1:0]
    document.documentElement.lang=lang==="zh"?"zh":lang==="de"?"de":"en"
    for(const e of document.querySelectorAll("[data-t]")){const s=t(e.dataset.t);if(/INPUT|TEXTAREA/.test(e.tagName)){e.placeholder=s;e.setAttribute("aria-label",s)}else e.textContent=s}
    const $=id=>document.getElementById(id), statusText=s=>$("status").textContent=t(s)
    const store={get:()=>{try{return localStorage.getItem("grant")}catch{return null}},set:v=>{try{v?localStorage.setItem("grant",v):localStorage.removeItem("grant")}catch{}}}
    const agent=navigator.userAgent;$("device").value=/iPhone/.test(agent)?"iPhone":/iPad/.test(agent)?"iPad":/Android/.test(agent)?"Android":"Phone"
    let turn=null, token=store.get(), seq=0, busy=false, reviews="", shown="", uncertain=null
    statusText("等待连接")
    function clear(){
      token=null;store.set(null);$("main").hidden=true;$("pairing").hidden=false
      for(const id of ["prompt","line","code"])$(id).value=""
      for(const id of ["messages","screen","reviews","title","pending"])$(id).textContent=""
      reviews=shown="";statusText("请重新连接")
    }
    async function request(data){
      const res=await fetch("/remote",{method:"POST",headers:{"Content-Type":"application/json",Authorization:"Bearer "+(token||"")},
        body:JSON.stringify(data),signal:AbortSignal.timeout(10000)})
      if(res.status===401){clear();throw Error("请检查配对码")}
      if(!res.ok){const e=Error("操作未完成，请刷新确认");e.refused=true;throw e}
      return res.json()
    }
    function output(box,change){
      const end=box.scrollHeight-box.scrollTop-box.clientHeight<24
      change();if(end)box.scrollTop=box.scrollHeight
    }
    function render(s){
      seq=s.sequence;$("main").hidden=false;$("pairing").hidden=true
      statusText("已连接");$("access").textContent=t(s.writable?"可以操作":"只能查看")
      $("chat").hidden=s.title==null;$("shell").hidden=s.terminal==null
      turn=s.turn||null
      $("stopTurn").hidden=!s.writable||!turn
      $("pending").hidden=!s.queued;$("pending").textContent=s.queued?t("队列中的消息")+" · "+s.queued:""
      $("send").textContent=t(s.busy?"加入队列":"发送")
      $("compose").hidden=!s.writable||(s.busy&&!turn);$("editor").hidden=!s.writable||!s.running
      $("title").textContent=(s.title||"")+(s.busy?" · "+t("进行中"):"")
      const list=JSON.stringify(s.entries.map(e=>[e.kind,e.text]))
      if(shown!==list){shown=list;output($("messages"),()=>$("messages").replaceChildren(...s.entries.filter(e=>e.text).map(e=>{
        const d=document.createElement("div");d.className=e.kind;d.textContent=e.text;return d})))}
      const screen=(s.terminal||"").replace(/\x1b\[[0-9;?]*[a-zA-Z]/g,"")
      if($("screen").textContent!==screen)output($("screen"),()=>$("screen").textContent=screen)
      const ids=s.reviews.map(r=>r.id).join()
      if(reviews===ids)return
      reviews=ids;$("reviews").replaceChildren()
      for(const r of s.reviews){
        const a=document.createElement("article"),p=document.createElement("pre")
        p.textContent=[r.provider,r.directory,r.tool||t("运行请求"),r.context,r.detail].join("\n");a.append(p)
        if(s.writable)for(const allow of [false,true]){
          const b=document.createElement("button");b.textContent=t(allow?"允许这一次":"拒绝");b.style.marginRight="10px"
          if(!allow)b.className="secondary"
          b.onclick=()=>{if(!allow||confirm(t("确认允许这条请求？")))run({action:"decide",review:r.id,allow})};a.append(b)
        }
        $("reviews").append(a)
      }
    }
    async function run(op,field){
      if(busy||!token)return
      busy=true
      try{
        if(op&&!uncertain){
          uncertain={sequence:seq+1,field,text:op.text}
          await request({...op,sequence:seq+1})
        }
        const state=await request({action:"sync"})
        render(state)
        if(uncertain){
          const {sequence,field,text}=uncertain
          uncertain=null
          if(state.sequence<sequence)statusText("没有确认，请核对后重试")
          else if(field&&$(field).value===text)$(field).value=""
        }
      }catch(e){
        if(!token)return
        if(e.refused){uncertain=null;alert(t(e.message))}
        statusText("正在重新连接")
      }finally{busy=false}
    }
    async function pair(){
      try{const r=await request({action:"pair",name:$("device").value,code:$("code").value})
        token=r.token;store.set(token);$("code").value="";run()
      }catch(e){statusText("连接不上，请检查配对码")}
    }
    $("pair").onclick=pair
    $("leave").onclick=()=>clear()
    $("stopTurn").onclick=()=>{if(turn&&confirm(t("停止当前任务？")))run({action:"stopTurn",turn})}
    $("send").onclick=()=>run({action:turn?"queue":"send",turn,text:$("prompt").value},"prompt")
    $("interrupt").onclick=()=>run({action:"interrupt"})
    $("write").onclick=()=>{if(confirm(t("在共享的终端里执行这行命令？")))run({action:"write",text:$("line").value},"line")}
    // The code follows the # sign, so it is never sent to a server as part of the address.
    function scanned(){
      const code=location.hash.slice(1);if(!/^\d{10}$/.test(code))return false
      history.replaceState(null,"",location.pathname);token=null;$("code").value=code;pair();return true
    }
    addEventListener("hashchange",scanned)
    setInterval(()=>{if(!document.hidden)run()},2000);if(!scanned())run()
    </script></html>
    """#
}
