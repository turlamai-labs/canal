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
    for (var c = 0; c < 5; c++) tr.appendChild(document.createElement('td'));
    tr.addEventListener('click', makeRowSelect(tr));
    fragment.appendChild(tr);
    poolRows.push(tr);
  }
  body.appendChild(fragment);
  poolRows.forEach(function (tr) {
    var cells = tr.children;
    cellWriters.push({
      ts: cells[0], id: cells[1], name: cells[2], dlc: cells[3], data: cells[4]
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
    for (var i = 0; i < take; i++) commitRow(backlog[i]);
    if (take) backlog.splice(0, take);
  }, COMMIT_MS);
}

function commitRow(f) {
  var w = cellWriters[poolCursor];
  w.ts.textContent = Math.round(f.ts);
  w.id.textContent = idText(f.id, f.ext);
  w.name.textContent = idNames[f.id + '|' + (f.ext ? 1 : 0)] || '';
  w.dlc.textContent = f.dlc;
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

$('stopBtn').addEventListener('click', function () {
  glaze.api.busStop({ lang: lang })
    .then(function (resp) {
      if (!resp.ok) { setStatus(resp.error, resp.detail); }
      running = false;
      viewPaused = false;
      stopTimers();
      drainBacklog();
      setControls();
      if (resp && resp.ok) setStatus(resp.phrase);
    })
    .catch(function (e) { setStatus(t('err-unexpected'), String(e)); });
});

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

// ---- database state ---------------------------------------------------------
function applyDbc(dbc) {
  if (!dbc || !dbc.loaded) {
    $('dbcChip').textContent = t('chip-nodbc');
    return;
  }
  $('dbcChip').textContent = dbc.name + ' · ' + dbc.messages + ' msg · '
    + dbc.signals + ' sig · ' + dbc.cycleTimes + ' cyc';
}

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
  $('lblBus').textContent = t('lbl-bus');
  $('lblRendered').textContent = t('lbl-rendered');
  $('lblCommit').textContent = t('lbl-commit');
  $('lblSkipped').textContent = t('lbl-skipped');
  $('lblTrimmed').textContent = t('lbl-trimmed');
  $('lblRing').textContent = t('lbl-ring');
  $('poolNote').textContent = 'row pool ' + POOL + ' · cursor poll ' + POLL_LIMIT + '/' + POLL_MS + 'ms';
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
  if (bootConnectRequested()) {
    $('connectBtn').click();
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
  renderedWindow = 0;
  commitTicks = 0;
}, 1000);
