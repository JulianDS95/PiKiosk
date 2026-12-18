const $ = (sel) => document.querySelector(sel);
let currentBundle = { assets: [], schedules: [] };

document.querySelectorAll('.tabs button').forEach((btn) => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tabs button').forEach((b) => b.classList.remove('active'));
    document.querySelectorAll('.panel').forEach((p) => p.classList.remove('active'));
    btn.classList.add('active');
    $('#tab-' + btn.dataset.tab).classList.add('active');
  });
});

async function refreshStatus() {
  try {
    const res = await fetch('/api/status');
    const data = await res.json();
    $('#connLabel').textContent = data.wifi?.online ? 'En línea' : 'Offline / AP local';
    $('#cacheSummary').textContent =
      'Activos: ' + data.cache.count + ' · Uso: ' + data.cache.used_mb + ' MB / ' + data.cache.max_mb + ' MB';
  } catch {
    $('#connLabel').textContent = 'Sin respuesta API';
  }
}

async function scanWifi() {
  $('#wifiList').innerHTML = '<p class="muted small">Escaneando redes…</p>';
  const res = await fetch('/api/wifi/scan');
  const nets = await res.json();
  if (!Array.isArray(nets) || nets.length === 0) {
    $('#wifiList').innerHTML = '<p class="muted small">No se detectaron redes cercanas.</p>';
    return;
  }
  $('#wifiList').innerHTML = nets.map((n) =>
    '<button type="button" class="wifi-item" data-ssid="' + n.ssid.replace(/"/g, '&quot;') + '">' +
    '<span>' + n.ssid + '</span><span class="muted small">' + n.signal + '% · ' + n.security + '</span></button>'
  ).join('');
  document.querySelectorAll('.wifi-item').forEach((el) => {
    el.addEventListener('click', () => { $('#wifiSsid').value = el.dataset.ssid; });
  });
}

$('#wifiForm').addEventListener('submit', async (e) => {
  e.preventDefault();
  $('#wifiMsg').textContent = 'Probando conexión y verificando rollback…';
  const res = await fetch('/api/wifi/connect', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ ssid: $('#wifiSsid').value.trim(), password: $('#wifiPass').value }),
  });
  const out = await res.json();
  $('#wifiMsg').textContent = out.ok
    ? 'Conectado correctamente a ' + out.ssid
    : 'Falló la conexión. Rollback ejecutado (' + (out.restored || 'AP') + ').';
  refreshStatus();
});

async function loadSchedule() {
  const res = await fetch('/api/schedule');
  currentBundle = await res.json();
  $('#scheduleList').innerHTML = (currentBundle.schedules || []).map((s) =>
    '<div class="card"><strong>' + s.name + '</strong>' +
    '<span class="muted small">' + s.start_time + '–' + s.end_time + ' · Prioridad: ' + s.priority + '</span></div>'
  ).join('') || '<p class="muted small">Sin agendas configuradas.</p>';
}

$('#btnSaveSchedule').addEventListener('click', async () => {
  const res = await fetch('/api/schedule', {
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(currentBundle),
  });
  const out = await res.json();
  $('#schMsg').textContent = out.ok ? 'Agenda guardada y caché sincronizada.' : 'Error al guardar agenda.';
});

$('#btnResetQr').addEventListener('click', async () => {
  const res = await fetch('/api/pairing/reset', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ pin: $('#resetPin').value }),
  });
  alert(res.ok ? 'QR reactivado en pantalla.' : 'PIN incorrecto.');
});

async function loadLogs() {
  const res = await fetch('/api/logs?limit=60');
  const data = await res.json();
  $('#logsBox').textContent = (data.entries || [])
    .map((e) => e.timestamp + ' [' + e.level + '] ' + e.component + ': ' + e.message)
    .join('\n');
}

$('#btnScan').addEventListener('click', scanWifi);
$('#btnRefreshLogs').addEventListener('click', loadLogs);

refreshStatus();
scanWifi();
loadSchedule();
loadLogs();
