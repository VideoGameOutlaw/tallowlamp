// Replays execution traces recorded by the native engine. No Lua runs in the browser.
"use strict";

const $ = (id) => document.getElementById(id);
const state = { trace: null, step: 0, timer: null, srcLines: [], baseDepth: 0, gcLog: [] };

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
}

async function loadIndex() {
  const list = await (await fetch("traces/index.json")).json();
  const sel = $("example");
  for (const ex of list) {
    const o = el("option", "", ex.name);
    o.value = ex.name;
    o.dataset.title = ex.title;
    sel.appendChild(o);
  }
  sel.addEventListener("change", () => loadTrace(sel.value));
  await loadTrace(list[0].name);
}

async function loadTrace(name) {
  stop();
  const t = await (await fetch(`traces/${name}.json`)).json();
  // The program's standard output is also saved next to the trace; use it if the trace lacks it.
  if (!t.output) t.output = await (await fetch(`traces/${name}.txt`)).text();
  state.trace = t;
  state.srcLines = t.source.replace(/\n$/, "").split("\n");
  state.baseDepth = t.steps.length ? Math.min(...t.steps.map((s) => s[3])) : 0;
  // Collector events in order, with the step at which each was seen.
  state.gcLog = [];
  t.steps.forEach((s, i) => { if (s[5]) state.gcLog.push([i, s[5]]); });
  const opt = $("example").selectedOptions[0];
  $("about").textContent = opt ? opt.dataset.title : "";
  const src = $("source");
  src.textContent = "";
  state.srcLines.forEach((line, i) => {
    const li = el("li");
    li.appendChild(el("span", "n", String(i + 1)));
    li.appendChild(el("span", "t", line || " "));
    src.appendChild(li);
  });
  const slider = $("step");
  slider.max = String(Math.max(t.steps.length - 1, 0));
  state.shownProto = -1;
  show(0);
  document.querySelector("main").dataset.example = name;
}

function renderBytecode(pi) {
  const p = state.trace.protos[pi];
  const bc = $("bytecode");
  bc.textContent = "";
  p.code.forEach(([op, ops, cm], i) => {
    const li = el("li");
    li.appendChild(el("span", "n", String(i + 1)));
    const t = el("span", "t");
    t.appendChild(el("span", "op", op));
    t.appendChild(document.createTextNode(" " + ops));
    if (cm) t.appendChild(el("span", "cm", "  ; " + cm));
    li.appendChild(t);
    bc.appendChild(li);
  });
  $("fname").textContent = p.line === 0 ? "(main chunk)" : `(${p.name}, line ${p.line})`;
  state.shownProto = pi;
}

function highlight(list, idx) {
  const prev = list.querySelector(".cur");
  if (prev) prev.classList.remove("cur");
  const li = list.children[idx];
  if (!li) return;
  li.classList.add("cur");
  const top = li.offsetTop - list.offsetTop;
  if (top < list.scrollTop || top > list.scrollTop + list.clientHeight - 24) {
    list.scrollTop = Math.max(0, top - list.clientHeight / 3);
  }
}

function show(i) {
  const t = state.trace;
  if (!t || !t.steps.length) return;
  i = Math.max(0, Math.min(i, t.steps.length - 1));
  state.step = i;
  const [pi, pc, line, depth, regs, , outLen] = t.steps[i];
  if (pi !== state.shownProto) renderBytecode(pi);
  highlight($("source"), line - 1);
  highlight($("bytecode"), pc);
  $("step").value = String(i);
  $("status").textContent = `Step ${i + 1} of ${t.steps.length}`;
  $("depth").textContent = `call depth ${depth - state.baseDepth + 1}`;

  const locals = t.protos[pi].locals;
  const prev = i > 0 && t.steps[i - 1][0] === pi ? t.steps[i - 1][4] : null;
  const body = $("regs").tBodies[0];
  body.textContent = "";
  regs.forEach((v, r) => {
    const live = locals.find(([, reg, s, e]) => reg === r && s <= pc && (e < 0 || pc < e));
    const tr = el("tr", prev && prev[r] !== v ? "changed" : "");
    tr.appendChild(el("td", "", "R" + r));
    tr.appendChild(el("td", "", live ? live[0] : ""));
    tr.appendChild(el("td", "", v));
    body.appendChild(tr);
  });

  // Output is a byte count into the recorded output; slicing UTF-8 bytes keeps multi-byte text intact.
  const bytes = new TextEncoder().encode(t.output);
  // The last recorded step is the final return; by then the program has written everything.
  const end = i === t.steps.length - 1 ? bytes.length : outLen;
  const text = new TextDecoder().decode(bytes.slice(0, end));
  $("output").textContent = text;
  $("output").dataset.empty = text ? "" : "nothing printed yet";

  const gc = $("gc");
  gc.textContent = "";
  const seen = state.gcLog.filter(([s]) => s <= i);
  if (!seen.length) gc.appendChild(el("li", "", "no collection yet"));
  for (const [s, msg] of seen) {
    for (const part of msg.split("; ")) gc.appendChild(el("li", s === i ? "now" : "", `step ${s + 1}: ${part}`));
  }
}

function stop() {
  if (state.timer) clearInterval(state.timer);
  state.timer = null;
  $("play").textContent = "Play";
}

function play() {
  if (state.timer) { stop(); return; }
  if (state.step >= state.trace.steps.length - 1) show(0);
  $("play").textContent = "Pause";
  state.timer = setInterval(() => {
    if (state.step >= state.trace.steps.length - 1) { stop(); return; }
    show(state.step + 1);
  }, 120);
}

$("prev").addEventListener("click", () => { stop(); show(state.step - 1); });
$("next").addEventListener("click", () => { stop(); show(state.step + 1); });
$("play").addEventListener("click", play);
$("step").addEventListener("input", (e) => { stop(); show(Number(e.target.value)); });
document.addEventListener("keydown", (e) => {
  if (e.target.tagName === "SELECT" || e.target.tagName === "INPUT") return;
  if (e.key === "ArrowRight") show(state.step + 1);
  if (e.key === "ArrowLeft") show(state.step - 1);
});

// A small candle flame drawn with Canvas 2D; it flickers gently and stops when reduced motion is preferred.
(function flame() {
  const c = $("flame");
  const g = c.getContext("2d");
  const still = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  let t = 0;
  function draw() {
    g.clearRect(0, 0, c.width, c.height);
    const w = 1 + 0.06 * Math.sin(t * 0.9) + 0.04 * Math.sin(t * 2.3);
    const halo = g.createRadialGradient(20, 22, 2, 20, 22, 22);
    halo.addColorStop(0, "rgba(255,190,90,0.45)");
    halo.addColorStop(1, "rgba(255,190,90,0)");
    g.fillStyle = halo;
    g.fillRect(0, 0, 40, 46);
    g.fillStyle = "#e9dcc0";
    g.fillRect(14, 38, 12, 18);
    g.fillStyle = "#3a2a1a";
    g.fillRect(19.4, 33, 1.2, 6);
    const grad = g.createLinearGradient(20, 8, 20, 36);
    grad.addColorStop(0, "#fff4d0");
    grad.addColorStop(0.55, "#f6b04a");
    grad.addColorStop(1, "#c45a1c");
    g.fillStyle = grad;
    g.beginPath();
    g.moveTo(20, 34);
    g.bezierCurveTo(12 * w + 1, 30, 15, 18, 20 + Math.sin(t) * 0.8, 6 / w + 2);
    g.bezierCurveTo(25, 18, 28 / w + 1, 30, 20, 34);
    g.fill();
    t += 0.12;
    if (!still) requestAnimationFrame(draw);
  }
  draw();
})();

loadIndex().catch((e) => { $("status").textContent = "Could not load traces: " + e.message; });
