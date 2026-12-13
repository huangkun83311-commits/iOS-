// SwitchPad 前端：桥接、Tab、备份列表渲染、切换/备份/还原/删除

let backups = [];
let activeName = '';

/* ---------- 原生桥 ---------- */
let reqSeq = 0;
const pending = new Map();

function padCall(action, payload) {
  return new Promise((resolve, reject) => {
    const id = String(++reqSeq);
    pending.set(id, { resolve, reject });
    window.webkit.messageHandlers.pad.postMessage({ id, action, payload: payload || {} });
  });
}

window.__padReply = function (res) {
  const p = pending.get(res.id);
  if (!p) return;
  pending.delete(res.id);
  res.ok ? p.resolve(res.data) : p.reject(new Error(res.error || '操作失败'));
};

/* ---------- Toast ---------- */
let toastTimer;
function toast(msg) {
  const t = document.getElementById('toast');
  t.textContent = msg;
  t.classList.add('show');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove('show'), 1600);
}
function padToast(msg) { toast(msg); }

/* ---------- Tab ---------- */
function switchTab(pageId, btn) {
  document.querySelectorAll('.page').forEach(p => p.classList.remove('active'));
  document.getElementById(pageId).classList.add('active');
  document.querySelectorAll('.tab').forEach(t => t.classList.remove('active'));
  btn.classList.add('active');
}

/* ---------- 数据加载 ---------- */
async function refresh() {
  try {
    const data = await padCall('current', {});
    activeName = data.active || '';
    renderHome(data);
  } catch (e) { /* 占位数据 */ }
  await loadList();
}

async function loadList() {
  try {
    const data = await padCall('list', {});
    backups = data.backups || [];
    renderBackups();
  } catch (e) {
    toast('读取备份列表失败');
  }
}

function renderHome(data) {
  if (!data) return;
  if (data.account) document.getElementById('home-target-name').textContent = data.masked || data.account;
}

/* ---------- 备份列表 ---------- */
function filtered() {
  const kw = document.getElementById('search-input').value.trim();
  if (!kw) return backups;
  return backups.filter(b => b.name.indexOf(kw) >= 0);
}

function renderBackups() {
  const list = filtered();
  const box = document.getElementById('backup-list');
  const stat = document.getElementById('backup-stat');
  const activeIdx = list.findIndex(b => b.name === activeName);
  stat.textContent = `共 ${list.length} 条备份 · 当前第 ${activeIdx < 0 ? 0 : activeIdx + 1} 条`;

  if (!list.length) {
    box.innerHTML = '<div class="placeholder">暂无备份</div>';
    return;
  }

  box.innerHTML = '';
  list.forEach((b, i) => {
    const card = document.createElement('div');
    card.className = 'backup-card' + (b.name === activeName ? ' active' : '');

    const tag = document.createElement('span');
    tag.className = 'tag-strong';
    tag.textContent = '强';

    const check = document.createElement('span');
    check.className = 'check';
    check.textContent = b.name === activeName ? '✓' : '';

    const main = document.createElement('div');
    main.className = 'backup-main';
    const name = document.createElement('div');
    name.className = 'backup-name';
    name.textContent = b.name;
    const sub = document.createElement('div');
    sub.className = 'backup-sub';
    sub.textContent = b.masked || b.phone || '目标应用';
    main.appendChild(name);
    main.appendChild(sub);

    const acts = document.createElement('div');
    acts.className = 'backup-actions';
    const restore = document.createElement('button');
    restore.className = 'mini-btn mini-restore';
    restore.textContent = '还原';
    restore.onclick = () => doRestore(b.name);
    const del = document.createElement('button');
    del.className = 'mini-btn mini-delete';
    del.textContent = '删除';
    del.onclick = () => doDelete(b.name);
    acts.appendChild(restore);
    acts.appendChild(del);

    card.appendChild(tag);
    card.appendChild(check);
    card.appendChild(main);
    card.appendChild(acts);
    box.appendChild(card);
  });
}

/* ---------- 操作 ---------- */
function tsName() {
  const d = new Date();
  const p = n => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}-${p(d.getHours())}-${p(d.getMinutes())}-${p(d.getSeconds())}`;
}

async function doBackup() {
  const name = tsName();
  try {
    await padCall('backup', { name });
    toast('已备份 ' + name);
    await loadList();
  } catch (e) {
    toast(e.message || '备份失败');
  }
}

async function doRestore(name) {
  try {
    await padCall('restore', { name });
    activeName = name;
    renderBackups();
    toast('已还原 ' + name);
  } catch (e) {
    toast(e.message || '还原失败');
  }
}

async function doDelete(name) {
  if (!confirm('确定删除备份 ' + name + ' ？')) return;
  try {
    await padCall('delete', { name });
    if (activeName === name) activeName = '';
    await loadList();
    toast('已删除 ' + name);
  } catch (e) {
    toast(e.message || '删除失败');
  }
}

function moveActive(delta) {
  const list = filtered();
  if (!list.length) return;
  let idx = list.findIndex(b => b.name === activeName);
  idx = idx < 0 ? 0 : idx + delta;
  idx = Math.max(0, Math.min(list.length - 1, idx));
  doRestore(list[idx].name);
}
function prevBackup() { moveActive(-1); }
function nextBackup() { moveActive(1); }

/* ---------- 启动 ---------- */
refresh();
