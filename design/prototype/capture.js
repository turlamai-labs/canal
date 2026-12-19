// Offline design fixture. Each Rx message carries a little-endian unsigned
// physical sample in bytes 0..1 and a rolling 4-bit counter in byte 2.
const $ = (id) => document.getElementById(id);
const hex = (n) => n.toString(16).toUpperCase().padStart(2, "0");
const seconds = (t) => (t / 1000).toFixed(3);
const tracks = [
  {
    id: "180",
    name: "MotorStatus",
    signal: "Motor speed",
    unit: "rpm",
    max: 6000,
    scale: 1,
    color: "var(--speed)",
  },
  {
    id: "220",
    name: "DriveDemand",
    signal: "Torque request",
    unit: "Nm",
    max: 240,
    scale: 0.1,
    color: "var(--torque)",
  },
  {
    id: "312",
    name: "BatteryState",
    signal: "DC voltage",
    unit: "V",
    max: 420,
    min: 340,
    scale: 0.1,
    color: "var(--accent)",
  },
];
const frames = [];
const period = 20;
for (let i = 0; i < tracks.length; i++) {
  const track = tracks[i];
  track.frames = [];
  for (let t = i * 5; t <= 6000; t += period) {
    if (i === 0 && t >= 3600 && t < 3780) continue;
    const s = t / 1000;
    const ramp = (a, b) => Math.max(0, Math.min(1, (s - a) / (b - a)));
    const load =
      ramp(0.25, 1.5) -
      0.48 * ramp(1.8, 2.3) +
      0.45 * ramp(2.7, 3.1) -
      0.85 * ramp(3.6, 3.68) +
      0.55 * ramp(4, 4.5) -
      0.6 * ramp(5.1, 5.7);
    const sample = [
      750 +
        3600 * ramp(0.4, 2.1) +
        760 * ramp(2.4, 3.5) -
        2600 * ramp(3.6, 4.15) +
        950 * ramp(4.2, 4.9) -
        2400 * ramp(5, 6) +
        65 * Math.sin(s * 15),
      15 + 190 * load + 6 * Math.sin(22 * s),
      407 - 46 * load + 2 * Math.cos(39 * s) + 1.2 * Math.sin(89 * s),
    ][i];
    const raw = Math.round(sample / track.scale);
    const bytes = [
      raw & 255,
      raw >> 8,
      Math.floor(t / period) % 16,
      0,
      0,
      0,
      0,
      0,
    ].map(hex);
    const previous = track.frames.at(-1);
    const frame = {
      t,
      track,
      bytes,
      previous,
      cycle: previous ? t - previous.t : null,
    };
    track.frames.push(frame);
    frames.push(frame);
  }
}
frames.sort((a, b) => a.t - b.t);
const fault = frames.find((f) => f.cycle > period);
const rawOf = (f) => parseInt(f.bytes[1] + f.bytes[0], 16);
const value = (f) =>
  (rawOf(f) * f.track.scale).toFixed(f.track.scale === 1 ? 0 : 1) +
  " " +
  f.track.unit;
const paths = {
  theme: "M12 3a9 9 0 1 0 9 9A9 9 0 0 1 12 3Z",
  play: "M6 4l13 8-13 8Z",
  pause: "M8 4v16M16 4v16",
  save: "M12 3v12m-5-5 5 5 5-5M4 16v5h16v-5",
  event: "M12 3 2 21h20ZM12 9v5m0 3v.5",
};
const icon = (k) =>
  `<svg width="16" height="16" viewBox="0 0 24 24" aria-hidden="true" stroke="currentColor" stroke-width="2" stroke-linejoin="round" stroke-linecap="round" fill="none"><path d="${paths[k]}"/></svg>`;
for (const k of ["theme", "save", "event"])
  $(k).insertAdjacentHTML("afterbegin", icon(k));
const themeKey = "canal-prototype-theme";
try {
  document.documentElement.dataset.theme =
    localStorage.getItem(themeKey) || "dark";
} catch {}
$("theme").onclick = () => {
  const root = document.documentElement;
  root.dataset.theme = root.dataset.theme === "light" ? "dark" : "light";
  try {
    localStorage.setItem(themeKey, root.dataset.theme);
  } catch {}
};

let current = fault,
  reference = fault.previous.t,
  visible = frames,
  span = 6000,
  start = 0,
  timer;
const x = (t) => (1200 * (t - start)) / span;
function plot() {
  const left = x(fault.previous.t + period),
    right = x(fault.t);
  let svg = `<rect x="${left}" width="${right - left}" height="300" fill="var(--warning)" opacity=".1"/>`;
  for (let i = 0; i <= 24; i++) {
    svg += `<path d="M${i * 50} 0v300" stroke="var(--border)" opacity="${i % 4 ? 0.4 : 1}"/>`;
  }
  tracks.forEach((track, i) => {
    let d = "";
    for (const f of track.frames) {
      const min = track.min || 0;
      const y =
        i * 100 +
        93 -
        (86 * (rawOf(f) * track.scale - min)) / (track.max - min);
      d += (f.cycle === period ? "L" : "M") + x(f.t) + " " + y.toFixed(2);
    }
    svg += `<path d="M0 ${i * 100}h1200" stroke="var(--border)"/><path d="${d}" stroke="${track.color}" fill="none" stroke-width="2" vector-effect="non-scaling-stroke"/>`;
  });
  $("plot").querySelector("svg").innerHTML = svg;
  $("ticks").innerHTML = Array.from(
    { length: 7 },
    (_, i) => `<span>${seconds(start + (i * span) / 6)}s</span>`,
  ).join("");
  $("span").textContent = seconds(span) + "s";
  $("out").disabled = $("fit").disabled = span === 6000;
  $("in").disabled = span === 750;
}
function center() {
  start = Math.max(0, Math.min(6000 - span, current.t - span / 2));
  plot();
}
function atCursor(track, t) {
  const last = track.frames.findLast((v) => v.t <= t);
  return last && t - last.t < period ? last : null;
}
function inspect(f) {
  const { track, bytes, previous, cycle } = f;
  const a = atCursor(track, reference);
  const change = a ? (rawOf(f) - rawOf(a)) * track.scale : null;
  const diff = a
    ? (change > 0 ? "+" : "") +
      change.toFixed(track.scale === 1 ? 0 : 1) +
      " " +
      track.unit
    : "—";
  $("detail").innerHTML =
    `<article><h2>${track.name}</h2><code>0x${track.id} · Rx · DLC 8</code>
 <div class="line">Timestamp <code>${seconds(f.t)} s</code></div>
 <div class="line">Cycle / nominal <code class="${cycle > period ? "warn" : ""}">${cycle ?? "—"} / ${period} ms</code></div>
 ${cycle > period ? `<small class="warn">${cycle / period - 1} expected frames absent · ${seconds(previous.t)}–${seconds(f.t)} s</small>` : ""}</article>
 <article><h3>Payload · hex</h3><div class="bytes">${bytes.map((v, i) => `<code class="${previous && previous.bytes[i] !== v ? "changed" : ""}">${v}</code>`).join("")}</div>
 <small>${previous ? "Underlined bytes changed since " + seconds(previous.t) + " s" : "First sample for this ID"}</small></article>
 <article><h3>Signal decode</h3><div class="line">${track.signal}<span class="value" style="color:${track.color}">${value(f)}</span></div>
 <small>Bits 0–15 · unsigned · Intel</small><code>0x${bytes[1] + bytes[0]} × ${track.scale} + 0</code>
 <div class="line">Counter · bits 16–19 <code>${parseInt(bytes[2], 16)}</code></div></article>
 <article><h3>Reference A</h3><code>${seconds(reference)} s</code><div class="line">${track.signal} at A <code>${a ? value(a) : "—"}</code></div>
 <div class="line">Change B−A <code>${diff}</code></div>
 <small>${a ? "Sample at " + seconds(a.t) + " s" : "No recent sample at A"}</small></article>`;
}
function select(f) {
  if (!f) return;
  current = f;
  if (f.t < start || f.t > start + span) center();
  for (const [id, t] of [
    ["a", reference],
    ["b", f.t],
  ]) {
    $(id).hidden = x(t) < 0 || x(t) > 1200;
    $(id).style.left = x(t) / 12 + "%";
  }
  $("plot").setAttribute("aria-valuenow", f.t);
  $("clock").textContent = seconds(f.t) + " s";
  $("delta").textContent =
    "B−A " + (f.t >= reference ? "+" : "") + (f.t - reference) + " ms";
  tracks.forEach((track, i) => {
    const last = atCursor(track, f.t);
    $("legend").children[i].querySelector("code").textContent = last
      ? value(last)
      : "—";
  });
  inspect(f);
  $("rows")
    .querySelector("[aria-selected=true]")
    ?.setAttribute("aria-selected", "false");
  const row = $("f" + f.t);
  if (row) {
    row.setAttribute("aria-selected", "true");
    $("rows").setAttribute("aria-activedescendant", row.id);
    $("rows").scrollTop =
      row.offsetTop - ($("rows").clientHeight - row.offsetHeight) / 2;
  }
}
function stop() {
  clearInterval(timer);
  timer = null;
  $("play").innerHTML = icon("play") + "Replay";
}
function refresh(query) {
  stop();
  $("filter").value = query;
  visible = frames.filter((f) =>
    ("0x" + f.track.id + " " + f.track.name + " " + f.bytes.join(" "))
      .toLowerCase()
      .includes(query.toLowerCase().trim()),
  );
  $("count").textContent = visible.length + " / " + frames.length;
  $("rows").removeAttribute("aria-activedescendant");
  $("rows").innerHTML =
    `<div class="data" role="presentation"><span>Time (s)</span><span>ID (hex)</span><span>Message</span><span>Cycle ms</span><span>DLC</span><span>Data (hex)</span></div>` +
    visible
      .map(
        (f) =>
          `<div class="data" id="f${f.t}" role="option" aria-selected="false"><span>${seconds(f.t)}</span><span style="color:${f.track.color}">${f.track.id}</span><span>${f.track.name}</span><span class="${f.cycle > period ? "warn" : ""}">${f.cycle ?? "—"}</span><span>8</span><span>${f.bytes.join(" ")}</span></div>`,
      )
      .join("");
  if (!visible.length)
    $("rows").insertAdjacentHTML(
      "beforeend",
      "<article>No frames match. Clear the filter to restore the trace. Inspection stays pinned.</article>",
    );
  $("play").disabled = $("save").disabled = !visible.length;
  select(nearest(current.t));
}
function nearest(t, list = visible) {
  return list.reduce(
    (best, f) => (!best || Math.abs(f.t - t) < Math.abs(best.t - t) ? f : best),
    null,
  );
}
function seek(t) {
  stop();
  select(nearest(t));
}
function step(n) {
  stop();
  select(visible[visible.indexOf(current) + n]);
}
$("legend").innerHTML = tracks
  .map(
    (track) =>
      `<button title="Filter 0x${track.id}"><span>${track.signal}</span><code style="color:${track.color}"></code><small>${track.min || 0}–${track.max} ${track.unit}</small></button>`,
  )
  .join("");
tracks.forEach(
  (track, i) =>
    ($("legend").children[i].onclick = () => refresh("0x" + track.id)),
);
$("rows").onclick = (e) => {
  const row = e.target.closest("[role=option]");
  if (row) seek(Number(row.id.slice(1)));
};
$("plot").onpointerdown = (e) => {
  $("plot").setPointerCapture(e.pointerId);
  scrub(e);
};
function scrub(e) {
  const rect = $("plot").getBoundingClientRect();
  seek(
    start +
      span * Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width)),
  );
}
$("plot").onpointermove = (e) => {
  if ($("plot").hasPointerCapture(e.pointerId)) scrub(e);
};
$("filter").oninput = (e) => refresh(e.target.value);
$("clear").onclick = () => refresh("");
$("isolate").onclick = () => refresh("0x" + current.track.id);
$("event").onclick = () => {
  refresh("");
  reference = fault.previous.t;
  select(fault);
  center();
};
$("pin").onclick = () => {
  reference = current.t;
  select(current);
};
$("in").onclick = () => {
  span /= 2;
  center();
  select(current);
};
$("out").onclick = () => {
  span *= 2;
  center();
  select(current);
};
$("fit").onclick = () => {
  span = 6000;
  center();
  select(current);
};
$("play").onclick = () => {
  if (timer) return stop();
  if (current === visible.at(-1)) select(visible[0]);
  let clock = current.t,
    then = performance.now();
  $("play").innerHTML = icon("pause") + "Pause";
  timer = setInterval(() => {
    const now = performance.now();
    clock += (now - then) * parseFloat($("rate").value);
    then = now;
    const f = visible.findLast((v) => v.t <= clock);
    if (current !== f) select(f);
    if (f === visible.at(-1)) stop();
  }, 40);
};
$("save").onclick = () => {
  const data = {
    fixture: "synthetic-drive-v1",
    referenceMs: reference,
    cursorMs: current.t,
    filter: $("filter").value,
    frames: visible.map((f) => ({
      ms: f.t,
      id: "0x" + f.track.id,
      hex: f.bytes.join(" "),
      cycleMs: f.cycle,
      signal: f.track.signal,
      value: value(f),
    })),
  };
  const link = document.createElement("a");
  link.href = URL.createObjectURL(
    new Blob([JSON.stringify(data, null, 2)], { type: "application/json" }),
  );
  link.download = "canal-capture.json";
  link.click();
  setTimeout(() => URL.revokeObjectURL(link.href), 1000);
};
document.addEventListener("keydown", (e) => {
  if (e.ctrlKey || e.metaKey || e.altKey || e.target.matches?.("input,select"))
    return;
  if (e.key === "/") $("filter").focus();
  else if (e.key === " " && !e.target.matches?.("button")) $("play").click();
  else if (e.key === "ArrowRight" || e.key === "ArrowDown") step(1);
  else if (e.key === "ArrowLeft" || e.key === "ArrowUp") step(-1);
  else return;
  e.preventDefault();
});
plot();
refresh("");
