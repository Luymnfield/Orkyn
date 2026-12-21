extension RemoteWorkspace {
    static let page = #"""
    <!doctype html>
    <html lang="zh"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'">
    <title>Orkyn Remote</title>
    <style>
    :root{color-scheme:light dark;--paper:#f7f5f0;--card:#fffdf9;--ink:#1f1d19;--accent:#2d4a80;--line:#dedbd4}
    @media(prefers-color-scheme:dark){:root{--paper:#171614;--card:#22201d;--ink:#ede8de;--accent:#9fb5e6;--line:#45423f}}
    *{box-sizing:border-box}body{max-width:680px;margin:auto;padding:20px;background:var(--paper);color:var(--ink);font:16px/1.5 system-ui}
    header,nav{display:flex;align-items:center;justify-content:space-between;gap:8px}h1{font:26px Georgia}h2{font-size:17px}
    section,article{background:var(--card);border:1px solid var(--line);border-radius:16px;padding:16px;margin:12px 0}
    pre{white-space:pre-wrap;overflow-wrap:anywhere;font:14px/1.5 ui-monospace,monospace;max-height:46vh;overflow:auto}
    #messages{font:inherit}button,input,textarea{font:inherit;padding:10px;border:1px solid var(--line);border-radius:10px}
    input,textarea{width:100%;margin:6px 0 12px;background:var(--paper);color:var(--ink)}button{color:var(--paper);background:var(--accent);font-weight:600}
    button.secondary{background:transparent;color:inherit}small{color:var(--accent)}p,h2{overflow-wrap:anywhere}
    </style>
    <header><h1>Orkyn Remote</h1><small id="status">等待配对</small></header>
    <section id="pairing"><h2>连接这台 Mac</h2>
    <label>设备名称<input id="device" maxlength="40" value="Phone"></label>
    <label>两分钟内输入 Mac 上的配对码<input id="code" inputmode="numeric" maxlength="10" autocomplete="off"></label>
    <button id="pair">配对</button></section>
    <main hidden id="main">
    <nav><small id="access"></small><button class="secondary" id="leave">断开</button></nav>
    <div id="reviews"></div>
    <section id="chat"><h2 id="title"></h2><pre id="messages"></pre>
    <div id="compose"><textarea id="prompt" rows="3" placeholder="继续这段对话"></textarea><button id="send">发送</button></div></section>
    <section id="shell"><h2>终端</h2><pre id="screen"></pre>
    <div id="editor"><input placeholder="输入一行命令" id="line" autocapitalize="off" autocomplete="off" spellcheck="false">
    <nav><button id="interrupt" class="secondary">Ctrl+C</button><button id="write">执行</button></nav></div></section>
    </main>
    <script>
    const $=id=>document.getElementById(id), statusText=s=>$("status").textContent=s
    let token=sessionStorage.getItem("grant"), seq=0, busy=false, reviews="", uncertain=null
    function clear(){
      token=null;sessionStorage.removeItem("grant");$("main").hidden=true;$("pairing").hidden=false
      for(const id of ["prompt","line","code"])$(id).value=""
      for(const id of ["messages","screen","reviews","title"])$(id).textContent=""
      reviews="";statusText("请重新配对")
    }
    async function request(data){
      const res=await fetch("/remote",{method:"POST",headers:{"Content-Type":"application/json",Authorization:"Bearer "+(token||"")},
        body:JSON.stringify(data),signal:AbortSignal.timeout(10000)})
      if(res.status===401){clear();throw Error("请检查配对码")}
      if(!res.ok)throw Error("操作未完成，请刷新确认")
      return res.json()
    }
    function output(id,text){
      const box=$(id), end=box.scrollHeight-box.scrollTop-box.clientHeight<24
      if(box.textContent!==text){box.textContent=text;if(end)box.scrollTop=box.scrollHeight}
    }
    function render(s){
      seq=s.sequence;$("main").hidden=false;$("pairing").hidden=true
      statusText("已同步");$("access").textContent=s.writable?"允许操作":"只读"
      $("chat").hidden=s.title==null;$("shell").hidden=s.terminal==null
      $("compose").hidden=!s.writable||s.busy;$("editor").hidden=!s.writable||!s.running
      $("title").textContent=(s.title||"")+(s.busy?" · 进行中":"")
      output("messages",s.entries.map(e=>e.kind+" · "+e.text).join("\n\n"))
      output("screen",(s.terminal||"").replace(/\x1b\[[0-9;?]*[a-zA-Z]/g,""))
      const ids=s.reviews.map(r=>r.id).join()
      if(reviews===ids)return
      reviews=ids;$("reviews").replaceChildren()
      for(const r of s.reviews){
        const a=document.createElement("article"),p=document.createElement("pre")
        p.textContent=[r.provider,r.directory,r.tool||"运行请求",r.context,r.detail].join("\n");a.append(p)
        if(s.writable)for(const allow of [false,true]){
          const b=document.createElement("button");b.textContent=allow?"允许本次":"拒绝";b.style.marginRight="10px"
          b.onclick=()=>{if(!allow||confirm("确认批准这条请求？"))run({action:"decide",review:r.id,allow})};a.append(b)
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
          if(state.sequence<sequence)statusText("未确认，请核对后重试")
          else if(field&&$(field).value===text)$(field).value=""
        }
      }catch(e){
        if(!token)return
        if(e.message.startsWith("操作")){uncertain=null;alert(e.message)}
        statusText("等待重连")
      }finally{busy=false}
    }
    $("pair").onclick=async()=>{
      try{const r=await request({action:"pair",name:$("device").value,code:$("code").value})
        token=r.token;sessionStorage.setItem("grant",token);$("code").value="";run()
      }catch(e){statusText("无法配对，请检查连接和配对码")}
    }
    $("leave").onclick=()=>{clear();location.reload()}
    $("send").onclick=()=>run({action:"send",text:$("prompt").value},"prompt")
    $("interrupt").onclick=()=>run({action:"interrupt"})
    $("write").onclick=()=>{if(confirm("在共享终端执行这行命令？"))run({action:"write",text:$("line").value},"line")}
    setInterval(()=>{if(!document.hidden)run()},2000);run()
    </script></html>
    """#
}
