# -*- coding: utf-8 -*-
"""
中国移动账号会话 · 本地 Web 控制台（跑在电脑上，浏览器打开，后台经 SSH 操作越狱 iPhone）
启动: python console_server.py  然后访问 http://127.0.0.1:8765
不向手机安装任何 APP；备份存在手机本机 /var/mobile/CMCC_Switch。
"""
import json, time, html
from http.server import BaseHTTPRequestHandler, HTTPServer
import cmcc_switch as m

HOST = "127.0.0.1"
PORT = 8765

PAGE = r"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>中国移动 账号会话控制台</title>
<style>
  :root{--bg:#0f1419;--card:#1a222b;--line:#2a3540;--txt:#e6edf3;--sub:#8b98a5;
        --blue:#388bfd;--green:#3fb950;--red:#f85149;--amber:#d29922;}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--txt);font:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"PingFang SC","Microsoft YaHei",sans-serif}
  .wrap{max-width:960px;margin:0 auto;padding:24px 18px 60px}
  header{display:flex;align-items:baseline;justify-content:space-between;gap:12px;flex-wrap:wrap;margin-bottom:18px}
  h1{font-size:20px;margin:0}
  .sub{color:var(--sub);font-size:13px}
  .cards{display:grid;grid-template-columns:repeat(3,1fr);gap:12px;margin-bottom:18px}
  .card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:14px 16px}
  .card .k{color:var(--sub);font-size:12px;margin-bottom:6px}
  .card .v{font-size:18px;font-weight:600}
  .badge{display:inline-block;padding:2px 10px;border-radius:999px;font-size:12px}
  .on{background:rgba(63,185,80,.15);color:var(--green)}
  .off{background:rgba(139,152,165,.15);color:var(--sub)}
  .toolbar{display:flex;gap:10px;flex-wrap:wrap;margin-bottom:14px}
  button{border:1px solid var(--line);background:#222d38;color:var(--txt);border-radius:10px;padding:9px 14px;font-size:14px;cursor:pointer}
  button:hover{border-color:var(--blue)}
  button.primary{background:var(--blue);border-color:var(--blue);color:#fff}
  button.danger{color:var(--red)}
  table{width:100%;border-collapse:collapse;background:var(--card);border:1px solid var(--line);border-radius:12px;overflow:hidden}
  th,td{padding:11px 14px;text-align:left;font-size:13px;border-bottom:1px solid var(--line)}
  th{color:var(--sub);font-weight:500}
  tr:last-child td{border-bottom:none}
  tr.active td{background:rgba(56,139,253,.08)}
  .ops{display:flex;gap:8px}
  .msg{margin-top:14px;font-size:13px;min-height:18px}
  .msg.ok{color:var(--green)} .msg.err{color:var(--red)}
  .muted{color:var(--sub)}
  @media(max-width:680px){.cards{grid-template-columns:1fr}}
</style>
</head>
<body>
<div class="wrap">
  <header>
    <div><h1>中国移动 · 账号会话控制台</h1><div class="sub">仅作用于 cn.10086.app ｜ 备份存手机本机 ｜ 不走全局改机</div></div>
    <button id="btn-refresh" onclick="load()">刷新</button>
  </header>

  <div class="cards">
    <div class="card"><div class="k">当前登录态</div><div class="v"><span id="state" class="badge off">—</span></div></div>
    <div class="card"><div class="k">当前手机号</div><div class="v" id="phone">—</div></div>
    <div class="card"><div class="k">备份数量</div><div class="v" id="count">0</div></div>
  </div>

  <div class="toolbar">
    <button class="primary" onclick="act('backup')">＋ 立即备份（时间戳命名）</button>
    <button onclick="act('reset')">还原新环境（退出当前号）</button>
  </div>

  <table>
    <thead><tr><th>备份名称</th><th>手机号</th><th>大小</th><th>备份时间</th><th>操作</th></tr></thead>
    <tbody id="rows"><tr><td colspan="5" class="muted">加载中…</td></tr></tbody>
  </table>

  <div id="msg" class="msg"></div>
</div>

<script>
let state={current:null,profiles:[]};
function fmtSize(b){ if(!b)return "-"; const k=b/1024; return k>=1024?(k/1024).toFixed(1)+"M":k.toFixed(1)+"K"; }
function setMsg(t,ok){ const el=document.getElementById("msg"); el.textContent=t; el.className="msg "+(ok?"ok":"err"); }

async function load(){
  try{
    const r=await fetch("/api/status"); const d=await r.json();
    state=d; render();
  }catch(e){ setMsg("连接手机失败："+e, false); }
}
function render(){
  const c=state.current||{};
  const on=!!c.logged_in;
  const st=document.getElementById("state");
  st.textContent=on?"已登录":"未登录"; st.className="badge "+(on?"on":"off");
  document.getElementById("phone").textContent=c.phone||"未知";
  document.getElementById("count").textContent=state.profiles.length;
  const tb=document.getElementById("rows"); tb.innerHTML="";
  if(!state.profiles.length){ tb.innerHTML='<tr><td colspan="5" class="muted">暂无备份，点“立即备份”保存当前账号</td></tr>'; return; }
  state.profiles.forEach(p=>{
    const active=p.phone && c.phone===p.phone;
    const tr=document.createElement("tr"); if(active)tr.className="active";
    tr.innerHTML=`<td>${escapeHtml(p.name)}${active?' <span class="muted">（在用）</span>':""}</td>
      <td>${escapeHtml(p.phone||"未知")}</td><td>${fmtSize(p.size)}</td><td>${escapeHtml(p.created||"")}</td>
      <td class="ops"><button onclick="act('restore','${escapeHtml(p.name)}')">还原</button>
      <button class="danger" onclick="act('delete','${escapeHtml(p.name)}')">删除</button></td>`;
    tb.appendChild(tr);
  });
}
function escapeHtml(s){return String(s??"").replace(/[&<>"']/g,x=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[x]))}

async function act(action,name){
  const label={backup:"备份",restore:"还原",delete:"删除",reset:"清空"}[action];
  if(action==="delete" && !confirm(`确认删除备份 ${name} ？`)) return;
  if(action==="reset" && !confirm("将清空当前 APP 会话回到未登录状态，确认？")) return;
  setMsg("正在"+label+"…", true);
  try{
    const r=await fetch("/api/"+action,{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({name})});
    const d=await r.json();
    if(!r.ok || d.error){ setMsg(label+"失败："+(d.error||r.status), false); return; }
    setMsg(label+"完成", true);
    await load();
  }catch(e){ setMsg(label+"失败："+e, false); }
}
load();
</script>
</body>
</html>"""


def get_status():
    cli = m.connect()
    try:
        d = m.resolve_data_dir(cli)
        acc = m.read_active_account(cli, d)
        reg = m.load_registry(cli)
        return {"current": acc, "profiles": reg["profiles"]}
    finally:
        cli.close()


class Handler(BaseHTTPRequestHandler):
    def _send(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path in ("/", "/index.html"):
            body = PAGE.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/api/status":
            try:
                self._send(get_status())
            except Exception as e:
                self._send({"error": str(e)}, 500)
        else:
            self._send({"error": "not found"}, 404)

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            body = json.loads(raw.decode("utf-8") or "{}")
        except Exception:
            body = {}
        name = body.get("name")

        cli = m.connect()
        try:
            if self.path == "/api/backup":
                m.cmd_backup(cli, [])
            elif self.path == "/api/restore":
                if not name:
                    self._send({"error": "缺少备份名称"}, 400); return
                m.cmd_restore(cli, [name])
            elif self.path == "/api/delete":
                if not name:
                    self._send({"error": "缺少备份名称"}, 400); return
                m.cmd_delete(cli, [name])
            elif self.path == "/api/reset":
                m.cmd_reset(cli, [])
            else:
                self._send({"error": "not found"}, 404); return
            self._send(get_status())
        except Exception as e:
            self._send({"error": str(e)}, 500)
        finally:
            cli.close()


def main():
    srv = HTTPServer((HOST, PORT), Handler)
    print(f"控制台已启动: http://{HOST}:{PORT}")
    print("关闭按 Ctrl+C")
    srv.serve_forever()


if __name__ == "__main__":
    main()
