extension RemoteWorkspace {
    /// The page on the phone. It speaks the phone's language and pairs by itself when it was opened from the QR code.
    static let page = #"""
    <!doctype html>
    <html lang="zh"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; img-src blob:; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'">
    <meta name="referrer" content="no-referrer"><title>Orkyn</title>
    <style>
    :root{color-scheme:light dark;--paper:#fbfcfd;--card:#fff;--soft:#f0f3f4;--ink:#202327;--quiet:#62686f;--accent:#2d6b60;--on:#fff;--line:#e2e5e8;--warn:#8c5a10}
    @media(prefers-color-scheme:dark){:root{--paper:#191c20;--card:#24272b;--soft:#303439;--ink:#f3f4f5;--quiet:#adb4ba;--accent:#8bd7c5;--on:#141312;--line:#3a3f45;--warn:#e0b46c}}
    *{box-sizing:border-box}[hidden]{display:none!important}
    body{max-width:680px;margin:auto;padding:16px 16px calc(24px + env(safe-area-inset-bottom));background:var(--paper);color:var(--ink);font:16px/1.5 system-ui;-webkit-text-size-adjust:100%}
    header,nav{display:flex;align-items:center;justify-content:space-between;gap:10px}h1{font-size:20px;margin:4px 0}h2{font-size:17px;margin:0 0 10px}
    section,article{background:var(--card);border:1px solid var(--line);border-radius:16px;padding:16px;margin:12px 0}
    article{border-color:var(--warn)}article button{margin-top:10px}
    article.calm{border-color:var(--line)}article h2{margin:0}article small{display:block}article textarea{margin:12px 0 0}
    article .part{margin-top:12px}article .part pre{background:var(--soft);border-radius:12px;padding:10px 12px;font:14px/1.5 system-ui}
    article img{max-width:100%;border-radius:12px;margin-top:10px;display:block}a.save{display:inline-block;margin-top:10px;color:var(--accent)}
    button:disabled{opacity:.45}
    pre{white-space:pre-wrap;overflow-wrap:anywhere;font:13px/1.5 ui-monospace,monospace;max-height:46vh;overflow:auto;margin:0}
    #messages{max-height:56vh;overflow:auto;overflow-wrap:anywhere}#messages>div{white-space:pre-wrap;margin:0 0 12px}
    .user{background:var(--soft);border-radius:14px;padding:10px 12px;margin-left:12%!important}.tool{color:var(--quiet);font-size:14px}.failure{color:var(--warn)}
    .row{display:flex;align-items:center;justify-content:space-between;gap:8px;padding:6px 0;border-bottom:1px solid var(--line)}.row:last-child{border-bottom:0}
    .path{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font:13px/1.4 ui-monospace,monospace;text-align:left;background:transparent;color:inherit;padding:6px 0;min-height:36px}
    .mini{padding:6px 10px;min-height:36px;font-size:13px;font-weight:600;white-space:nowrap}
    .badge{font:12px ui-monospace,monospace;color:var(--quiet);min-width:22px}.badge.u{color:var(--warn)}
    #fileList,#gitList{max-height:220px;overflow:auto;margin:6px 0}
    #gitDiff,#fileEditor{margin-top:8px;padding-top:10px;border-top:1px solid var(--line)}
    #fileText{font:13px/1.45 ui-monospace,monospace}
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
    <small id="network" role="status" hidden data-t="连接中断，已保留草稿，恢复后请核对"></small>
    <div id="reviews"></div>
    <section id="notices" hidden><h2 data-t="有事时提醒我"></h2>
      <p data-t="在手机上装好免费的 ntfy 应用，添加订阅，填入这个主题："></p><pre id="topic"></pre>
      <nav><button id="copyTopic" class="secondary" data-t="复制主题"></button><button id="noticesDone" class="secondary" data-t="已经设好"></button></nav></section>
    <section id="workspace" hidden><h2 data-t="独立工作区"></h2>
      <div id="newTree"><small data-t="从当前提交创建。新任务需在 Mac 上批准。"></small>
      <textarea id="taskGoal" rows="2" maxlength="2000" data-t="任务描述"></textarea>
      <button id="createTree" data-t="创建工作区并申请执行"></button></div>
      <div id="createdTree" role="status"></div>
    </section>
    <section id="chat"><h2 id="title"></h2><div id="messages"></div>
    <p id="pending" hidden></p>
    <div id="compose"><textarea id="prompt" rows="3" data-t="继续这段对话"></textarea><nav><button id="send" data-t="发送"></button><button id="stopTurn" class="secondary" hidden data-t="停止本轮"></button></nav></div></section>
    <section id="shell"><h2 data-t="终端"></h2><pre id="screen"></pre>
    <div id="editor"><input data-t="输入一行命令" id="line" autocapitalize="off" autocomplete="off" spellcheck="false">
    <nav><button id="interrupt" class="secondary">Ctrl+C</button><button id="write" data-t="执行"></button></nav></div></section>
    <section id="gitSection" hidden><h2 id="gitTitle" data-t="代码差异"></h2><div id="gitList"></div><pre id="gitDiff" hidden></pre>
    <div id="gitCommitBox" hidden><input id="commitMsg" data-t="提交说明" maxlength="2000">
    <nav><small data-t="仅提交暂存文件，不自动推送"></small><button id="commitBtn" data-t="提交"></button></nav></div></section>
    <section id="filesSection" hidden><h2 data-t="文件"></h2><input id="fileFilter" data-t="筛选文件" autocapitalize="off" autocomplete="off" spellcheck="false">
    <div id="fileList"></div><div id="fileEditor" hidden><nav><small id="fileName"></small><small id="fileDirty" hidden data-t="未保存"></small></nav>
    <small id="fileChanged" hidden data-t="文件已在别处更新，已保留草稿"></small>
    <textarea id="fileText" rows="9" autocapitalize="off" autocomplete="off" spellcheck="false"></textarea>
    <nav><button id="fileReload" class="secondary" data-t="重载"></button><button id="fileSave" hidden data-t="保存"></button></nav></div></section>
    </main>
    <script>
    const words={
    "现在没有要你决定的事。":["Nothing needs your decision right now.","Im Moment musst du nichts entscheiden."],
    "有事时提醒我":["Notify me","Benachrichtige mich"],
    "在手机上装好免费的 ntfy 应用，添加订阅，填入这个主题：":["Install the free ntfy app on this phone, add a subscription and enter this topic:","Installiere die kostenlose App ntfy, füge ein Abo hinzu und gib dieses Thema ein:"],
    "复制主题":["Copy topic","Thema kopieren"],"已复制":["Copied","Kopiert"],"已经设好":["Done","Erledigt"],
    "待确认":["Needs your approval","Wartet auf deine Freigabe"],"等你验收":["Ready for your review","Wartet auf deine Prüfung"],
    "正在验收":["Being checked","Wird geprüft"],"已完成":["Done","Fertig"],"已停止":["Stopped","Gestoppt"],"失败":["Failed","Fehlgeschlagen"],"条件不符":["Conditions not met","Bedingungen nicht erfüllt"],
    "完整要求":["Full request","Vollständiger Auftrag"],"怎样才算完成":["Done when","Fertig, wenn"],"退回原因，会一起发给成员":["Why it was sent back. Goes to the member.","Grund der Rückgabe. Geht an das Mitglied."],
    "上一步的结果，会一起发给成员":["Earlier results. They go to the member.","Frühere Ergebnisse. Sie gehen an das Mitglied."],
    "成果":["Result","Ergebnis"],"没做成":["It did not work","Es hat nicht geklappt"],"验收记录":["Check","Prüfung"],"成员没有写明结果。":["The member gave no result.","Das Mitglied hat kein Ergebnis genannt."],
    "前面的文件，会一起交给成员":["Earlier files. They go to the member.","Frühere Dateien. Sie gehen an das Mitglied."],
    "要改什么？退回时会发给成员":["What should change? Sent to the member.","Was soll sich ändern? Geht an das Mitglied."],
    "退回重做":["Send back","Zurückgeben"],"再试一次":["Try again","Nochmal versuchen"],"通过":["Accept","Annehmen"],"批准":["Approve","Freigeben"],
    "通过这项成果？":["Accept this result?","Dieses Ergebnis annehmen?"],"保存文件":["Save file","Datei sichern"],"太大，请在 Mac 上看":["Too large. Open it on the Mac.","Zu groß. Öffne sie am Mac."],
    "批准此步骤？":["Approve this step?","Diesen Schritt bestätigen?"],
    "拒绝并停止后续步骤？":["Reject and stop future steps?","Ablehnen und weitere Schritte stoppen?"],
    "独立工作区":["Isolated workspace","Isolierter Arbeitsbereich"],
    "从当前提交创建。新任务需在 Mac 上批准。":["Starts at the current commit. Approve the new task on your Mac.","Startet beim aktuellen Commit. Aufgabe am Mac freigeben."],
    "任务描述":["Task description","Aufgabenbeschreibung"],
    "创建工作区并申请执行":["Create workspace and request approval","Arbeitsbereich und Anfrage erstellen"],
    "等待 Mac 批准":["Awaiting approval on Mac","Wartet auf Freigabe am Mac"],
    "已结束":["Ended","Beendet"],
    "连接中断，已保留草稿，恢复后请核对":["Connection lost. Draft retained. Check after reconnecting.","Verbindung unterbrochen. Entwurf erhalten. Nach Wiederverbindung prüfen."],
    "加入队列":["Queue","Einreihen"],"停止本轮":["Stop turn","Runde stoppen"],"停止当前任务？":["Stop the current task?","Aktuelle Aufgabe stoppen?"],
    "队列中的消息":["Messages in queue","Nachrichten in der Warteschlange"],
    "连接这台 Mac":["Connect to this Mac","Mit diesem Mac verbinden"],
    "两分钟内输入 Mac 上的配对码":["Enter the code from the Mac within two minutes","Gib den Code vom Mac innerhalb von zwei Minuten ein"],
    "这台手机叫什么":["Name of this phone","Name dieses Telefons"],"连接":["Connect","Verbinden"],"断开":["Disconnect","Trennen"],
    "继续这段对话":["Continue this conversation","Unterhaltung fortsetzen"],"发送":["Send","Senden"],"终端":["Terminal","Terminal"],
    "输入一行命令":["Enter one command","Einen Befehl eingeben"],"执行":["Run","Ausführen"],"等待连接":["Not connected","Nicht verbunden"],
    "请重新连接":["Please connect again","Bitte neu verbinden"],"请检查配对码":["Check the code","Prüfe den Code"],
    "操作未完成，请刷新确认":["Not completed. Refresh to check.","Nicht abgeschlossen. Lade neu, um es zu prüfen."],"已连接":["Connected","Verbunden"],
    "可以操作":["Control enabled","Steuerung erlaubt"],"只能查看":["View only","Nur ansehen"],"进行中":["Working","In Arbeit"],
    "运行请求":["Request","Anfrage"],"允许这一次":["Allow once","Einmal erlauben"],"拒绝":["Decline","Ablehnen"],
    "确认允许这条请求？":["Allow this request?","Diese Anfrage erlauben?"],"没有确认，请核对后重试":["Not confirmed. Check and try again.","Nicht bestätigt. Prüfe es und versuche es erneut."],
    "正在重新连接":["Reconnecting","Verbindung wird wiederhergestellt"],"连接不上，请检查配对码":["Could not connect. Check the code.","Verbindung nicht möglich. Prüfe den Code."],
    "在共享的终端里执行这行命令？":["Run this command in the shared terminal?","Diesen Befehl im freigegebenen Terminal ausführen?"],
    "代码差异":["Changes","Änderungen"],"提交说明":["Commit message","Commit-Nachricht"],"提交":["Commit","Commit"],
    "仅提交暂存文件，不自动推送":["Commits staged files only; never pushes","Committed nur gestagte Dateien; kein Push"],
    "暂存":["Stage","Stagen"],"取消":["Unstage","Zurücknehmen"],"工作区干净":["Working tree is clean","Arbeitsverzeichnis ist sauber"],
    "无文本差异":["No text diff","Kein Text-Diff"],"文件":["Files","Dateien"],"筛选文件":["Filter files","Dateien filtern"],
    "文件已在别处更新，已保留草稿":["Updated elsewhere. Your draft is still here.","Andernorts geändert. Dein Entwurf bleibt erhalten."],
    "未保存":["Unsaved","Ungespeichert"],"重载":["Reload","Neu laden"],"保存":["Save","Speichern"],
    "只读文件（受保护或未授权写入）":["Read only (protected or view-only)","Schreibgeschützt (geschützt oder nur Lesen)"],
    "保存未完成（可能已被外部修改），已保留草稿":["Save failed (file may have changed externally). Draft kept.","Speichern fehlgeschlagen (evtl. extern geändert). Entwurf behalten."],
    "已保存":["Saved","Gespeichert"],"已提交":["Committed","Committed"],
    "提交已暂存的文件？":["Commit the staged files?","Gestagte Dateien committen?"]}
    const lang=(navigator.language||"").slice(0,2), t=s=>lang==="zh"||!words[s]?s:words[s][lang==="de"?1:0]
    document.documentElement.lang=lang==="zh"?"zh":lang==="de"?"de":"en"
    for(const e of document.querySelectorAll("[data-t]")){const s=t(e.dataset.t);if(/INPUT|TEXTAREA/.test(e.tagName)){e.placeholder=s;e.setAttribute("aria-label",s)}else e.textContent=s}
    const $=id=>document.getElementById(id), statusText=s=>$("status").textContent=t(s)
    const store={get:()=>{try{return localStorage.getItem("grant")}catch{return null}},set:v=>{try{v?localStorage.setItem("grant",v):localStorage.removeItem("grant")}catch{}}}
    const agent=navigator.userAgent;$("device").value=/iPhone/.test(agent)?"iPhone":/iPad/.test(agent)?"iPad":/Android/.test(agent)?"Android":"Phone"
    let disconnected=false, turn=null, token=store.get(), seq=0, busy=false, reviews="", shown="", gitShown="", filesShown="", uncertain=null
    let changedSHA="", activeFile=null, activeFileSHA="", activeFileOrig="", activeFileEditable=false, allFiles=[], canWrite=false
    statusText("等待连接")
    function clear(){
      disconnected=false;uncertain=null;seq=0;$("network").hidden=true
      $("workspace").hidden=true;$("createdTree").textContent="";$("taskGoal").value=""
      changedSHA="";$("fileChanged").hidden=true;token=null;store.set(null);$("main").hidden=true;$("pairing").hidden=false
      for(const id of ["prompt","line","code","commitMsg","fileFilter","fileText"])$(id).value=""
      for(const id of ["messages","screen","reviews","title","pending","gitList","gitDiff","fileList","fileName"])$(id).textContent=""
      $("gitSection").hidden=true;$("filesSection").hidden=true;$("fileEditor").hidden=true;$("gitDiff").hidden=true
      cards.clear();$("notices").hidden=true
      reviews=shown=gitShown=filesShown="";activeFile=null;activeFileSHA="";activeFileOrig="";allFiles=[];statusText("请重新连接")
    }
    async function request(data,limit=10000){
      const res=await fetch("/remote",{method:"POST",headers:{"Content-Type":"application/json",Authorization:"Bearer "+(token||"")},
        body:JSON.stringify(data),signal:AbortSignal.timeout(limit)})
      if(res.status===401){clear();throw Error("请检查配对码")}
      if(!res.ok){const e=Error("操作未完成，请刷新确认");e.refused=true;throw e}
      return res.json()
    }
    function output(box,change){
      const end=box.scrollHeight-box.scrollTop-box.clientHeight<24
      change();if(end)box.scrollTop=box.scrollHeight
    }
    function updateDirty(){
      const d=activeFile!=null&&$("fileText").value!==activeFileOrig
      $("fileDirty").hidden=!d
      $("fileSave").hidden=!canWrite||!activeFileEditable
      $("fileSave").disabled=!d
      $("fileText").readOnly=!canWrite||!activeFileEditable
    }
    function renderFiles(){
      const q=($("fileFilter").value||"").trim().toLowerCase()
      const list=q?allFiles.filter(p=>p.toLowerCase().includes(q)):allFiles
      const key=list.join("\n")
      if(filesShown===key)return
      filesShown=key
      $("fileList").replaceChildren(...list.slice(0,80).map(p=>{
        const row=document.createElement("div");row.className="row"
        const b=document.createElement("button");b.className="path";b.textContent=p
        b.onclick=()=>openFile(p);row.append(b);return row
      }))
    }
    async function openFile(p){
      if(!token)return
      if(activeFile&&$("fileText").value!==activeFileOrig&&!confirm(t("未保存")+"?"))return
      try{
        const previous=activeFile, draft=$("fileText").value, grant=token
        const f=await request({action:"fileRead",path:p})
        if(grant!==token||previous!==activeFile||draft!==$("fileText").value)return
        changedSHA="";$("fileChanged").hidden=true
        activeFile=f.path;activeFileSHA=f.sha256;activeFileOrig=f.content;activeFileEditable=!!f.editable
        $("fileEditor").hidden=false;$("fileName").textContent=f.path;$("fileText").value=f.content
        if(!activeFileEditable||!canWrite)statusText("只读文件（受保护或未授权写入）")
        updateDirty()
      }catch(e){alert(t(e.message))}
    }
    async function showDiff(p,staged){
      if(!token)return
      try{
        const r=await request({action:"gitDiff",path:p,staged:!!staged})
        $("gitDiff").hidden=false;$("gitDiff").textContent=r.diff||t("无文本差异")
      }catch(e){alert(t(e.message))}
    }
    const states={ready:"进行中",sending:"进行中",running:"进行中",waiting:"待确认",checking:"正在验收",reviewing:"等你验收",completed:"已完成",stopped:"已停止",failed:"失败",unmatched:"条件不符"}
    // A card stays the same element until its step changes, so a reason that is being typed is not lost.
    const cards=new Map(), cardKey=w=>w.id+w.stamp+canWrite
    const add=(box,tag,text,cls)=>{const e=document.createElement(tag);if(text!=null)e.textContent=text;if(cls)e.className=cls;box.append(e);return e}
    async function openWorkflowFile(w,i,box,button){
      const grant=token;button.disabled=true
      try{
        const f=await request({action:"workflowFile",run:w.run,review:w.id,stamp:w.stamp,file:i},60000)
        if(grant!==token)return
        const bytes=Uint8Array.from(atob(f.data),c=>c.charCodeAt(0)), view=document.createElement("div")
        if(f.text!=null)add(view,"pre",f.text)
        // Only known picture types get here. Anything else is never given to the browser as a page.
        if(f.picture)add(view,"img").src=URL.createObjectURL(new Blob([bytes],{type:f.picture}))
        const save=add(view,"a",t("保存文件"),"save");save.download=f.name;save.href=URL.createObjectURL(new Blob([bytes],{type:"application/octet-stream"}))
        box.replaceChildren(view)
      }catch(e){if(token)alert(t(e.message in words?e.message:"操作未完成，请刷新确认"))}finally{button.disabled=false}
    }
    function card(w){
      const key=cardKey(w);if(cards.has(key))return cards.get(key)
      const a=document.createElement("article");if(!w.decision)a.className="calm"
      const part=(title,text)=>{if(!text)return;const d=add(a,"div",null,"part");add(d,"small",t(title));add(d,"pre",text)}
      add(a,"small",t(states[w.state]||"进行中"));add(a,"h2",w.goal)
      add(a,"div",w.member+(w.task===w.goal?"":" · "+w.task))
      part("完整要求",w.brief);part("怎样才算完成",w.criteria);part("退回原因，会一起发给成员",w.feedback);part("上一步的结果，会一起发给成员",w.input)
      if(!w.failed)part("成果",w.result||(w.decision==="review"&&!w.files.length?t("成员没有写明结果。"):""))
      part(w.failed?"没做成":"验收记录",w.verdict)
      if(w.files.length&&w.decision==="approve")add(a,"small",t("前面的文件，会一起交给成员")).style.marginTop="12px"
      w.files.forEach((f,i)=>{
        const size=f.size<1000?f.size+" B":f.size<1e6?Math.round(f.size/1000)+" KB":(f.size/1e6).toFixed(1)+" MB"
        const row=add(a,"div",null,"row"),b=add(row,"button",f.name,"path file"),box=add(a,"div");add(row,"small",size)
        if(f.size>1e7){b.disabled=true;add(row,"small",t("太大，请在 Mac 上看"))}else b.onclick=()=>openWorkflowFile(w,i,box,b)
      })
      const act=(decision,question,text)=>{if(!question||confirm(t(question)))run({action:"workflow",run:w.run,review:w.id,stamp:w.stamp,decision,text})}
      const button=(title,main,go)=>{const b=add(a,"button",t(title),main?"":"secondary");b.style.marginRight="10px";b.onclick=go;return b}
      if(canWrite&&w.decision==="approve"){
        button("拒绝",false,()=>act("reject","拒绝并停止后续步骤？"));button("批准",true,()=>act("approve","批准此步骤？"))
      }
      if(canWrite&&w.decision==="review"){
        const reason=add(a,"textarea");reason.rows=2;reason.maxLength=1000;reason.placeholder=t("要改什么？退回时会发给成员");reason.setAttribute("aria-label",reason.placeholder)
        const back=button(w.failed?"再试一次":"退回重做",w.failed,()=>act("sendBack",null,reason.value))
        reason.oninput=()=>back.disabled=!w.failed&&!reason.value.trim();reason.oninput()
        if(!w.failed)button("通过",true,()=>act("accept","通过这项成果？"))
      }
      cards.set(key,a);return a
    }
    function render(s){
      let hushed=null;try{hushed=localStorage.getItem("notices")}catch{}
      $("notices").hidden=!s.notices||hushed===s.notices;$("topic").textContent=(s.notices||"").replace("https://ntfy.sh/","")
      disconnected=false;$("network").hidden=true
      $("workspace").hidden=!s.canCreateWorkspace&&!s.createdWorkspace
      $("newTree").hidden=!s.canCreateWorkspace
      $("createdTree").textContent=s.createdWorkspace?s.createdWorkspace+" · "+t(s.workspaceStatus==="review"?"等待 Mac 批准":s.workspaceStatus==="running"?"进行中":"已结束"):""
      seq=s.sequence;canWrite=!!s.writable;$("main").hidden=false;$("pairing").hidden=true
      statusText("已连接");if(s.onlineCount>1)$("status").textContent+=" · "+s.onlineCount; $("access").textContent=t(s.writable?"可以操作":"只能查看")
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
      $("gitSection").hidden=!s.gitAllowed||!s.git
      if(s.gitAllowed&&s.git){
        $("gitTitle").textContent=t("代码差异")+" · "+(s.git.branch||"HEAD")+(s.git.head?" "+s.git.head:"")
        $("gitCommitBox").hidden=!s.writable||!s.git.stagedCount||s.git.conflicts>0
        const gkey=JSON.stringify(s.git.entries)+s.writable
        if(gitShown!==gkey){
          gitShown=gkey
          if(!s.git.entries.length){
            const empty=document.createElement("small");empty.textContent=t("工作区干净");$("gitList").replaceChildren(empty)
          }else{
            $("gitList").replaceChildren(...s.git.entries.map(e=>{
              const row=document.createElement("div");row.className="row"
              const badge=document.createElement("span");badge.className="badge"+(e.conflict?" u":"");badge.textContent=e.conflict?"U":e.index+e.working
              const name=document.createElement("button");name.className="path";name.textContent=e.path
              name.onclick=()=>showDiff(e.path,e.staged&&!e.unstaged)
              row.append(badge,name)
              if(s.writable&&!e.conflict){
                if(e.staged){const u=document.createElement("button");u.className="secondary mini";u.textContent=t("取消");u.onclick=()=>run({action:"gitUnstage",path:e.path});row.append(u)}
                if(e.unstaged||e.untracked){const st=document.createElement("button");st.className="secondary mini";st.textContent=t("暂存");st.onclick=()=>run({action:"gitStage",path:e.path});row.append(st)}
              }
              return row
            }))
          }
        }
      }
      $("filesSection").hidden=!s.filesAllowed
      if(s.filesAllowed&&Array.isArray(s.filePaths)){
        const f=s.changedFile
        if(f&&f.path===activeFile){
          if($("fileText").value===activeFileOrig||$("fileText").value===f.content){
            activeFileSHA=f.sha256;activeFileOrig=f.content;$("fileText").value=f.content
            changedSHA=""
          }else changedSHA=f.sha256===activeFileSHA?"":f.sha256
          $("fileChanged").hidden=!changedSHA
        }
        allFiles=s.filePaths;renderFiles();updateDirty()
      }
      const ids=JSON.stringify([canWrite,s.workflows,s.reviews.map(r=>r.id)])
      if(reviews===ids)return
      reviews=ids;$("reviews").replaceChildren()
      if(s.workflows){
        $("reviews").append(...s.workflows.map(card))
        if(!s.workflows.some(w=>w.decision)){const e=document.createElement("p");e.textContent=t("现在没有要你决定的事。");$("reviews").prepend(e)}
        const keep=new Set(s.workflows.map(cardKey));for(const k of cards.keys())if(!keep.has(k))cards.delete(k)
      }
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
      if(op&&disconnected){statusText("没有确认，请核对后重试");return}
      busy=true
      try{
        let reply=null
        if(op&&!uncertain){
          uncertain={sequence:seq+1,field,text:op.text}
          reply=await request({...op,sequence:seq+1})
          if(op.action==="fileSave"&&reply.sha256&&activeFile===op.path){changedSHA="";$("fileChanged").hidden=true;activeFileSHA=reply.sha256;activeFileOrig=op.text;updateDirty();statusText("已保存")}
          if(op.action==="gitCommit"&&reply.commit){$("commitMsg").value="";$("gitDiff").hidden=true;statusText("已提交")}
        }
        const following=activeFile, grant=token
        const state=await request({action:"sync",path:following,expectedSHA256:changedSHA||activeFileSHA})
        if(grant!==token)return
        if(following!==activeFile)delete state.changedFile
        render(state)
        if(uncertain){
          const {sequence,field,text}=uncertain
          uncertain=null
          if(state.sequence<sequence)statusText("没有确认，请核对后重试")
          else if(field&&field!=="fileText"&&$(field).value===text)$(field).value=""
        }
      }catch(e){
        if(!token)return
        if(e.refused){
          uncertain=null
          if(op&&op.action==="fileSave")alert(t("保存未完成（可能已被外部修改），已保留草稿"))
          else alert(t(e.message))
        }
        if(!e.refused){disconnected=true;$("network").hidden=false}
        statusText("正在重新连接")
      }finally{busy=false}
    }
    async function pair(){
      try{const r=await request({action:"pair",name:$("device").value,code:$("code").value})
        token=r.token;store.set(token);$("code").value="";run()
      }catch(e){statusText("连接不上，请检查配对码")}
    }
    $("pair").onclick=pair
    $("leave").onclick=async()=>{try{await request({action:"leave"})}catch(e){}finally{clear()}}
    $("copyTopic").onclick=async()=>{
      try{await navigator.clipboard.writeText($("topic").textContent);$("copyTopic").textContent=t("已复制")}
      catch{getSelection().selectAllChildren($("topic"))}
    }
    $("noticesDone").onclick=async()=>{const s=$("topic").textContent;try{localStorage.setItem("notices",s.startsWith("https")?s:"https://ntfy.sh/"+s)}catch{};$("notices").hidden=true}
    $("createTree").onclick=()=>{
      const text=$("taskGoal").value
      if(text.trim()&&confirm(t("创建工作区并申请执行")+"?"))run({action:"newWorkspace",text},"taskGoal")
    }
    $("stopTurn").onclick=()=>{if(turn&&confirm(t("停止当前任务？")))run({action:"stopTurn",turn})}
    $("send").onclick=()=>run({action:turn?"queue":"send",turn,text:$("prompt").value},"prompt")
    $("interrupt").onclick=()=>run({action:"interrupt"})
    $("write").onclick=()=>{if(confirm(t("在共享的终端里执行这行命令？")))run({action:"write",text:$("line").value},"line")}
    $("fileFilter").oninput=renderFiles
    $("fileText").oninput=updateDirty
    $("fileReload").onclick=()=>{if(activeFile)openFile(activeFile)}
    $("fileSave").onclick=()=>{if(activeFile&&activeFileEditable)run({action:"fileSave",path:activeFile,text:$("fileText").value,expectedSHA256:activeFileSHA},"fileText")}
    $("commitBtn").onclick=()=>{if($("commitMsg").value.trim()&&confirm(t("提交已暂存的文件？")))run({action:"gitCommit",message:$("commitMsg").value},"commitMsg")}
    // The code follows the # sign, so it is never sent to a server as part of the address.
    function scanned(){
      const code=location.hash.slice(1);if(!/^\d{10}$/.test(code))return false
      history.replaceState(null,"",location.pathname);token=null;$("code").value=code;pair();return true
    }
    addEventListener("hashchange",scanned)
    addEventListener("offline",()=>{if(token){disconnected=true;$("network").hidden=false}})
    addEventListener("online",()=>run())
    document.addEventListener("visibilitychange",()=>{if(!document.hidden)run()})
    setInterval(()=>{if(!document.hidden)run()},2000);if(!scanned())run()
    </script></html>
    """#
}
