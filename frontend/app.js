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
  $('#ctrlMsg').textContent = r.ok ? 'Aplicado.' : (out.detail || 'Error');
}

document.querySelectorAll('[data-ctrl]').forEach((b) => b.addEventListener('click', () => sendControl({ action: b.dataset.ctrl })));
document.querySelectorAll('.btn-mode').forEach((b) => b.addEventListener('click', () => sendControl({ action: 'set_mode', mode: b.dataset.mode })));
$('#urlForm').addEventListener('submit', (e) => {
  e.preventDefault();
  sendControl({ action: 'set_url', url: $('#webUrlInput').value.trim(), title: $('#webTitleInput').value.trim(), embed_mode: probedEmbedMode, add_to_schedule: $('#webAddToSchedule').checked });
});
$('#btnResetQr').addEventListener('click', () => apiFetch('/api/pairing/reset', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ source: 'web' }) }));

$('#uploadInput').addEventListener('change', async (e) => {
  const file = e.target.files?.[0];
  if (!file) return;
  const fd = new FormData();
  fd.append('file', file);
  $('#uploadMsg').textContent = 'Subiendo y calculando SHA-256…';
  const r = await apiFetch('/api/media/upload', { method: 'POST', body: fd });
  const out = await r.json();
  $('#uploadMsg').textContent = r.ok ? 'Subido: ' + out.asset.title + ' (SHA-256 verificado).' : (out.detail || 'Error al subir');
});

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

document.querySelectorAll('[data-use-widget]').forEach((b) => b.addEventListener('click', () => {
  sendControl({ action: 'set_url', url: b.dataset.useWidget, title: b.dataset.widgetTitle, add_to_schedule: true });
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
refreshAll(); scanWifi(); loadLogs();
