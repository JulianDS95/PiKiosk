const $ = (s) => document.querySelector(s);
let authToken = sessionStorage.getItem('pikiosk_token') || '';
let currentBundle = { assets: [], schedules: [] };
let wifiNets = [];
let selectedSsid = '';
let showInlinePass = false;
let probedEmbedMode = 'iframe';

function authHeaders(extra = {}) {
  return authToken ? { ...extra, Authorization: 'Bearer ' + authToken } : extra;
}

async function apiFetch(url, opts = {}) {
  const res = await fetch(url, { ...opts, headers: authHeaders(opts.headers || {}) });
  if (res.status === 401) {
    $('#authBar').style.display = 'block';
    $('#btnLogout').style.display = 'none';
    $('#authMsg').textContent = 'Inicia sesión con la contraseña de tu Raspberry Pi para aplicar cambios.';
  }
  return res;
}

document.querySelectorAll('.tabs button').forEach((btn) => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tabs button').forEach((b) => b.classList.remove('active'));
    document.querySelectorAll('.panel').forEach((p) => p.classList.remove('active'));
    btn.classList.add('active');
    $('#tab-' + btn.dataset.tab).classList.add('active');
  });
});

document.addEventListener('click', (e) => {
  const t = e.target.closest('[data-toggle-pass]');
  if (!t) return;
  const inp = document.getElementById(t.dataset.togglePass);
  if (!inp) return;
  inp.type = inp.type === 'password' ? 'text' : 'password';
  t.textContent = inp.type === 'password' ? 'Ver' : 'Ocultar';
});

$('#loginForm').addEventListener('submit', async (e) => {
  e.preventDefault();
  const res = await fetch('/api/auth/login', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: $('#loginUser').value.trim(), password: $('#loginPass').value }),
  });
  const data = await res.json();
  if (!res.ok) {
    $('#authMsg').textContent = data.detail || 'Contraseña incorrecta.';
    return;
  }
  authToken = data.token;
  sessionStorage.setItem('pikiosk_token', authToken);
  $('#loginPass').value = '';
  $('#authBar').style.display = 'none';
  $('#btnLogout').style.display = 'inline-block';
});

$('#btnLogout').addEventListener('click', () => {
  authToken = '';
  sessionStorage.removeItem('pikiosk_token');
  $('#authBar').style.display = 'block';
  $('#btnLogout').style.display = 'none';
});

async function refreshAll() {
  try {
    const [stRes, hRes] = await Promise.all([fetch('/api/status'), fetch('/api/system/health')]);
    const st = await stRes.json();
    const h = await hRes.json();
    $('#connLabel').textContent = st.wifi?.online ? 'En línea' : 'Offline / AP';
    $('#healthBox').textContent =
      'CPU: ' + (h.cpu_temp_c ?? '—') + ' °C · RAM libre: ' + h.ram_available_mb + '/' + h.ram_total_mb +
      ' MB · SD libre: ' + h.disk_free_mb + ' MB · Throttle: ' + h.throttled;
    if (authToken) {
      $('#authBar').style.display = 'none';
      $('#btnLogout').style.display = 'inline-block';
    }
  } catch {
    $('#connLabel').textContent = 'Sin API';
  }
}

function renderWifi() {
  $('#wifiList').innerHTML = (wifiNets || []).map((n) => {
    const s = n.ssid.replace(/"/g, '&quot;');
    const isSel = selectedSsid === n.ssid;
    return '<div class="wifi-card' + (isSel ? ' selected' : '') + '">' +
      '<button type="button" class="wifi-row" data-ssid="' + s + '"><span><strong>' + n.ssid + '</strong><br><span class="muted small">' + n.security + '</span></span><span class="muted small">' + n.signal + '%</span></button>' +
      (isSel ? '<form class="wifi-inline" data-conn="' + s + '">' +
        (n.security !== 'OPEN'
          ? '<div class="pass-wrap"><input type="' + (showInlinePass ? 'text' : 'password') + '" class="inline-pass" placeholder="Contraseña de ' + s + '" /><button type="button" class="btn-eye" id="btnEye">' + (showInlinePass ? 'Ocultar' : 'Ver') + '</button></div>'
          : '<span class="muted small">Red abierta</span>') +
        '<button type="submit" class="btn-primary">Conectar con rollback</button></form>' : '') +
      '</div>';
  }).join('') || '<p class="muted small">Sin redes detectadas.</p>';

  document.querySelectorAll('[data-ssid]').forEach((b) => b.addEventListener('click', () => {
    selectedSsid = selectedSsid === b.dataset.ssid ? '' : b.dataset.ssid;
    showInlinePass = false;
    renderWifi();
  }));
  const eye = $('#btnEye');
  if (eye) eye.addEventListener('click', () => {
    showInlinePass = !showInlinePass;
    const inp = document.querySelector('.inline-pass');
    if (inp) inp.type = showInlinePass ? 'text' : 'password';
    eye.textContent = showInlinePass ? 'Ocultar' : 'Ver';
  });
  document.querySelectorAll('[data-conn]').forEach((f) => f.addEventListener('submit', async (e) => {
    e.preventDefault();
    const pass = f.querySelector('.inline-pass')?.value || '';
    const r = await apiFetch('/api/wifi/connect', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ ssid: f.dataset.conn, password: pass }),
    });
    const out = await r.json();
    $('#wifiMsg').textContent = out.ok ? 'Conectado a ' + out.ssid : (out.detail || 'Falló. Rollback aplicado.');
  }));
}

async function scanWifi() {
  const res = await fetch('/api/wifi/scan');
  wifiNets = await res.json();
  renderWifi();
}

$('#btnProbeUrl').addEventListener('click', async () => {
  const url = $('#webUrlInput').value.trim();
  if (!url) return;
  const r = await apiFetch('/api/url/probe', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ url }),
  });
  const out = await r.json();
  probedEmbedMode = out.embed_mode || 'iframe';
  $('#probeResult').textContent = out.reason || out.detail || '';
});

async function sendControl(payload) {
  const r = await apiFetch('/api/player/control', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(payload),
  });
  const out = await r.json();
  if (!r.ok) {
    $('#ctrlMsg').textContent = out.detail || 'Error al aplicar el control.';
    return;
  }
  if (payload.action === 'set_url') {
    const em = out.state?.manual_embed_mode || 'iframe';
    $('#ctrlMsg').textContent = em === 'chromium_native'
      ? 'Abriendo página web en navegador nativo (sin bloqueos iframe)…'
      : 'Página web cargada en pantalla kiosco.';
    if (out.probe?.reason) $('#probeResult').textContent = out.probe.reason;
  } else {
    $('#ctrlMsg').textContent = 'Aplicado.';
  }
}

document.querySelectorAll('[data-ctrl]').forEach((b) => b.addEventListener('click', () => sendControl({ action: b.dataset.ctrl })));
document.querySelectorAll('.btn-mode').forEach((b) => b.addEventListener('click', () => sendControl({ action: 'set_mode', mode: b.dataset.mode })));
$('#urlForm').addEventListener('submit', (e) => {
  e.preventDefault();
  let url = $('#webUrlInput').value.trim();
  if (url && !/^https?:///i.test(url) && !url.startsWith('/widgets/')) url = 'https://' + url;
  sendControl({ action: 'set_url', url, title: $('#webTitleInput').value.trim(), embed_mode: probedEmbedMode || 'auto', add_to_schedule: $('#webAddToSchedule').checked });
});
$('#btnResetQr').addEventListener('click', () => apiFetch('/api/pairing/reset', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ source: 'web' }) }));

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

async function loadNowPlaying() {
  try {
    const d = await (await fetch('/api/player/current')).json();
    const c = d.control || {};
    const titleEl = $('#nowPlayingTitle');
    const badgeEl = $('#playerBadge');
    if (d.pairing_required) {
      titleEl.textContent = 'Pantalla QR + IP (' + (d.pairing?.ip || '—') + ')';
      badgeEl.textContent = 'Esperando contenido';
    } else if (d.item) {
      titleEl.textContent = d.item.title || d.item.play_url;
      badgeEl.textContent = (c.paused ? 'Pausado' : 'En loop') + (d.playlist_length > 1 ? ' · ' + (d.index + 1) + '/' + d.playlist_length : '');
    } else {
      titleEl.textContent = 'Sin contenido activo';
      badgeEl.textContent = '—';
    }
    const pp = $('#btnPlayPause');
    if (pp) {
      pp.textContent = c.paused ? 'Reanudar' : 'Pausar';
      pp.dataset.ctrl = c.paused ? 'play' : 'pause';
    }
    const bm = $('#btnMute');
    if (bm) {
      bm.textContent = c.muted === false ? 'Silenciar' : 'Audio';
      bm.dataset.ctrl = c.muted === false ? 'mute' : 'unmute';
    }
    document.querySelectorAll('.btn-mode').forEach((b) => {
      b.classList.toggle('active', b.dataset.mode === (d.pairing_required ? 'pairing' : c.mode));
    });
  } catch {}
}

function typeLabel(t) {
  return { image: 'Imagen', video: 'Video', html_pack: 'Pack HTML', audio: 'Audio', web: 'Web', widget: 'Widget' }[t] || t;
}

function renderAssets() {
  const assets = currentBundle.assets || [];
  const emptyHtml = '<div class="card"><p class="muted small" style="margin:0;">Todavía no hay archivos cargados. Sube una imagen o video arriba y empezará a reproducirse automáticamente en loop.</p></div>';
  const listHtml = assets.map((a, idx) =>
    '<div class="asset-card">' +
      '<div class="asset-head">' +
        '<div class="asset-meta"><span class="type-tag">' + esc(typeLabel(a.type)) + '</span><div class="asset-title">' + esc(a.title) + '</div></div>' +
        '<button type="button" class="btn-primary small" data-play-asset="' + esc(a.id) + '">Reproducir</button>' +
      '</div>' +
      '<div class="asset-actions">' +
        '<label class="inline-check small">Duración (s) <input type="number" min="3" max="3600" class="dur-input" data-dur-idx="' + idx + '" value="' + (a.duration_sec || 12) + '" /></label>' +
        '<button type="button" class="btn-secondary small" data-move-up="' + idx + '"' + (idx === 0 ? ' disabled' : '') + '>Subir</button>' +
        '<button type="button" class="btn-secondary small" data-move-dn="' + idx + '"' + (idx === assets.length - 1 ? ' disabled' : '') + '>Bajar</button>' +
        '<button type="button" class="btn-danger small" data-del-asset="' + esc(a.id) + '">Eliminar</button>' +
      '</div>' +
    '</div>'
  ).join('') || emptyHtml;

  const ctrlHtml = assets.map((a) =>
    '<div class="row-between" style="padding:8px 0;border-bottom:1px solid #e2e6ec;">' +
      '<div style="min-width:0;"><span class="type-tag">' + esc(typeLabel(a.type)) + '</span> <strong class="small">' + esc(a.title) + '</strong></div>' +
      '<button type="button" class="btn-primary small" data-play-asset="' + esc(a.id) + '">Reproducir</button>' +
    '</div>'
  ).join('') || '<p class="muted small" style="margin:0;">Sin archivos subidos aún. Ve a la pestaña Agenda para subir imágenes o videos.</p>';

  const al = $('#assetList');
  const cl = $('#ctrlAssetList');
  if (al) al.innerHTML = listHtml;
  if (cl) cl.innerHTML = ctrlHtml;

  document.querySelectorAll('[data-play-asset]').forEach((b) => b.addEventListener('click', async () => {
    await sendControl({ action: 'play_asset', asset_id: b.dataset.playAsset });
    loadNowPlaying();
  }));
  document.querySelectorAll('[data-dur-idx]').forEach((inp) => inp.addEventListener('change', () => {
    const i = Number(inp.dataset.durIdx);
    if (currentBundle.assets[i]) currentBundle.assets[i].duration_sec = Math.max(3, Number(inp.value) || 12);
  }));
  document.querySelectorAll('[data-move-up]').forEach((b) => b.addEventListener('click', () => {
    const i = Number(b.dataset.moveUp);
    if (i > 0) {
      const arr = currentBundle.assets;
      [arr[i - 1], arr[i]] = [arr[i], arr[i - 1]];
      syncBaseRuleOrder();
      renderAssets();
    }
  }));
  document.querySelectorAll('[data-move-dn]').forEach((b) => b.addEventListener('click', () => {
    const i = Number(b.dataset.moveDn);
    const arr = currentBundle.assets;
    if (i < arr.length - 1) {
      [arr[i], arr[i + 1]] = [arr[i + 1], arr[i]];
      syncBaseRuleOrder();
      renderAssets();
    }
  }));
  document.querySelectorAll('[data-del-asset]').forEach((b) => b.addEventListener('click', async () => {
    if (!confirm('¿Eliminar este archivo de la Raspberry Pi?')) return;
    const r = await apiFetch('/api/media/' + encodeURIComponent(b.dataset.delAsset), { method: 'DELETE' });
    if (r.ok) {
      $('#schMsg').textContent = 'Archivo eliminado.';
      await loadSchedule();
      loadNowPlaying();
    }
  }));
}

function syncBaseRuleOrder() {
  const ids = (currentBundle.assets || []).map((a) => a.id);
  if (!currentBundle.schedules || !currentBundle.schedules.length) {
    currentBundle.schedules = [{
      id: 'sch-base', name: 'Agenda Base', priority: 'base',
      days: [0, 1, 2, 3, 4, 5, 6], start_time: '00:00', end_time: '23:59',
      start_date: '2026-01-01', end_date: '2035-12-31', enabled: true, asset_ids: ids,
    }];
  } else {
    currentBundle.schedules[0].asset_ids = ids;
  }
}

async function loadSchedule() {
  try {
    currentBundle = await (await fetch('/api/schedule')).json();
    if (!Array.isArray(currentBundle.assets)) currentBundle.assets = [];
    if (!Array.isArray(currentBundle.schedules)) currentBundle.schedules = [];
    renderAssets();
  } catch {}
}

async function uploadFiles(fileList) {
  const files = Array.from(fileList || []);
  if (!files.length) return;
  let okCount = 0;
  for (const file of files) {
    const fd = new FormData();
    fd.append('file', file);
    $('#uploadMsg').textContent = 'Subiendo ' + file.name + ' y calculando SHA-256…';
    const r = await apiFetch('/api/media/upload', { method: 'POST', body: fd });
    const out = await r.json();
    if (r.ok) {
      okCount++;
      $('#uploadMsg').textContent = 'Listo: ' + out.asset.title + (out.auto_started ? ' (reproducción en loop iniciada).' : ' (agregado al loop).');
    } else {
      $('#uploadMsg').textContent = out.detail || ('Error al subir ' + file.name);
      break;
    }
  }
  if (okCount > 0) {
    await loadSchedule();
    loadNowPlaying();
  }
}

$('#uploadInput').addEventListener('change', (e) => {
  uploadFiles(e.target.files);
  e.target.value = '';
});
const dz = $('#dropZone');
if (dz) {
  dz.addEventListener('dragover', (e) => { e.preventDefault(); dz.classList.add('drag'); });
  dz.addEventListener('dragleave', () => dz.classList.remove('drag'));
  dz.addEventListener('drop', (e) => {
    e.preventDefault();
    dz.classList.remove('drag');
    uploadFiles(e.dataTransfer?.files);
  });
}

$('#btnSaveSchedule').addEventListener('click', async () => {
  syncBaseRuleOrder();
  const r = await apiFetch('/api/schedule', {
    method: 'PUT', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(currentBundle),
  });
  $('#schMsg').textContent = r.ok ? 'Orden y duraciones guardados.' : 'Inicia sesión para guardar.';
  if (r.ok) loadNowPlaying();
});

const playAllLoop = async () => {
  await sendControl({ action: 'set_mode', mode: 'schedule' });
  loadNowPlaying();
};
if ($('#btnPlayAllLoop')) $('#btnPlayAllLoop').addEventListener('click', playAllLoop);
if ($('#btnPlayAllCtrl')) $('#btnPlayAllCtrl').addEventListener('click', playAllLoop);

$('#btnScreenshot').addEventListener('click', async () => {
  const r = await apiFetch('/api/screen/screenshot');
  if (!r.ok) {
    $('#screenMsg').textContent = 'No disponible (requiere sesión y grim/scrot).';
    return;
  }
  const blob = await r.blob();
  $('#screenImg').src = URL.createObjectURL(blob);
  $('#screenImg').style.display = 'block';
  $('#screenMsg').textContent = 'Captura actualizada.';
});

$('#displayForm').addEventListener('submit', async (e) => {
  e.preventDefault();
  const r = await apiFetch('/api/system/display', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      rotation: Number($('#dispRot').value), scale: Number($('#dispScale').value),
      cec_enabled: true, display_on_time: $('#dispOn').value, display_off_time: $('#dispOff').value,
      weekly_reboot_day: Number($('#rebootDay').value), weekly_reboot_time: $('#rebootTime').value,
    }),
  });
  $('#sysMsg').textContent = r.ok ? 'Ajustes de pantalla y reinicio guardados.' : 'Inicia sesión para guardar.';
});
$('#btnCecOn').addEventListener('click', () => apiFetch('/api/system/display', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ power_action: 'on' }) }));
$('#btnCecOff').addEventListener('click', () => apiFetch('/api/system/display', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ power_action: 'off' }) }));
$('#btnOta').addEventListener('click', async () => {
  const r = await apiFetch('/api/fleet/ota', { method: 'POST' });
  $('#sysMsg').textContent = JSON.stringify(await r.json());
});
$('#btnRebootPi').addEventListener('click', () => {
  if (confirm('¿Reiniciar la Raspberry Pi ahora?')) apiFetch('/api/system/reboot', { method: 'POST' });
});
$('#btnExportFleet').addEventListener('click', async () => {
  const r = await apiFetch('/api/fleet/export');
  if (!r.ok) return;
  const blob = new Blob([await r.text()], { type: 'application/json' });
  const a = document.createElement('a'); a.href = URL.createObjectURL(blob); a.download = 'pikiosk-config.json'; a.click();
});

document.querySelectorAll('[data-use-widget]').forEach((b) => b.addEventListener('click', async () => {
  await sendControl({ action: 'set_url', url: b.dataset.useWidget, title: b.dataset.widgetTitle, add_to_schedule: true });
  await loadSchedule();
  loadNowPlaying();
}));

$('#widgetForm').addEventListener('submit', async (e) => {
  e.preventDefault();
  const r = await apiFetch('/api/widgets', {
    method: 'PUT', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ notice_title: $('#wNoticeTitle').value, notice_body: $('#wNoticeBody').value, notice_bg: $('#wNoticeBg').value, menu_title: 'Menú y tarifas', menu_items: [] }),
  });
  $('#widgetMsg').textContent = r.ok ? 'Widgets actualizados.' : 'Requiere sesión.';
});

async function loadLogs() {
  const d = await (await fetch('/api/logs?limit=60')).json();
  $('#logsBox').textContent = (d.entries || []).map((e) => e.timestamp + ' [' + e.level + '] ' + e.component + ': ' + e.message).join('\n');
}

$('#btnScan').addEventListener('click', scanWifi);
$('#btnRefreshLogs').addEventListener('click', loadLogs);
refreshAll(); scanWifi(); loadSchedule(); loadNowPlaying(); loadLogs();
setInterval(loadNowPlaying, 3000);
