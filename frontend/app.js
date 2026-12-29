const $ = (s) => document.querySelector(s);
let currentBundle = { assets: [], schedules: [] };
let wifiNets = [];
let selectedSsid = '';
let showInlinePass = false;
let probedEmbedMode = 'iframe';
let displayFormLoaded = false;
const ROT_LABELS = {
  0: '0° (Horizontal)',
  90: '90° (Vertical)',
  180: '180° (Invertida)',
  270: '270° (Vertical izq.)',
};

function syncDisplayUI(disp, forceForm = false) {
  if (!disp) return;
  const rot = Number(disp.rotation ?? 0);
  const label = ROT_LABELS[rot] || (rot + '°');
  if ($('#rotLabel')) $('#rotLabel').textContent = label;
  if ($('#rotSysBadge')) $('#rotSysBadge').textContent = label;
  document.querySelectorAll('[data-rot]').forEach((b) => {
    b.classList.toggle('active', Number(b.dataset.rot) === rot);
  });
  if (forceForm || !displayFormLoaded) {
    if ($('#dispRot')) $('#dispRot').value = String(rot);
    if ($('#dispRotMode')) $('#dispRotMode').value = disp.rotation_mode || 'auto';
    if ($('#dispScale') && disp.scale != null) $('#dispScale').value = String(disp.scale);
    if ($('#dispOn') && disp.display_on_time) $('#dispOn').value = disp.display_on_time;
    if ($('#dispOff') && disp.display_off_time) $('#dispOff').value = disp.display_off_time;
    if ($('#rebootDay') && disp.weekly_reboot_day != null) $('#rebootDay').value = String(disp.weekly_reboot_day);
    if ($('#rebootTime') && disp.weekly_reboot_time) $('#rebootTime').value = disp.weekly_reboot_time;
    displayFormLoaded = true;
  }
}

async function apiFetch(url, opts = {}) {
  return fetch(url, opts);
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

async function refreshAll() {
  try {
    const stRes = await fetch('/api/status');
    const st = await stRes.json();
    const w = st.wifi || {};
    $('#connLabel').textContent = w.online ? 'En línea' : (w.ssid ? 'Red local' : 'Offline / AP');
    const wBox = $('#wifiCurrentBox');
    if (wBox) {
      if (w.ssid) {
        const netState = w.online ? 'Con Internet' : 'Red local (sin Internet)';
        wBox.textContent = 'Conectada a: ' + w.ssid + ' · IP: ' + (w.ip || 'sin IP') + ' · ' + netState;
      } else if (w.ip) {
        const netState = w.online ? 'Con Internet' : 'Red local (sin Internet)';
        wBox.textContent = 'Red activa · IP: ' + w.ip + ' · ' + netState;
      } else {
        wBox.textContent = 'Sin red Wi-Fi activa' + (w.ap_mode ? ' (Modo punto de acceso de rescate)' : '');
      }
    }
    const ota = st.ota || {};
    const otaBox = $('#otaBox');
    if (otaBox) {
      if (ota.commit && ota.commit !== '—') {
        otaBox.textContent = 'Commit: ' + ota.commit + ' · ' + (ota.message || 'OK') + (ota.last_check ? ' · Última revisión: ' + ota.last_check : '');
      } else {
        otaBox.textContent = 'Auto-OTA activo (revisa GitHub cada 10 min).';
      }
    }
    const warn = $('#otaInstallWarn');
    if (warn) warn.style.display = ota.install_changed ? 'grid' : 'none';
    const hRes = await fetch('/api/system/health');
    const h = await hRes.json();
    $('#healthBox').textContent =
      'CPU: ' + (h.cpu_temp_c ?? '—') + ' °C · RAM libre: ' + h.ram_available_mb + '/' + h.ram_total_mb +
      ' MB · SD libre: ' + h.disk_free_mb + ' MB · Throttle: ' + h.throttled;
    syncDisplayUI(h.display, false);
  } catch {
    $('#connLabel').textContent = 'Sin API';
  }
}

async function connectToWifi(ssid, password, btn) {
  const cleanSsid = String(ssid || '').trim();
  if (!cleanSsid) {
    $('#wifiMsg').textContent = 'Escribe el nombre de la red (SSID).';
    return;
  }
  const origLabel = btn ? btn.textContent : '';
  if (btn) {
    btn.disabled = true;
    btn.textContent = 'Conectando…';
  }
  $('#wifiMsg').textContent = 'Conectando a ' + cleanSsid + '… (puede tardar hasta 30 s)';
  try {
    const r = await apiFetch('/api/wifi/connect', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ ssid: cleanSsid, password: password || '' }),
    });
    let out = {};
    try { out = await r.json(); } catch {}
    if (out.ok) {
      const hostHint = out.hostname_url || 'http://rpi-kiosk.local:8080';
      $('#wifiMsg').textContent = 'Conectado a ' + (out.ssid || cleanSsid) + (out.ip ? ' (IP: ' + out.ip + ')' : '') + ' · También accesible en ' + hostHint;
      selectedSsid = '';
      showInlinePass = false;
      if ($('#manualPass')) $('#manualPass').value = '';
    } else {
      const reason = out.error || out.detail || 'No se pudo conectar a la red.';
      const rb = out.restored ? ' · Rollback: ' + out.restored : '';
      $('#wifiMsg').textContent = reason + rb;
    }
  } catch {
    $('#wifiMsg').textContent = 'Sin respuesta al conectar. Si la Pi cambió de IP, prueba abrir http://rpi-kiosk.local:8080 o mira la IP en la pantalla.';
  } finally {
    if (btn) {
      btn.disabled = false;
      btn.textContent = origLabel || 'Conectar';
    }
  }
  await refreshAll();
  await scanWifi();
}

async function loadWifiCountry() {
  try {
    const r = await fetch('/api/wifi/country');
    if (!r.ok) return;
    const d = await r.json();
    const cc = String(d.country || '00').toUpperCase();
    if ($('#wifiCountryBadge')) $('#wifiCountryBadge').textContent = cc === '00' ? 'Sin definir' : cc;
    if ($('#wifiCountrySelect') && cc.length === 2 && cc !== '00') {
      const opt = $('#wifiCountrySelect').querySelector('option[value="' + cc + '"]');
      if (opt) $('#wifiCountrySelect').value = cc;
    }
  } catch {}
}

const wifiCountryForm = $('#wifiCountryForm');
if (wifiCountryForm) {
  wifiCountryForm.addEventListener('submit', async (e) => {
    e.preventDefault();
    const cc = $('#wifiCountrySelect')?.value || 'AR';
    if ($('#wifiCountryMsg')) $('#wifiCountryMsg').textContent = 'Aplicando país ' + cc + '…';
    try {
      const r = await apiFetch('/api/wifi/country', {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ country: cc }),
      });
      const out = await r.json();
      if (out.ok) {
        if ($('#wifiCountryBadge')) $('#wifiCountryBadge').textContent = out.country || cc;
        if ($('#wifiCountryMsg')) $('#wifiCountryMsg').textContent = 'País Wi-Fi aplicado: ' + (out.country || cc) + '. Reescaneando…';
        await scanWifi();
      } else {
        if ($('#wifiCountryMsg')) $('#wifiCountryMsg').textContent = out.error || 'No se pudo cambiar el país Wi-Fi.';
      }
    } catch {
      if ($('#wifiCountryMsg')) $('#wifiCountryMsg').textContent = 'Error al guardar país Wi-Fi.';
    }
  });
}

function renderWifi() {
  $('#wifiList').innerHTML = (wifiNets || []).map((n) => {
    const sAttr = esc(n.ssid);
    const sText = esc(n.ssid);
    const secText = esc(n.security || 'OPEN');
    const isSel = selectedSsid === n.ssid;
    return '<div class="wifi-card' + (isSel ? ' selected' : '') + '">' +
      '<button type="button" class="wifi-row" data-ssid="' + sAttr + '"><span><strong>' + sText + '</strong><br><span class="muted small">' + secText + '</span></span><span class="muted small">' + Number(n.signal || 0) + '%</span></button>' +
      (isSel ? '<form class="wifi-inline" data-conn="' + sAttr + '">' +
        (n.security !== 'OPEN'
          ? '<div class="pass-wrap"><input type="' + (showInlinePass ? 'text' : 'password') + '" class="inline-pass" placeholder="Contraseña de ' + sAttr + '" /><button type="button" class="btn-eye" id="btnEye">' + (showInlinePass ? 'Ocultar' : 'Ver') + '</button></div>'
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
    const btn = f.querySelector('button[type="submit"]');
    await connectToWifi(f.dataset.conn, pass, btn);
  }));
}

const wifiManualForm = $('#wifiManualForm');
if (wifiManualForm) {
  wifiManualForm.addEventListener('submit', async (e) => {
    e.preventDefault();
    const btn = wifiManualForm.querySelector('button[type="submit"]');
    await connectToWifi($('#manualSsid')?.value, $('#manualPass')?.value, btn);
  });
}

async function scanWifi() {
  try {
    const res = await fetch('/api/wifi/scan');
    if (!res.ok) throw new Error('scan_failed');
    const data = await res.json();
    wifiNets = Array.isArray(data) ? data : [];
    renderWifi();
  } catch {
    wifiNets = [];
    $('#wifiList').innerHTML = '<p class="muted small">No se pudieron escanear redes Wi-Fi en este momento.</p>';
  }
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
  const lower = url.toLowerCase();
  if (url && !lower.startsWith('http://') && !lower.startsWith('https://') && !url.startsWith('/widgets/')) {
    url = 'https://' + url;
  }
  sendControl({ action: 'set_url', url, title: $('#webTitleInput').value.trim(), embed_mode: probedEmbedMode || 'auto', add_to_schedule: $('#webAddToSchedule').checked });
});
if ($('#btnCacheUrl')) {
  $('#btnCacheUrl').addEventListener('click', async () => {
    let url = $('#webUrlInput').value.trim();
    const st = $('#webCacheStatus');
    if (!url) { if (st) st.textContent = 'Ingresá primero una URL.'; return; }
    const lower = url.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) url = 'https://' + url;
    if (st) st.textContent = 'Descargando copia offline en segundo plano...';
    try {
      const res = await apiFetch('/api/web-cache/refresh', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ url }),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.detail || 'No se pudo cachear');
      if (st) st.textContent = 'Guardando snapshot offline de ' + url + '...';
      setTimeout(loadNowPlaying, 3500);
    } catch (err) {
      if (st) st.textContent = err.message || 'Error al guardar copia offline';
    }
  });
}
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
      if (d.item.type === 'web') {
        badgeEl.textContent = d.item.offline_cached ? 'Link continuo · caché offline' : 'Link continuo';
        const st = $('#webCacheStatus');
        if (st) {
          const wc = d.item.web_cache;
          if (wc && wc.ok) {
            const mb = (Number(wc.bytes || 0) / 1048576).toFixed(1);
            st.textContent = (d.item.offline_cached ? 'Mostrando copia offline: ' : 'Caché offline lista: ') + (wc.files || 1) + ' archivos · ' + mb + ' MB';
          } else {
            st.textContent = 'Sin copia offline aún (se genera automáticamente con Internet).';
          }
        }
      } else {
        badgeEl.textContent = (c.paused ? 'Pausado' : 'En loop') + (d.playlist_length > 1 ? ' · ' + (d.index + 1) + '/' + d.playlist_length : '');
      }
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
        '<div class="asset-meta"><span class="type-tag">' + esc(typeLabel(a.type)) + '</span>' +
          (a.type === 'video' && a.optimized === 'done' ? '<span class="opt-tag">H.264 optimizado</span>' : '') +
          (a.type === 'image' && a.optimized === 'done' ? '<span class="opt-tag">Imagen optimizada</span>' : '') +
          ((a.type === 'video' || a.type === 'image') && a.optimized === 'pending' ? '<span class="opt-tag">Optimizando…</span>' : '') +
          '<div class="asset-title">' + esc(a.title) + '</div></div>' +
        '<button type="button" class="btn-primary small" data-play-asset="' + esc(a.id) + '">Reproducir</button>' +
      '</div>' +
      '<div class="asset-actions">' +
        (a.type === 'web'
          ? '<span class="muted small">Sin duración · reproduce el link continuo</span>'
          : '<label class="inline-check small">Duración (s) <input type="number" min="3" max="3600" class="dur-input" data-dur-idx="' + idx + '" value="' + (a.duration_sec || 12) + '" /></label>') +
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
  $('#schMsg').textContent = r.ok ? 'Orden y duraciones guardados.' : 'No se pudo guardar la agenda.';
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

function formatRotationSummary(d, rr) {
  const rot = Number(d?.rotation ?? 0);
  const base = 'Guardada: ' + (ROT_LABELS[rot] || (rot + '°'));
  const method = d?.hw_rotated
    ? ((rr?.output || d?.rotation_output || 'HDMI') + ' · ' + (rr?.method || d?.rotation_method || 'compositor'))
    : 'Rotación en reproductor (CSS/mpv)';
  const detail = rr?.detail || d?.rotation_detail || '';
  return base + ' · ' + method + (detail ? ' · ' + detail : '');
}

document.querySelectorAll('[data-rot]').forEach((b) => b.addEventListener('click', async () => {
  const rot = Number(b.dataset.rot);
  if ($('#rotMsg')) $('#rotMsg').textContent = 'Aplicando ' + rot + '° y guardando…';
  try {
    const r = await apiFetch('/api/system/display', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ rotation: rot }),
    });
    if (!r.ok) throw new Error('rot_failed');
    const out = await r.json();
    syncDisplayUI(out.display, true);
    if ($('#rotMsg')) $('#rotMsg').textContent = formatRotationSummary(out.display, out.rotate_result);
  } catch {
    if ($('#rotMsg')) $('#rotMsg').textContent = 'No se pudo cambiar la orientación.';
  }
}));

$('#rotationForm').addEventListener('submit', async (e) => {
  e.preventDefault();
  $('#rotSysMsg').textContent = 'Aplicando y guardando orientación…';
  try {
    const r = await apiFetch('/api/system/display', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        rotation: Number($('#dispRot').value),
        scale: Number($('#dispScale').value),
        rotation_mode: $('#dispRotMode')?.value || 'auto',
      }),
    });
    if (!r.ok) throw new Error('rot_failed');
    const out = await r.json();
    syncDisplayUI(out.display, true);
    $('#rotSysMsg').textContent = formatRotationSummary(out.display, out.rotate_result);
  } catch {
    $('#rotSysMsg').textContent = 'No se pudo guardar la orientación.';
  }
});

$('#cecForm').addEventListener('submit', async (e) => {
  e.preventDefault();
  const r = await apiFetch('/api/system/display', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      cec_enabled: true,
      display_on_time: $('#dispOn').value,
      display_off_time: $('#dispOff').value,
    }),
  });
  if (r.ok) {
    const out = await r.json();
    syncDisplayUI(out.display, true);
    $('#cecMsg').textContent = 'Horario de encendido/apagado guardado.';
  } else {
    $('#cecMsg').textContent = 'No se pudo guardar el horario CEC.';
  }
});
$('#btnCecOn').addEventListener('click', () => apiFetch('/api/system/display', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ power_action: 'on' }) }));
$('#btnCecOff').addEventListener('click', () => apiFetch('/api/system/display', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ power_action: 'off' }) }));

$('#rebootForm').addEventListener('submit', async (e) => {
  e.preventDefault();
  const r = await apiFetch('/api/system/display', {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      weekly_reboot_day: Number($('#rebootDay').value),
      weekly_reboot_time: $('#rebootTime').value,
    }),
  });
  if (r.ok) {
    const out = await r.json();
    syncDisplayUI(out.display, true);
    $('#rebootMsg').textContent = 'Reinicio programado guardado.';
  } else {
    $('#rebootMsg').textContent = 'No se pudo guardar el reinicio programado.';
  }
});
$('#btnOta').addEventListener('click', async () => {
  $('#sysMsg').textContent = 'Buscando cambios nuevos en GitHub…';
  try {
    const r = await apiFetch('/api/fleet/ota', { method: 'POST' });
    const out = await r.json();
    $('#sysMsg').textContent = out.message || (out.ok ? 'Actualización iniciada en segundo plano.' : 'No se pudo iniciar OTA.');
    setTimeout(refreshAll, 5000);
    setTimeout(refreshAll, 14000);
  } catch {
    $('#sysMsg').textContent = 'Reiniciando API por actualización… espera unos segundos.';
    setTimeout(refreshAll, 8000);
  }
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
  $('#widgetMsg').textContent = r.ok ? 'Widgets actualizados.' : 'No se pudieron guardar los widgets.';
});

async function loadLogs() {
  try {
    const d = await (await fetch('/api/logs?limit=60')).json();
    $('#logsBox').textContent = (d.entries || []).map((e) => e.timestamp + ' [' + e.level + '] ' + e.component + ': ' + e.message).join('\n');
  } catch {
    $('#logsBox').textContent = 'Sin logs disponibles aún.';
  }
}

async function runDiagnostics() {
  const box = $('#diagBox');
  if (!box) return;
  box.textContent = 'Recopilando diagnóstico real…';
  try {
    const r = await fetch('/api/system/diagnostics');
    if (!r.ok) throw new Error('diag_failed');
    const d = await r.json();
    const w = d.wifi || {};
    const disp = d.display || {};
    const ds = d.display_settings || {};
    const hw = d.hardware || {};
    const lines = [
      'Equipo: ' + (hw.model || 'Raspberry Pi') + ' (' + (hw.arch || '?') + ', ' + (d.ram_available_mb ?? '?') + '/' + (d.ram_total_mb ?? '?') + ' MB RAM libre)',
      'Temperatura: ' + (d.cpu_temp_c ?? '—') + ' °C · Throttle: ' + (d.throttled || 'N/A') + ' · SD libre: ' + (d.disk_free_mb ?? '?') + ' MB',
      'Portal mDNS: http://' + (d.hostname || 'rpi-kiosk') + '.local:' + (d.http_port || 8080),
      '--- PANTALLA ---',
      'Servidor: ' + (disp.display_server || '?') + ' · Salida: ' + (disp.output || '—'),
      'Transform Wayland: ' + (disp.wayland_transform || '—') + (disp.x11_line ? ' · X11: ' + disp.x11_line : ''),
      'kanshi activo: ' + (disp.kanshi_running ? 'Sí' : 'No') + ' · config existe: ' + (disp.kanshi_config_exists ? 'Sí' : 'No'),
      'Rotación guardada: ' + (ds.rotation ?? 0) + '° · Modo: ' + (ds.rotation_mode || 'auto') + ' · hw_rotated: ' + (ds.hw_rotated ? 'Sí' : 'No'),
      'Detalle: ' + (ds.rotation_detail || ds.rotation_method || '—'),
      '--- WI-FI ---',
      'Interfaz: ' + (w.iface || '?') + ' · País: ' + (w.country || '00') + ' · SSID: ' + (w.ssid || '(ninguno)'),
      'IP: ' + (w.ip || '—') + ' · Internet: ' + (w.online ? 'Sí' : 'No') + ' · AP rescate: ' + (w.ap_active ? 'Sí' : 'No'),
      'rfkill: ' + (w.rfkill || '—'),
      'NM devices: ' + (w.nm_devices || '—'),
    ];
    box.textContent = lines.join('\n');
  } catch {
    box.textContent = 'No se pudo obtener el diagnóstico en este momento.';
  }
}

$('#btnScan').addEventListener('click', scanWifi);
$('#btnRefreshLogs').addEventListener('click', loadLogs);
if ($('#btnDiag')) $('#btnDiag').addEventListener('click', runDiagnostics);
refreshAll(); scanWifi(); loadWifiCountry(); loadSchedule(); loadNowPlaying(); loadLogs();
setInterval(loadNowPlaying, 3000);
