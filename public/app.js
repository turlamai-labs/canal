'use strict';

// Canal workbench — trace view over the real engine routes.
//
// The rendering pipeline is the contract measured in the first
// verification slice (design/DESIGN.md): the poll loop is the producer —
// it NEVER touches the DOM, it only writes an in-memory latest-wins ring —
// and a separate commit tick owns DOM writes with a fixed per-tick budget.
// Above the ceiling the view SAMPLES (trimmed counts it); when the engine
// ring outruns the client, `skipped` says so. Overflow is always counted,
// never silent, on both sides of the wire.

// ---- pipeline constants (sized by measurement, see DESIGN.md) -------
var POOL = 500;           // fixed row pool — no DOM growth after warm-up
var BACKLOG_CAP = 8192;   // producer→renderer ring, latest-wins
var COMMIT_BUDGET = 256;  // max rows committed per commit tick
var COMMIT_MS = 33;       // commit tick cadence (~30/s, 7.7k rows/s)
var POLL_MS = 100;        // cursor poll cadence
var POLL_LIMIT = 512;     // sized to the commit budget (5.1k rows/s)

// ---- i18n --------------------------------------------------------------
var lang = ((navigator.language || 'en').toLowerCase().indexOf('zh') === 0)
  ? 'zh' : 'en';
var S = {};

// t(key): the string table, English text as the last resort so a missing
// key degrades visibly but never crashes the workbench.
function t(key) {
  return S[key] || key;
}

// ---- state ---------------------------------------------------------------
var running = false;
var viewPaused = false;
var recording = false;
var cursor = 0;
var backlog = [];          // pending frames for the renderer
var trimmed = 0;           // view-side sampling loss (the engine ring is truth)
var skippedTotal = 0;      // engine-side loss: the ring outran the client
var samplingNoted = false; // the status note shows once per session
var renderedWindow = 0;
var commitTicks = 0;
var lastStats = null;      // the engine stats object rides every poll
var lastBusPushed = 0;     // engine stats.pushed at the last metric tick
var idNames = {};          // "id|ext" -> DBC message name (from the schedule)
var filterQ = '';          // display filter substring (id/name/hex)
var filtered = 0;          // display-filtered frames (the ring is the truth)
var statsTimer = null;
var statRows = {};          // "id|ext" -> pooled statistics row
var pollTimer = null;
var commitTimer = null;

// ---- dom ----------------------------------------------------------------
var $ = function (id) { return document.getElementById(id); };

// ---- row pool -------------------------------------------------------------
// Fixed pool, overwrite the oldest slot: data refresh cannot cause layout
// growth (监控档: 数据刷新不引起跳动).
var body = $('traceBody');
var poolRows = [];
var poolCursor = 0;
var cellWriters = [];

(function buildPool() {
  var fragment = document.createDocumentFragment();
  for (var i = 0; i < POOL; i++) {
    var tr = document.createElement('tr');
    for (var c = 0; c < 6; c++) tr.appendChild(document.createElement('td'));
    tr.addEventListener('click', makeRowSelect(tr));
    fragment.appendChild(tr);
    poolRows.push(tr);
  }
  body.appendChild(fragment);
  poolRows.forEach(function (tr) {
    var cells = tr.children;
    cellWriters.push({
      ts: cells[0], ch: cells[1], id: cells[2], name: cells[3],
      dlc: cells[4], data: cells[5]
    });
  });
})();

function makeRowSelect(tr) {
  return function () {
    if (poolRows.indexOf(tr) < 0) return;
    poolRows.forEach(function (r) { r.classList.remove('selected'); });
    tr.classList.add('selected');
    var w = cellWriters[poolRows.indexOf(tr)];
    if (w.frame) showDetail(w.frame);
  };
}

function hexSpaced(hex) {
  return (hex || '').replace(/(..)/g, '$1 ').trim();
}

// The stimulus channel box: 0 when empty or not a number (the
// single-channel default; the engine bounds it against the live set).
function chOf() {
  var v = parseInt($('stimCh').value, 10);
  return (isNaN(v) || v < 0) ? 0 : v;
}

function idText(id, ext) {
  var pad = ext ? 8 : 3;
  return '0x' + id.toString(16).toUpperCase().padStart(pad, '0');
}

// ---- producer: the cursor poll loop ----------------------------------------
// The producer only writes the backlog ring; the commit tick drains it.
// skipped > 0 means the engine ring passed frames the client never saw —
// counted, surfaced once in the status line, never silently dropped.
function pushBacklog(frame) {
  if (backlog.length >= BACKLOG_CAP) { backlog.shift(); trimmed += 1; }
  backlog.push(frame);
}

function startPolling() {
  pollTimer = setInterval(function () {
    glaze.api.tracePoll({ cursor: cursor, limit: POLL_LIMIT, lang: lang })
      .then(function (resp) {
        if (!resp.ok) { pollFailure(resp); return; }
        resp.frames.forEach(pushBacklog);
        cursor = resp.nextCursor;
        lastStats = resp.stats;
        if (resp.skipped > 0) {
          skippedTotal += resp.skipped;
          if (!samplingNoted) {
            samplingNoted = true;
            setStatus(t('note-sampling'));
          }
        }
        $('mRing').textContent = resp.stats.held + '/' + resp.stats.capacity;
        if (!resp.running) stopFromEngine();
      })
      .catch(function (e) { pollFailure(e); });
  }, POLL_MS);
}

function pollFailure(resp) {
  stopTimers();
  running = false;
  viewPaused = false;
  setControls();
  // Guard errors carry a phrase and a raw cause; a transport failure is
  // an unexpected-engine situation with the message as the cause.
  setStatus(resp && resp.error ? resp.error : t('err-unexpected'),
            resp && resp.detail ? String(resp.detail) : String(resp));
}

// ---- commit path ------------------------------------------------------------
// Owns its own cadence and budget: each tick commits at most COMMIT_BUDGET
// rows and leaves the rest for the next tick — the backlog ring absorbs
// the poll bursts between ticks (measured lesson: trimming at the budget
// instead eats half of every 512-frame poll burst; overflow counting
// belongs to the ring, whose cap is the only real ceiling).
function startCommit() {
  commitTimer = setInterval(function () {
    if (viewPaused) return;
    commitTicks += 1;
    var take = Math.min(backlog.length, COMMIT_BUDGET);
    for (var i = 0; i < take; i++) {
      var f = backlog[i];
      if (frameMatches(f)) commitRow(f);
      else filtered += 1;
    }
    if (take) backlog.splice(0, take);
  }, COMMIT_MS);
}

// Display filter: a substring over the rendered id, the message name
// and the data hex. The engine ring, the recorder and the statistics
// are untouched — this is what the EYE sees, and `filtered` counts
// every frame the filter swallowed (never silent).
function frameMatches(f) {
  if (!filterQ) return true;
  var hay = ((f.ch || 0) + ' ' + idText(f.id, f.ext) + ' '
             + (idNames[f.id + '|' + (f.ext ? 1 : 0)] || '') + ' '
             + (f.data || '')).toLowerCase();
  return hay.indexOf(filterQ) >= 0;
}

function commitRow(f) {
  var w = cellWriters[poolCursor];
  w.ts.textContent = Math.round(f.ts);
  w.ch.textContent = (f.ch || 0);
  w.id.textContent = idText(f.id, f.ext);
  w.name.textContent = idNames[f.id + '|' + (f.ext ? 1 : 0)] || '';
  // FD frames carry a badge so the eye never mistakes them for classic.
  w.dlc.textContent = f.fd ? ('FD ' + f.dlc) : f.dlc;
  w.data.textContent = hexSpaced(f.data);
  w.frame = f;
  poolCursor = (poolCursor + 1) % POOL;
  renderedWindow += 1;
}

// After unpausing: jump to the newest, count the skip.
function drainBacklog() {
  if (!backlog.length) return;
  var take = backlog.splice(Math.max(0, backlog.length - POOL));
  trimmed += backlog.length;
  backlog = [];
  take.forEach(commitRow);
}

// ---- detail (subordinate panel) ---------------------------------------------
// Decode against the loaded database through the engine; unknown ids are
// a normal answer (known false, a note), never an error.
function showDetail(f) {
  glaze.api.traceDecode({ id: f.id, ext: f.ext ? 1 : 0, data: f.data, lang: lang })
    .then(function (resp) {
      if (!resp.ok) {
        setStatus(resp.error || t('err-unexpected'), resp.detail || null);
        return;
      }
      var rows = [
        ['ID', idText(f.id, f.ext)],
        ['Name', resp.known ? resp.message : (idNames[f.id + '|' + (f.ext ? 1 : 0)] || '—')],
        [t('lbl-ch'), (f.ch || 0)],
        [t('lbl-kind'), f.fd ? t('kind-fd') : t('kind-classic')],
        ['Sequence', f.seq],
        ['Time', Math.round(f.ts) + ' ms'],
        ['DLC', f.dlc],
        ['Data', hexSpaced(f.data)]
      ];
      if (resp.known) {
        Object.keys(resp.signals).forEach(function (k) {
          rows.push([k, resp.signals[k]]);
        });
      } else {
        rows.push(['—', t('note-unknown-id')]);
      }
      $('detailTitle').textContent = idText(f.id, f.ext) + (resp.known ? ' — ' + resp.message : '');
      var grid = $('detailGrid');
      grid.innerHTML = '';
      rows.forEach(function (pair) {
        var kv = document.createElement('div');
        kv.className = 'kv';
        var k = document.createElement('div'); k.className = 'k'; k.textContent = pair[0];
        var v = document.createElement('div'); v.className = 'v'; v.textContent = pair[1];
        kv.appendChild(k); kv.appendChild(v);
        grid.appendChild(kv);
      });
      $('detailPanel').hidden = false;
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
}

// ---- status ------------------------------------------------------------------
function setStatus(text, detail) {
  var line = $('statusLine');
  line.textContent = text;
  line.title = detail ? String(detail) : '';
}

// ---- controls ------------------------------------------------------------------
function setControls() {
  $('connectBtn').disabled = running;
  $('stopBtn').disabled = !running;
  $('pauseBtn').disabled = !running;
  // Clear makes sense while running or when the trace holds something.
  $('clearBtn').disabled = !running && cursor === 0;
  $('pauseBtn').textContent = viewPaused ? t('btn-resume') : t('btn-pause');
  $('recordBtn').textContent = recording ? t('btn-stop-record') : t('btn-record');
}

function stopTimers() {
  if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
  if (commitTimer) { clearInterval(commitTimer); commitTimer = null; }
}

function wipePool() {
  cellWriters.forEach(function (w) {
    w.ts.textContent = ''; w.id.textContent = ''; w.name.textContent = '';
    w.dlc.textContent = ''; w.data.textContent = ''; w.frame = null;
  });
  poolCursor = 0;
  poolRows.forEach(function (r) { r.classList.remove('selected'); });
  $('detailPanel').hidden = true;
}

function resetMetrics() {
  backlog = [];
  trimmed = 0;
  filtered = 0;
  skippedTotal = 0;
  samplingNoted = false;
  renderedWindow = 0;
  commitTicks = 0;
}

// Adopt a fresh running session (connect or replay): the engine cleared
// the ring, the client cursor restarts with it, and the schedule carries
// the id→name map. Either face ends an active recorder first — the
// response says whether that happened.
function adoptRunning(resp, phrase) {
  running = true;
  viewPaused = false;
  if (resp.recordingStopped) recording = false;
  cursor = 0;
  idNames = {};
  resetMetrics();
  wipePool();
  (resp.schedule || []).forEach(function (s) {
    idNames[s.id + '|' + (s.ext ? 1 : 0)] = s.name;
  });
  setControls();
  setStatus(phrase);
  startPolling();
  startCommit();
}

// The interface picker from the engine's own inventory — virtual always,
// SocketCAN rows only where they exist (never a phantom row).
function applyInterfaces(interfaces) {
  var sel = $('ifaceSel');
  sel.innerHTML = '';
  (interfaces || []).forEach(function (row) {
    var opt = document.createElement('option');
    opt.value = row.id;
    opt.textContent = row.label;
    sel.appendChild(opt);
  });
}

$('connectBtn').addEventListener('click', function () {
  glaze.api.busConnectIface({ lang: lang, interface: $('ifaceSel').value || 'virtual' })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      adoptRunning(resp, resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

// Multichannel connect: a comma list ("virtual,vcan0,vcan1") drives
// api/bus/connect-channels; mixed rigs are the point (generators on the
// first virtual channel, one socket per socketcan entry).
$('multiBtn').addEventListener('click', function () {
  glaze.api.busConnectChannels({ ifaces: $('multiIfaces').value.trim(), lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      adoptRunning(resp, resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

// ---- diagnostics console (the P3 face) ---------------------------------
// One seat, one session: open brings the built-in simulated ECU up on
// the virtual face; send pushes a raw request and the transcript row
// shows what the ECU said (a negative response is data — the NRC name
// rides along).
function diagRow(resp) {
  var tr = document.createElement('tr');
  var tdReq = document.createElement('td');
  var tdSvc = document.createElement('td');
  var tdRes = document.createElement('td');
  var tdPay = document.createElement('td');
  tdReq.textContent = resp.request || '';
  tdSvc.textContent = resp.service || '—';
  tdRes.textContent = resp.positive ? '+' : ('NRC 0x'
                      + (resp.nrc || 0).toString(16).toUpperCase());
  tdPay.textContent = resp.positive
    ? hexSpaced(resp.payload || '')
    : (resp.nrcName || '');
  tr.appendChild(tdReq); tr.appendChild(tdSvc);
  tr.appendChild(tdRes); tr.appendChild(tdPay);
  $('diagBody').appendChild(tr);
  var scroll = $('diagBody').parentElement;
  scroll.scrollTop = scroll.scrollHeight;
}

$('diagSend').addEventListener('click', function () {
  var req = $('diagReq').value.trim();
  if (!req) return;
  glaze.api.diagSend({ request: req, lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      diagRow(resp);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('diagOpen').addEventListener('click', function () {
  glaze.api.diagOpen({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus(resp.phrase);
      $('diagNote').textContent = resp.sim ? t('diag-sim-note') : '';
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('diagClose').addEventListener('click', function () {
  glaze.api.diagClose({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus(resp.phrase);
      $('diagNote').textContent = '';
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

// The DTC fault memory under the console: one read renders the rows
// (code, decoded status bits, the sim's canned meaning when it has
// one); clear re-reads through the same face.
function dtcRender(rows) {
  var body = $('dtcBody');
  body.textContent = '';
  if (!rows || !rows.length) {
    var tr = document.createElement('tr');
    var td = document.createElement('td');
    td.colSpan = 3;
    td.textContent = t('dtc-empty');
    tr.appendChild(td);
    body.appendChild(tr);
    return;
  }
  rows.forEach(function (r) {
    var tr = document.createElement('tr');
    var tdCode = document.createElement('td');
    var tdSt = document.createElement('td');
    var tdMean = document.createElement('td');
    tdCode.textContent = r.code;
    tdSt.textContent = '0x' + r.status.toString(16).toUpperCase()
                     + ' · ' + r.statusText;
    tdMean.textContent = r.name || '—';
    tr.appendChild(tdCode); tr.appendChild(tdSt); tr.appendChild(tdMean);
    body.appendChild(tr);
  });
}

function dtcRead(clear) {
  glaze.api.diagDtc({ clear: clear ? 1 : 0, lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      if (resp.phrase) setStatus(resp.phrase);
      dtcRender(resp.rows);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
}


// OBD quick reads: decoded rows reuse the fault table's columns
// (code column carries the label, meaning column the value + unit).
function obdRow(label, value, unit) {
  var tr = document.createElement('tr');
  var tdCode = document.createElement('td');
  var tdSt = document.createElement('td');
  var tdMean = document.createElement('td');
  tdCode.textContent = label;
  tdSt.textContent = '';
  tdMean.textContent = value + (unit ? ' ' + unit : '');
  tr.appendChild(tdCode); tr.appendChild(tdSt); tr.appendChild(tdMean);
  $('dtcBody').appendChild(tr);
}

function obdQuery(service, pid) {
  glaze.api.diagObd({ service: service, pid: pid || 0, lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      (resp.rows || []).forEach(function (r) {
        obdRow(r.label, r.value, r.unit);
      });
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
}

$('obdStatus').addEventListener('click', function () { obdQuery(0x01, 0x01); });
$('obdRpm').addEventListener('click', function () { obdQuery(0x01, 0x0C); });
$('obdSpeed').addEventListener('click', function () { obdQuery(0x01, 0x0D); });
$('obdDtcs').addEventListener('click', function () { obdQuery(0x03, 0); });
$('obdVin').addEventListener('click', function () { obdQuery(0x09, 0x02); });

// The ODX symbol layer: load (path or sample), list services, push a
// service's static request into the console input (dynamic positions
// answer 00 — the operator fills them).
var odxCurrent = null;

function odxFill(services) {
  var sel = $('odxServices');
  sel.textContent = '';
  (services || []).forEach(function (svc) {
    var opt = document.createElement('option');
    opt.value = svc.request || '';
    opt.textContent = svc.name + (svc.semantic ? ' · ' + svc.semantic : '')
                    + (svc.request ? ' · ' + svc.request : '');
    sel.appendChild(opt);
  });
  odxCurrent = services || [];
}

function odxLoad(path) {
  var call = path
    ? glaze.api.odxOpenPath({ path: path, lang: lang })
    : glaze.api.odxLoadSample({ lang: lang });
  call.then(function (resp) {
    if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
    setStatus(resp.phrase);
    glaze.api.odxServices({ layer: '', lang: lang })
      .then(function (dir) {
        if (!dir.ok) { setStatus(dir.error, dir.detail); return; }
        odxFill(dir.services);
      });
  })
  .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
}

$('odxLoad').addEventListener('click', function () {
  odxLoad($('odxPath').value.trim());
});
$('odxSample').addEventListener('click', function () { odxLoad(''); });
$('odxToConsole').addEventListener('click', function () {
  var sel = $('odxServices');
  if (!sel.value) return;
  $('diagReq').value = sel.value;
  $('diagReq').focus();
});

// The DoIP seat: open (empty host = loopback sim), send the console
// input's request over the channel (rows land in the same transcript),
// close, and UDP discovery into the note.
function doipRow(resp) {
  var tr = document.createElement('tr');
  var tdReq = document.createElement('td');
  var tdSvc = document.createElement('td');
  var tdRes = document.createElement('td');
  var tdPay = document.createElement('td');
  tdReq.textContent = resp.request || '';
  tdSvc.textContent = 'DoIP';
  tdRes.textContent = resp.positive ? '+'
                    : ('NRC 0x' + (resp.nrc || 0).toString(16).toUpperCase());
  tdPay.textContent = resp.positive
    ? hexSpaced(resp.payload || '')
    : (resp.nrcName || '');
  tr.appendChild(tdReq); tr.appendChild(tdSvc);
  tr.appendChild(tdRes); tr.appendChild(tdPay);
  $('diagBody').appendChild(tr);
}

$('doipOpen').addEventListener('click', function () {
  var host = $('doipHost').value.trim() || '127.0.0.1';
  var port = parseInt($('doipPort').value, 10) || 13400;
  glaze.api.doipOpen({ host: host, port: port, lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus(resp.phrase);
      $('diagNote').textContent = resp.sim ? t('doip-sim-note') : '';
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('doipClose').addEventListener('click', function () {
  glaze.api.doipClose({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus(resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('doipSend').addEventListener('click', function () {
  var req = $('diagReq').value.trim();
  if (!req) return;
  glaze.api.doipSend({ request: req, lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      doipRow(resp);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('doipDiscover').addEventListener('click', function () {
  glaze.api.doipDiscover({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus((resp.entities || []).length + ' found');
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

// ---- LIN seat (the P3 body-electronics face) ----------------------------
// A LIN is not a CAN: this seat owns its ring and its polling loop
// (started on view entry, stopped on view exit). The cursor follows
// the same discipline as the trace view: ask for frames after `next`,
// keep the engine's cursor as the resume point.
var LIN_POLL_MS = 100;
var LIN_MAX_ROWS = 200;
var linTimer = null;
var linCursor = -1;

function linRow(f) {
  var tr = document.createElement('tr');
  var tdTs = document.createElement('td');
  var tdId = document.createElement('td');
  var tdPid = document.createElement('td');
  var tdData = document.createElement('td');
  var tdChk = document.createElement('td');
  var tdKind = document.createElement('td');
  tdTs.textContent = (Math.round(f.ts * 10) / 10).toFixed(1);
  tdId.textContent = '0x' + f.id.toString(16).toUpperCase();
  tdPid.textContent = '0x' + f.protectedId.toString(16).toUpperCase();
  tdData.textContent = hexSpaced(f.data || '');
  tdChk.textContent = '0x' + f.checksum.toString(16).toUpperCase();
  tdKind.textContent = f.kind || '';
  tr.appendChild(tdTs); tr.appendChild(tdId); tr.appendChild(tdPid);
  tr.appendChild(tdData); tr.appendChild(tdChk); tr.appendChild(tdKind);
  var body = $('linBody');
  body.appendChild(tr);
  while (body.rows.length > LIN_MAX_ROWS) body.deleteRow(0);
  var scroll = body.parentElement;
  scroll.scrollTop = scroll.scrollHeight;
}

function linTick() {
  glaze.api.linTrace({ after: linCursor, limit: 100, lang: lang })
    .then(function (resp) {
      if (!resp.ok) return;
      if (resp.skipped > 0) {
        // The ring passed the view by: resume from the oldest kept.
        $('linBody').textContent = '';
      }
      (resp.frames || []).forEach(linRow);
      linCursor = resp.next;
    })
    .catch(function () { /* seat closed between polls */ });
}

function startLinLoop() {
  if (linTimer) return;
  linTick();
  linTimer = setInterval(linTick, LIN_POLL_MS);
}

function stopLinLoop() {
  if (linTimer) { clearInterval(linTimer); linTimer = null; }
}

$('linOpen').addEventListener('click', function () {
  glaze.api.linOpen({ path: $('linPath').value.trim(), lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus(resp.phrase);
      $('linBody').textContent = '';
      linCursor = -1;
      var ldf = resp.lin && resp.lin.ldf;
      $('linNote').textContent = resp.lin
        ? (ldf.master + ' · ' + ldf.speed + ' kbps · '
           + ldf.frames + ' fr · ' + resp.lin.schedule)
        : t('lin-sample-note');
      startLinLoop();
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('linStop').addEventListener('click', function () {
  glaze.api.linStop({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus(resp.phrase);
      $('linNote').textContent = '';
      stopLinLoop();
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('replayBtn').addEventListener('click', function () {
  glaze.api.replayStart({ path: '', lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      if (resp.cancelled) return;
      adoptRunning(resp, resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

// Record: the engine-side cursor consumer writes the log; the dialog
// (or an agent's explicit path) picks where. The footer lands at stop.
$('recordBtn').addEventListener('click', function () {
  if (recording) {
    glaze.api.logRecordStop({ lang: lang })
      .then(function (resp) {
        recording = false;
        setControls();
        if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
        // Nothing was active: an honest no-op, no phrase to show.
        if (!resp.recording) return;
        setStatus(resp.phrase);
      })
      .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
    return;
  }
  glaze.api.logRecordStart({ path: '', lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      if (resp.cancelled) return;
      recording = true;
      setControls();
      setStatus(resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

// Stop the bus from any view (strip button or an adapters row): one
// handler, one truth — the trace keeps what it holds.
function stopBus() {
  glaze.api.busStop({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); }
      running = false;
      viewPaused = false;
      stopTimers();
      drainBacklog();
      setControls();
      if (resp && resp.ok) setStatus(resp.phrase);
      if (currentView === 'adapters') refreshAdapters();
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
}

$('stopBtn').addEventListener('click', stopBus);

// The engine stopped from another face (CLI, MCP): adopt the state, keep
// the trace on screen.
function stopFromEngine() {
  running = false;
  viewPaused = false;
  stopTimers();
  drainBacklog();
  setControls();
  setStatus(t('phrase-stopped'));
}

$('pauseBtn').addEventListener('click', function () {
  if (!running) return;
  viewPaused = !viewPaused;
  if (!viewPaused) drainBacklog();
  setControls();
});

$('clearBtn').addEventListener('click', function () {
  glaze.api.traceClear({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      // A cleared ring restarts the sequence; the engine ends the
      // recorder with the old one.
      if (resp.recordingStopped) recording = false;
      cursor = 0;
      resetMetrics();
      wipePool();
      setControls();
      setStatus(resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('sampleBtn').addEventListener('click', function () {
  glaze.api.dbcLoadSample({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      applyDbc(resp.dbc);
      setStatus(resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('openBtn').addEventListener('click', function () {
  glaze.api.dbcOpen({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      if (resp.cancelled) return;
      applyDbc(resp.dbc);
      setStatus(resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('detailClose').addEventListener('click', function () {
  $('detailPanel').hidden = true;
  poolRows.forEach(function (r) { r.classList.remove('selected'); });
});

// ---- statistics panel ---------------------------------------------------------
// Per-message rates over the engine's ring window and an estimated
// bus load — one truth (api/trace/stats over the ring), refreshed at
// 1 Hz while the panel is open.
function refreshStats() {
  glaze.api.traceStats({ bitrate: 500000, lang: lang })
    .then(renderStats)
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
}

function renderStats(resp) {
  if (!resp.ok) return;
  $('statsLoad').textContent =
    Math.round(resp.framesPerSecond) + ' f/s · '
    + resp.loadPercent.toFixed(2) + '% · '
    + t('stats-bitrate') + ' ' + (resp.bitrate / 1000) + 'k'
    + ' · ' + Math.round(resp.windowMs) + ' ms ' + t('lbl-count');
  var tbody = $('statsBody');
  var seen = {};
  (resp.ids || []).forEach(function (m) {
    var key = (m.ch || 0) + '|' + m.id + '|' + (m.ext ? 1 : 0);
    seen[key] = true;
    var row = statRows[key];
    if (!row) {
      var tr = document.createElement('tr');
      for (var c = 0; c < 6; c++) tr.appendChild(document.createElement('td'));
      tbody.appendChild(tr);
      row = statRows[key] =
        { tr: tr, ch: tr.children[0], id: tr.children[1],
          name: tr.children[2], count: tr.children[3],
          rate: tr.children[4], bits: tr.children[5] };
    }
    row.ch.textContent = (m.ch || 0);
    row.id.textContent = idText(m.id, m.ext);
    row.name.textContent = m.name || '';
    row.count.textContent = m.count;
    row.rate.textContent = m.perSecond.toFixed(1) + '/s';
    row.bits.textContent = Math.round(m.bitsPerSecond);
  });
  Object.keys(statRows).forEach(function (k) {
    if (!seen[k]) { statRows[k].tr.remove(); delete statRows[k]; }
  });
}

function setStatsPanel(open) {
  $('statsPanel').hidden = !open;
  if (open) {
    refreshStats();
    if (!statsTimer) statsTimer = setInterval(refreshStats, 1000);
  } else if (statsTimer) {
    clearInterval(statsTimer);
    statsTimer = null;
  }
}

$('statsBtn').addEventListener('click', function () {
  setStatsPanel($('statsPanel').hidden);
});
$('statsClose').addEventListener('click', function () {
  setStatsPanel(false);
});

// The display filter: live substring over id / name / data hex.
$('traceFilter').addEventListener('input', function () {
  filterQ = this.value.trim().toLowerCase();
});

// ---- database state ---------------------------------------------------------
function applyDbc(dbc) {
  if (!dbc || !dbc.loaded) {
    $('dbcChip').textContent = t('chip-nodbc');
    return;
  }
  $('dbcChip').textContent = dbc.name + ' · ' + dbc.messages + ' msg · '
    + dbc.signals + ' sig · ' + dbc.cycleTimes + ' cyc';
}

// ---- views -----------------------------------------------------------------
// One window, three views over one shared session. Switching never stops
// the trace pipeline: the poll/commit loop keeps running while another
// view is visible, so switching back shows the live stream immediately.
var currentView = 'trace';
var VIEWS = {
  trace: { nav: 'navTrace', sec: 'viewTrace' },
  signals: { nav: 'navSignals', sec: 'viewSignals' },
  adapters: { nav: 'navAdapters', sec: 'viewAdapters' },
  simulate: { nav: 'navSimulate', sec: 'viewSimulate' },
  diagnostics: { nav: 'navDiagnostics', sec: 'viewDiagnostics' },
  lin: { nav: 'navLin', sec: 'viewLin' }
};

function setView(name) {
  currentView = name;
  Object.keys(VIEWS).forEach(function (k) {
    var on = k === name;
    $(VIEWS[k].nav).setAttribute('aria-current', on ? 'page' : 'false');
    $(VIEWS[k].sec).hidden = !on;
  });
  if (name === 'signals') startSigLoop();
  else stopSigLoop();
  if (name === 'lin') startLinLoop();
  else stopLinLoop();
  if (name === 'adapters') refreshAdapters();
  if (name === 'simulate') refreshRestbus();
}

Object.keys(VIEWS).forEach(function (k) {
  $(VIEWS[k].nav).addEventListener('click', function (e) {
    e.preventDefault();
    setView(k);
  });
});

// ---- signals view ---------------------------------------------------------
// The engine holds the newest retained frame per message (api/signals/live
// over vbus-latest — no cursor to keep); the view samples that state at
// its own cadence. The chart is a fixed-width ring of points redrawn per
// sample, the prototype's monitor profile: the line moves because the
// data moves, nothing else animates.
var SIG_POLL_MS = 100;
var SIG_POINTS = 240;
var sigTimer = null;
var sigPoints = [];      // charted values, oldest dropped at SIG_POINTS
var sigKey = null;       // "id|ext|signal" of the charted signal
var sigRows = {};        // "id|ext" -> pooled live-values row
var sigPickSig = '';     // option-list signature (rebuild only on change)

function startSigLoop() {
  if (sigTimer) return;
  sigTick();
  sigTimer = setInterval(sigTick, SIG_POLL_MS);
}

function stopSigLoop() {
  if (sigTimer) { clearInterval(sigTimer); sigTimer = null; }
}

function fmtVal(v) {
  if (typeof v === 'number') return Number.isInteger(v) ? String(v) : v.toFixed(2);
  return String(v);
}

function sigTick() {
  glaze.api.signalsLive({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) return;   // the status line owns error surfacing
      renderSignals(resp.signals || []);
    })
    .catch(function (e) {
      stopSigLoop();
      setStatus(t('err-unexpected'), String(e));
    });
}

function renderSignals(list) {
  renderSigTable(list);
  // Picker options: one per decoded signal, keyed to find it again.
  var options = [];
  list.forEach(function (m) {
    Object.keys(m.signals || {}).forEach(function (k) {
      options.push({
        key: m.id + '|' + (m.ext ? 1 : 0) + '|' + k,
        label: (m.name || idText(m.id, m.ext)) + '.' + k
      });
    });
  });
  var pickSig = options.map(function (o) { return o.key; }).join(',');
  if (pickSig !== sigPickSig) {
    sigPickSig = pickSig;
    var pick = $('sigPick');
    pick.innerHTML = '';
    if (!options.length) {
      var none = document.createElement('option');
      none.textContent = t(list.length ? 'sig-nodbc-note' : 'sig-nothing');
      none.disabled = true;
      pick.appendChild(none);
    } else {
      options.forEach(function (o) {
        var opt = document.createElement('option');
        opt.value = o.key;
        opt.textContent = o.label;
        pick.appendChild(opt);
      });
      // Keep a surviving selection; else chart the first option.
      if (!options.some(function (o) { return o.key === sigKey; })) {
        sigKey = options[0].key;
        sigPoints = [];
      }
      pick.value = sigKey;
    }
  }
  // Chart: one point per tick for the selected signal.
  var found = null, wantSig = null;
  if (sigKey) {
    var parts = sigKey.split('|');
    var wantId = parseInt(parts[0], 10);
    var wantExt = parts[1] === '1';
    wantSig = parts.slice(2).join('|');
    list.forEach(function (m) {
      if (m.id === wantId && (m.ext ? 1 : 0) === (wantExt ? 1 : 0)
          && m.signals && (wantSig in m.signals)) found = m;
    });
  }
  if (found) {
    var v = found.signals[wantSig];
    $('sigName').textContent =
      (found.name || idText(found.id, found.ext)) + '.' + wantSig;
    $('sigValue').textContent = fmtVal(v);
    if (typeof v === 'number') {
      sigPoints.push(v);
      if (sigPoints.length > SIG_POINTS) sigPoints.shift();
    }
  } else {
    $('sigName').textContent = t('sig-chart-none');
    $('sigValue').textContent = '—';
  }
  drawSigChart();
}

$('sigPick').addEventListener('change', function () {
  sigKey = this.value || null;
  sigPoints = [];
});

// Pooled rows keyed by (id, ext): at most one row per message, values
// rewritten in place — no DOM growth while the bus runs.
function renderSigTable(list) {
  var tbody = $('sigBody');
  var seen = {};
  list.forEach(function (m) {
    var key = m.id + '|' + (m.ext ? 1 : 0);
    seen[key] = true;
    var row = sigRows[key];
    if (!row) {
      var tr = document.createElement('tr');
      for (var c = 0; c < 3; c++) tr.appendChild(document.createElement('td'));
      tbody.appendChild(tr);
      row = sigRows[key] =
        { tr: tr, id: tr.children[0], name: tr.children[1], sigs: tr.children[2] };
    }
    row.id.textContent = idText(m.id, m.ext);
    row.name.textContent = m.name || '';
    var parts = [];
    Object.keys(m.signals || {}).forEach(function (k) {
      parts.push(k + '=' + fmtVal(m.signals[k]));
    });
    row.sigs.textContent = parts.join('   ');
  });
  Object.keys(sigRows).forEach(function (k) {
    if (!seen[k]) { sigRows[k].tr.remove(); delete sigRows[k]; }
  });
}

// Strip chart: fixed-width ring, canvas redraw per sample, auto min/max
// from the ring (the frame stays static; only the data moves in it).
function drawSigChart() {
  var c = $('sigChart');
  var rect = c.getBoundingClientRect();
  if (!rect.width) return;    // hidden view: nothing to size yet
  var dpr = window.devicePixelRatio || 1;
  if (c.width !== Math.round(rect.width * dpr)) c.width = Math.round(rect.width * dpr);
  if (c.height !== Math.round(rect.height * dpr)) c.height = Math.round(rect.height * dpr);
  var ctx = c.getContext('2d');
  var w = c.width, h = c.height;
  ctx.clearRect(0, 0, w, h);
  var style = getComputedStyle(document.documentElement);
  ctx.strokeStyle = style.getPropertyValue('--border').trim() || '#454545';
  ctx.lineWidth = 1 * dpr;
  ctx.beginPath();
  ctx.moveTo(0, h - 1 * dpr); ctx.lineTo(w, h - 1 * dpr);
  ctx.moveTo(0, h / 2); ctx.lineTo(w, h / 2);
  ctx.stroke();
  if (sigPoints.length < 2) return;
  var max = Math.max.apply(null, sigPoints);
  var min = Math.min.apply(null, sigPoints);
  if (max === min) max = min + 1;
  ctx.strokeStyle = style.getPropertyValue('--accent').trim() || '#5fa8d3';
  ctx.lineWidth = 1.5 * dpr;
  ctx.beginPath();
  for (var i = 0; i < sigPoints.length; i++) {
    var x = (i / (SIG_POINTS - 1)) * w;
    var y = h - ((sigPoints[i] - min) / (max - min)) * (h - 8 * dpr) - 4 * dpr;
    if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
  }
  ctx.stroke();
}

// ---- adapters view --------------------------------------------------------
// The honest face: every engine-listed row is real and actionable, the
// vendor rows stay planned until hardware-in-loop measurement. Connect
// adopts the same session the strip owns — one bus, one truth.
function gridKv(grid, k, v) {
  var kv = document.createElement('div');
  kv.className = 'kv';
  var ke = document.createElement('div'); ke.className = 'k'; ke.textContent = k;
  var ve = document.createElement('div'); ve.className = 'v'; ve.textContent = v;
  kv.appendChild(ke); kv.appendChild(ve);
  grid.appendChild(kv);
}

function ifaceRow(row) {
  var div = document.createElement('div');
  div.className = 'adapter-row';
  var meta = document.createElement('div');
  meta.className = 'meta';
  var name = document.createElement('div');
  name.className = 'name';
  name.textContent = row.label;
  var desc = document.createElement('div');
  desc.className = 'desc';
  desc.textContent = t(row.kind === 'socketcan' ? 'ad-socketcan-desc' : 'ad-virtual-desc');
  meta.appendChild(name); meta.appendChild(desc);
  var state = document.createElement('span');
  state.className = 'state' + (row.connected ? ' connected' : '');
  state.textContent = t(row.connected ? 'st-connected' : 'st-idle');
  var connect = document.createElement('button');
  connect.className = 'primary';
  connect.textContent = t('btn-connect');
  connect.disabled = row.connected;
  connect.addEventListener('click', function () {
    glaze.api.busConnectIface({ lang: lang, interface: row.id })
      .then(function (resp) {
        if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
        adoptRunning(resp, resp.phrase);
        refreshAdapters();
      })
      .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
  });
  var stop = document.createElement('button');
  stop.textContent = t('btn-stop');
  stop.disabled = !row.connected;
  stop.addEventListener('click', stopBus);
  div.appendChild(meta); div.appendChild(state);
  div.appendChild(connect); div.appendChild(stop);
  return div;
}

// Vendor USB stays a promise, not a row the engine lists: macOS/Windows
// through vendor libraries lands with the C-binding slice, and support
// rows appear only after hardware-in-loop measurement.
function vendorRow() {
  var div = document.createElement('div');
  div.className = 'adapter-row';
  var meta = document.createElement('div');
  meta.className = 'meta';
  var name = document.createElement('div');
  name.className = 'name';
  name.textContent = t('ad-usb-name');
  var desc = document.createElement('div');
  desc.className = 'desc';
  desc.textContent = t('ad-usb-desc');
  meta.appendChild(name); meta.appendChild(desc);
  var state = document.createElement('span');
  state.className = 'state prototype';
  state.textContent = t('st-planned');
  var stub = document.createElement('button');
  stub.disabled = true;
  stub.textContent = t('btn-connect');
  div.appendChild(meta); div.appendChild(state); div.appendChild(stub);
  return div;
}

function refreshAdapters() {
  glaze.api.busInterfaces({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) return;
      var rows = $('ifaceRows');
      rows.innerHTML = '';
      (resp.interfaces || []).forEach(function (row) {
        rows.appendChild(ifaceRow(row));
      });
      rows.appendChild(vendorRow());
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
  glaze.api.dbcState({ lang: lang }).then(function (dbc) {
    var grid = $('adDbcGrid');
    grid.innerHTML = '';
    if (!dbc || !dbc.loaded) {
      gridKv(grid, t('kv-file'), t('chip-nodbc'));
      return;
    }
    gridKv(grid, t('kv-file'), dbc.name || '—');
    gridKv(grid, t('kv-messages'), dbc.messages);
    gridKv(grid, t('kv-signals'), dbc.signals);
    gridKv(grid, t('kv-cycle'), dbc.cycleTimes);
  }).catch(function () {});
  glaze.api.logState({ lang: lang }).then(function (st) {
    var grid = $('adRecGrid');
    grid.innerHTML = '';
    if (!st || !st.recording) {
      gridKv(grid, '—', t('rec-idle'));
      return;
    }
    gridKv(grid, t('kv-path'), st.path);
    gridKv(grid, t('kv-frames'), st.stats.frames);
    gridKv(grid, t('kv-gaps'), st.stats.gaps);
    gridKv(grid, t('kv-skipped'), st.stats.skipped);
  }).catch(function () {});
}

// ---- restbus & stimulus (the simulate view) -------------------------------
// The P2 simulate face. Restbus: every scheduled message as a
// mute/resume row — the engine restarts the generators with the
// survivors under a preserved clock (ring and cursor untouched, the
// trace keeps its context). Stimulus: a signal map encoded through
// the DBC (VAL_ names or raw values) or a raw frame, sent through
// the same write path the CLI-facing route owns.
var rbRows = {};           // "id|ext" -> pooled restbus row
var rbDriving = 'idle';    // engine's driving face, for the note
var stimMessages = [];     // cached restbus state for the stimulus form

function refreshRestbus() {
  glaze.api.restbusState({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) return;
      stimMessages = resp.messages || [];
      renderRestbus(resp);
      renderStimPicker();
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
}

// The waveform kinds the engine's restbus/shape route accepts; the
// labels are technical terms shared by both locales.
var SHAPE_KINDS = ['counter', 'const', 'sine', 'ramp', 'square'];

function renderRestbus(resp) {
  rbDriving = resp.driving || 'idle';
  $('simRestbusNote').textContent = (rbDriving === 'virtual')
    ? t('rb-note-virtual')
    : (t('rb-note-other').replace('~a', rbDriving));
  var tbody = $('rbBody');
  var seen = {};
  (resp.messages || []).forEach(function (m) {
    var key = m.id + '|' + (m.ext ? 1 : 0);
    seen[key] = true;
    var row = rbRows[key];
    if (!row) {
      var tr = document.createElement('tr');
      for (var c = 0; c < 6; c++) tr.appendChild(document.createElement('td'));
      tbody.appendChild(tr);
      var shape = document.createElement('select');
      SHAPE_KINDS.forEach(function (k) {
        var opt = document.createElement('option');
        opt.value = k;
        opt.textContent = k;
        shape.appendChild(opt);
      });
      shape.addEventListener('change', makeRbShape(m.id, m.ext));
      tr.children[4].appendChild(shape);
      var btn = document.createElement('button');
      tr.children[5].appendChild(btn);
      btn.addEventListener('click', makeRbToggle(m.id, m.ext));
      row = rbRows[key] =
        { tr: tr, id: tr.children[0], name: tr.children[1],
          period: tr.children[2], state: tr.children[3],
          shape: shape, btn: btn, mid: m.id, mext: m.ext };
    }
    row.id.textContent = idText(m.id, m.ext);
    row.name.textContent = m.name || '';
    row.period.textContent = m.periodMs + ' ms';
    row.state.textContent = t(m.on ? 'rb-on' : 'rb-off');
    row.state.className = m.on ? 'state connected' : 'state';
    row.shape.value = m.shape || 'counter';
    row.shape.disabled = (rbDriving !== 'virtual');
    row.btn.textContent = t(m.on ? 'btn-mute' : 'btn-unmute');
    row.btn.disabled = (rbDriving !== 'virtual');
  });
  Object.keys(rbRows).forEach(function (k) {
    if (!seen[k]) { rbRows[k].tr.remove(); delete rbRows[k]; }
  });
}

// The waveform picker: the engine applies it at the NEXT emission —
// no restart, no clock jump (the honest default `counter` removes
// the descriptor).
function makeRbShape(id, ext) {
  return function () {
    glaze.api.restbusShape({
      id: id, ext: ext ? 1 : 0, kind: this.value,
      offset: 0, amplitude: 100, ticks: 20, lang: lang
    })
      .then(function (resp) {
        if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
        setStatus(resp.phrase);
      })
      .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
  };
}

// The toggle handler closes over the id; the row refresh reads the
// engine's answer (one truth), so the button never tracks local state.
function makeRbToggle(id, ext) {
  return function () {
    glaze.api.restbusToggle({ id: id, ext: ext ? 1 : 0, lang: lang })
      .then(function (resp) {
        if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
        setStatus(resp.phrase);
        refreshRestbus();
      })
      .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
  };
}

// The stimulus picker: messages the loaded database can encode. No
// database or no decoded messages -> raw mode is the only face.
function renderStimPicker() {
  var pick = $('stimMsg');
  var prev = pick.value;
  var options = stimMessages.filter(function (m) {
    return (m.signals || []).length;
  });
  pick.innerHTML = '';
  var none = document.createElement('option');
  none.value = '';
  none.textContent = options.length
    ? t('sim-pick-none')
    : t('chip-nodbc');
  pick.appendChild(none);
  options.forEach(function (m) {
    var opt = document.createElement('option');
    opt.value = m.id + '|' + (m.ext ? 1 : 0);
    opt.textContent = (m.name || idText(m.id, m.ext));
    pick.appendChild(opt);
  });
  pick.value = (options.some(function (m) {
    return (m.id + '|' + (m.ext ? 1 : 0)) === prev;
  })) ? prev : '';
  renderStimFields();
}

function renderStimFields() {
  var key = $('stimMsg').value;
  $('stimSend').disabled = !key;
  var grid = $('stimSignals');
  grid.innerHTML = '';
  if (!key) return;
  var m = stimMessages.filter(function (x) {
    return (x.id + '|' + (x.ext ? 1 : 0)) === key;
  })[0];
  (m.signals || []).forEach(function (name) {
    var kv = document.createElement('div');
    kv.className = 'kv';
    var k = document.createElement('div');
    k.className = 'k';
    k.textContent = name;
    var input = document.createElement('input');
    input.value = '0';
    input.dataset.signal = name;
    kv.appendChild(k);
    kv.appendChild(input);
    grid.appendChild(kv);
  });
}

// Encode the signal map through the DBC, then send the payload through
// the bus write path — the same chain an agent drives from the routes.
$('stimSend').addEventListener('click', function () {
  var key = $('stimMsg').value;
  if (!key) return;
  var parts = key.split('|');
  var id = parseInt(parts[0], 10);
  var ext = parts[1] === '1' ? 1 : 0;
  var signals = {};
  Array.prototype.forEach.call($('stimSignals').querySelectorAll('input'),
    function (input) {
      var v = input.value.trim();
      // Raw number or VAL_ name — the encode face accepts both.
      var n = Number(v);
      signals[input.dataset.signal] = (v !== '' && !isNaN(n)) ? n : v;
    });
  glaze.api.traceEncode({ id: id, ext: ext, signals: signals, lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      if (!resp.known) { setStatus(t('note-unknown-id')); return; }
      return glaze.api.busSendCh({ id: id, ext: ext, data: resp.data,
                                   ch: chOf(), fd: 0, lang: lang });
    })
    .then(function (resp) {
      if (!resp) return;
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus(resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

// Raw frame: id + hex payload straight onto the bus — classic or FD.
// FD sends ride the appended send-fd command (up to 64 bytes, BRS on
// by default; the checkbox is the frame KIND, the data length decides
// nothing silently).
$('stimRawSend').addEventListener('click', function () {
  var rawId = $('stimRawId').value.trim().replace(/^0x/i, '');
  var id = parseInt(rawId, 16);
  if (isNaN(id)) { setStatus(t('err-bad-id')); return; }
  var ext = $('stimRawExt').checked ? 1 : 0;
  var data = $('stimRawData').value.trim();
  var call = glaze.api.busSendCh({ id: id, ext: ext, data: data,
                                    ch: chOf(),
                                    fd: $('stimRawFd').checked ? 1 : 0,
                                    brs: 1, esi: 0, lang: lang });
  call
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
      setStatus(resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

$('stimMsg').addEventListener('change', renderStimFields);

// ---- theme ---------------------------------------------------------------------
(function () {
  var root = document.documentElement;
  var stored = null;
  try { stored = localStorage.getItem('canal-theme'); } catch (e) {}
  if (stored === 'light' || stored === 'dark') root.setAttribute('data-theme', stored);
  var moon = $('iconMoon');
  var sun = $('iconSun');
  function sync() {
    var dark = root.getAttribute('data-theme') !== 'light';
    moon.style.display = dark ? '' : 'none';
    sun.style.display = dark ? 'none' : '';
  }
  sync();
  $('themeToggle').addEventListener('click', function () {
    var next = root.getAttribute('data-theme') === 'light' ? 'dark' : 'light';
    root.setAttribute('data-theme', next);
    try { localStorage.setItem('canal-theme', next); } catch (e) {}
    sync();
  });
})();

// ---- boot ------------------------------------------------------------------------
// The shell renders from the engine's own state: strings, meta, the loaded
// database and the (possibly already running) virtual bus.
//
// Bootstrap query: `index.html?connect=1` performs the Connect action once
// on load — the automation affordance agents and the acceptance script
// (verify.rkt) use to drive the first-run task without a human click
// (family product-acceptance contract). It is exactly the button's
// handler, nothing more.
function bootConnectRequested() {
  try {
    return new URLSearchParams(window.location.search).get('connect') === '1';
  } catch (e) { return false; }
}

// ?channels=N with ?connect=1 boots the MULTICHANNEL face: N virtual
// channels through api/bus/connect-channels (the acceptance leg drives
// this instead of the single connect).
function bootChannelsRequested() {
  try {
    var v = parseInt(
      new URLSearchParams(window.location.search).get('channels') || '', 10);
    return (isNaN(v) || v < 1) ? 0 : v;
  } catch (e) { return 0; }
}

// Bootstrap query for the views: `?view=trace|signals|adapters|simulate|
// diagnostics|lin` switches the workbench view at boot — the acceptance
// affordance for the screens (same contract as ?connect=1: never require
// a human click).
function bootViewRequested() {
  try {
    var v = new URLSearchParams(window.location.search).get('view');
    return (v === 'trace' || v === 'signals' || v === 'adapters'
            || v === 'simulate' || v === 'diagnostics' || v === 'lin')
      ? v : null;
  } catch (e) { return null; }
}

Promise.all([
  glaze.api.i18nStrings({ lang: lang }),
  glaze.api.appMeta({ lang: lang }),
  glaze.api.dbcState({ lang: lang }),
  glaze.api.busInterfaces({ lang: lang }),
  glaze.api.logState({ lang: lang })
]).then(function (results) {
  S = results[0] || {};
  $('brand').textContent = t('app-name');
  $('tagline').textContent = t('tagline');
  $('connectBtn').textContent = t('btn-connect');
  $('stopBtn').textContent = t('btn-stop');
  $('pauseBtn').textContent = t('btn-pause');
  $('clearBtn').textContent = t('btn-clear');
  $('recordBtn').textContent = t('btn-record');
  $('replayBtn').textContent = t('btn-replay');
  $('sampleBtn').textContent = t('btn-load-sample');
  $('openBtn').textContent = t('btn-open-dbc');
  $('navTrace').textContent = t('nav-trace');
  $('navSignals').textContent = t('nav-signals');
  $('navAdapters').textContent = t('nav-adapters');
  $('navSimulate').textContent = t('nav-simulate');
  $('navDiagnostics').textContent = t('nav-diagnostics');
  $('diagHead').textContent = t('diag-head');
  $('diagNote').textContent = '';
  $('diagReq').placeholder = t('hint-diag-req');
  $('diagSend').textContent = t('btn-send');
  $('diagOpen').textContent = t('btn-diag-open');
  $('diagClose').textContent = t('btn-diag-close');
  $('lblDiagReq').textContent = t('lbl-diag-req');
  $('lblDiagResult').textContent = t('lbl-diag-result');
  $('lblDiagPayload').textContent = t('lbl-diag-payload');
  $('dtcRead').textContent = t('btn-dtc-read');
  $('dtcClear').textContent = t('btn-dtc-clear');
  $('lblDtcCode').textContent = t('lbl-dtc-code');
  $('lblDtcStatus').textContent = t('lbl-dtc-status');
  $('lblDtcMeaning').textContent = t('lbl-dtc-meaning');
  $('obdStatus').textContent = t('btn-obd-status');
  $('obdRpm').textContent = t('btn-obd-rpm');
  $('obdSpeed').textContent = t('btn-obd-speed');
  $('obdDtcs').textContent = t('btn-obd-dtcs');
  $('obdVin').textContent = t('btn-obd-vin');
  $('odxLoad').textContent = t('btn-odx-load');
  $('odxSample').textContent = t('btn-odx-sample');
  $('odxToConsole').textContent = t('odx-to-console');
  $('doipOpen').textContent = t('btn-doip-open');
  $('doipClose').textContent = t('btn-doip-close');
  $('doipSend').textContent = t('btn-doip-send');
  $('doipDiscover').textContent = t('btn-doip-discover');
  $('doipHost').placeholder = '127.0.0.1';
  $('doipPort').placeholder = '13400';
  $('navLin').textContent = t('nav-lin');
  $('linHead').textContent = t('lin-head');
  $('linNote').textContent = '';
  $('linOpen').textContent = t('btn-lin-open');
  $('linStop').textContent = t('btn-lin-stop');
  $('lblLinId').textContent = t('lbl-lin-id');
  $('lblLinPid').textContent = t('lbl-lin-pid');
  $('lblLinData').textContent = t('lbl-lin-data');
  $('lblLinChk').textContent = t('lbl-lin-chk');
  $('lblLinKind').textContent = t('lbl-lin-kind');
  $('simRestbusHead').textContent = t('sim-restbus-head');
  $('simStimHead').textContent = t('sim-stim-head');
  $('lblPeriod').textContent = t('lbl-period');
  $('simRawHead').textContent = t('sim-raw-head');
  $('simExtLbl').textContent = t('sim-ext');
  $('simFdLbl').textContent = t('sim-fd');
  $('simSignalsNote').textContent = t('sim-signals-note');
  $('stimSend').textContent = t('btn-send');
  $('stimRawSend').textContent = t('btn-send');
  $('stimRawData').placeholder = t('sim-data');
  $('lblBus').textContent = t('lbl-bus');
  $('lblRendered').textContent = t('lbl-rendered');
  $('lblCommit').textContent = t('lbl-commit');
  $('lblSkipped').textContent = t('lbl-skipped');
  $('lblTrimmed').textContent = t('lbl-trimmed');
  $('lblRing').textContent = t('lbl-ring');
  $('lblFiltered').textContent = t('lbl-filtered');
  $('statsBtn').textContent = t('btn-stats');
  $('statsHead').textContent = t('stats-head');
  $('statsNote').textContent = t('stats-note');
  $('lblCount').textContent = t('lbl-count');
  $('lblRate').textContent = t('lbl-rate');
  $('lblBits').textContent = t('lbl-bits');
  $('traceFilter').placeholder = t('hint-filter');
  $('lblCh').textContent = t('lbl-ch');
  $('lblChStat').textContent = t('lbl-ch');
  $('multiBtn').textContent = t('btn-connect-channels');
  $('multiIfaces').placeholder = t('hint-channels');
  $('stimCh').placeholder = t('lbl-ch');
  $('sigHead').textContent = t('sig-head');
  $('adaptersHead').textContent = t('ad-iface-head');
  $('adDbcHead').textContent = t('ad-dbc-head');
  $('adRecHead').textContent = t('ad-rec-head');
  $('poolNote').textContent = 'row pool ' + POOL + ' · cursor poll ' + POLL_LIMIT + '/' + POLL_MS + 'ms';
  $('sigMeta').textContent = 'point ring ' + SIG_POINTS + ' · sample ' + SIG_POLL_MS + 'ms';
  document.title = t('app-name');
  applyDbc(results[2]);
  var interfaces = results[3];
  applyInterfaces(interfaces && interfaces.ok ? interfaces.interfaces : null);
  // A recorder left running (e.g. the window reopened) is honest state —
  // adopt it so the button and the status agree with the engine.
  var logState = results[4];
  if (logState && logState.recording) recording = true;
  if (interfaces && interfaces.ok && interfaces.interfaces.length
      && interfaces.interfaces[0].connected) {
    setStatus(t('phrase-connected'));
  } else {
    setStatus(t('status-idle'));
  }
  setControls();
  var bootView = bootViewRequested();
  if (bootView) setView(bootView);
  if (bootConnectRequested()) {
    var n = bootChannelsRequested();
    if (n) {
      glaze.api.busConnectChannels({
          ifaces: new Array(n).fill('virtual').join(','), lang: lang })
        .then(function (resp) {
          if (!resp.ok) { setStatus(resp.error, resp.detail); return; }
          adoptRunning(resp, resp.phrase);
        })
        .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
    } else {
      $('connectBtn').click();
    }
  }
}).catch(function (e) {
  setStatus(t('err-unexpected'), String(e));
});

// ---- 1 s metrics ---------------------------------------------------------------
setInterval(function () {
  // The engine's own pushed counter is the bus-rate truth (it rides every
  // poll response); the window delta avoids double-counting client-side.
  if (lastStats) {
    $('mBus').textContent = Math.max(0, lastStats.pushed - lastBusPushed);
    lastBusPushed = lastStats.pushed;
  }
  $('mRendered').textContent = renderedWindow;
  $('mCommit').textContent = commitTicks;
  $('mSkipped').textContent = skippedTotal;
  $('mTrimmed').textContent = trimmed;
  $('mFiltered').textContent = filtered;
  renderedWindow = 0;
  commitTicks = 0;
}, 1000);
