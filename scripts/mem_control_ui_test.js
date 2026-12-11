#!/usr/bin/env node
// Headless render test for modules/mem-control/webroot/index.html (v2.1.7).
//
// The WebUI is a single static page with an inline IIFE; there is no framework
// and no build step, so the cheapest way to keep it honest is to run its own
// render() against a real status JSON with a tiny DOM stub.  This catches the
// failure mode the v2.1.6 UI already suffered from: a render path that reads an
// element id which does not exist, or prints undefined/NaN into a metric.
//
// Usage:
//   node scripts/mem_control_ui_test.js <index.html> <status.json> [<status2.json> ...]
//
// Exits 0 when every assertion passes, 1 otherwise.  Prints one line per
// failure so the caller (scripts/mem_control_selftest.sh) can show it.

"use strict";

const fs = require("fs");
const path = require("path");
const vm = require("vm");

function fail(msg) {
  console.error("FAIL ui: " + msg);
  process.exitCode = 1;
}

function makeEl(id) {
  const classes = new Set();
  const el = {
    id: id,
    textContent: "",
    innerHTML: "",
    className: "",
    value: "",
    checked: false,
    disabled: false,
    style: {},
    dataset: {},
    children: [],
    classList: {
      add(c) {
        classes.add(c);
      },
      remove(c) {
        classes.delete(c);
      },
      toggle(c, on) {
        const want = on === undefined ? !classes.has(c) : !!on;
        if (want) classes.add(c);
        else classes.delete(c);
        return want;
      },
      contains(c) {
        return classes.has(c);
      },
    },
    addEventListener() {},
    removeEventListener() {},
    appendChild(c) {
      el.children.push(c);
    },
    removeChild() {},
    setAttribute() {},
    getAttribute() {
      return null;
    },
    querySelector() {
      return null;
    },
    querySelectorAll() {
      return [];
    },
    focus() {},
    click() {},
  };
  return el;
}

function makeDom() {
  const els = new Map();
  const document = {
    getElementById(id) {
      if (!els.has(id)) {
        const el = makeEl(id);
        el.classList._owner = el;
        els.set(id, el);
      }
      return els.get(id);
    },
    querySelectorAll() {
      return [];
    },
    createElement(tag) {
      return makeEl(tag);
    },
    addEventListener() {},
    removeEventListener() {},
    body: makeEl("body"),
    documentElement: makeEl("html"),
  };
  const window = {
    addEventListener() {},
    removeEventListener() {},
    ksu: undefined,
    confirm() {
      return true;
    },
  };
  return { document: document, window: window, els: els };
}

function text(dom, id) {
  const el = dom.document.getElementById(id);
  return el ? String(el.textContent) : "<missing element " + id + ">";
}

function extractScript(html) {
  // The page has exactly one <script> block: the inline IIFE, last in the file.
  const open = html.lastIndexOf("<script>");
  const close = html.lastIndexOf("</script>");
  if (open < 0 || close < 0 || close < open) throw new Error("no <script> block found");
  return {
    code: html.slice(open + "<script>".length, close),
    bytes: Buffer.byteLength(html.slice(open + "<script>".length, close), "utf8"),
  };
}

function load(htmlPath) {
  const html = fs.readFileSync(htmlPath, "utf8");
  const script = extractScript(html);
  // Mark every metric that must never leak a JS error into the page.
  const exportMarker = "  __tj = { render, renderStats, renderRatio, renderRecomp, fmtBytes, fmtRatio, fmtSignedBytes, fmtAgo, fmtDuration };\n";
  const marker = "})();";
  const at = script.code.lastIndexOf(marker);
  if (at < 0) throw new Error("IIFE tail not found");
  const code = script.code.slice(0, at) + exportMarker + script.code.slice(at);
  const dom = makeDom();
  const sandbox = {
    console: console,
    setTimeout: setTimeout,
    clearTimeout: clearTimeout,
    Promise: Promise,
    JSON: JSON,
    Math: Math,
    Number: Number,
    String: String,
    parseInt: parseInt,
    parseFloat: parseFloat,
    isFinite: isFinite,
    Date: Date,
    document: dom.document,
    window: dom.window,
    __tj: null,
  };
  sandbox.globalThis = sandbox;
  vm.createContext(sandbox);
  vm.runInContext(code, sandbox, { filename: "index.html<script>" });
  if (!sandbox.__tj) throw new Error("test hooks not exported");
  return { tj: sandbox.__tj, dom: dom, bytes: script.bytes };
}

function assertEq(label, actual, expected) {
  if (actual !== expected) fail(label + ": got " + JSON.stringify(actual) + ", want " + JSON.stringify(expected));
}

function checkNoGarbage(ctx, name) {
  for (const [id, el] of ctx.dom.els) {
    const s = String(el.textContent);
    if (/undefined|NaN|Infinity|\[object/.test(s)) fail(name + ": element #" + id + " contains " + JSON.stringify(s));
  }
}

function main() {
  const args = process.argv.slice(2);
  if (args.length < 2) {
    console.error("usage: node scripts/mem_control_ui_test.js <index.html> <status.json> [...]");
    process.exit(2);
  }
  const htmlPath = args[0];
  const ctx = load(htmlPath);
  const tj = ctx.tj;
  console.log("ui-test: script " + ctx.bytes + " bytes");

  // ---- formatting contract ------------------------------------------------
  assertEq("fmtBytes(0)", tj.fmtBytes(0), "0 B");
  assertEq("fmtBytes(1023)", tj.fmtBytes(1023), "1023 B");
  assertEq("fmtBytes(1024)", tj.fmtBytes(1024), "1 KiB");
  assertEq("fmtBytes(2048)", tj.fmtBytes(2048), "2 KiB");
  assertEq("fmtBytes(99 MiB)", tj.fmtBytes(99 * 1048576), "99 MiB");
  assertEq("fmtBytes(100 MiB)", tj.fmtBytes(100 * 1048576), "0.10 GiB");
  assertEq("fmtBytes(1 GiB)", tj.fmtBytes(1073741824), "1.00 GiB");
  assertEq("fmtBytes(-5.2 MiB)", tj.fmtBytes(-5470876), "-5 MiB");
  assertEq("fmtBytes(null)", tj.fmtBytes(null), "--");
  assertEq("fmtBytes(undefined)", tj.fmtBytes(undefined), "--");
  assertEq("fmtRatio(2.8094)", tj.fmtRatio(2.8094), "×2.81");
  assertEq("fmtRatio(0)", tj.fmtRatio(0), "--");
  assertEq("fmtRatio(null)", tj.fmtRatio(null), "--");
  assertEq("fmtSignedBytes(0)", tj.fmtSignedBytes(0), "0 B");
  assertEq("fmtSignedBytes(-5470876)", tj.fmtSignedBytes(-5470876), "-5 MiB");
  assertEq("fmtSignedBytes(1234)", tj.fmtSignedBytes(1234), "+1 KiB");
  assertEq("fmtAgo(-1)", tj.fmtAgo(-1), "--");
  assertEq("fmtAgo(72)", tj.fmtAgo(72), "1 分钟前");
  assertEq("fmtAgo(7200)", tj.fmtAgo(7200), "2.0 小时前");

  // ---- empty status: every metric must be "--", never undefined ----------
  tj.render({});
  for (const id of ["zmOrig", "zmCompr", "zmRatio", "zmUsed", "zmMemRatio", "zmSaved"]) {
    assertEq("empty #" + id, text(ctx.dom, id), "--");
  }
  assertEq("empty ratioBadge", text(ctx.dom, "ratioBadge"), "未启用");
  if (!ctx.dom.document.getElementById("recompStatsBox").classList.contains("hidden")) {
    fail("empty: dual-compression block must stay hidden without a secondary compressor");
  }
  checkNoGarbage(ctx, "empty");

  // ---- every supplied status JSON -----------------------------------------
  for (const statusPath of args.slice(1)) {
    const name = path.basename(statusPath);
    const st = JSON.parse(fs.readFileSync(statusPath, "utf8"));
    tj.render(st);
    const zr = st.zram || {};
    const cfg = st.config || {};
    if (Number(zr.present) === 1 && Number(zr.orig_data_size) > 0) {
      const orig = Number(zr.orig_data_size);
      const compr = Number(zr.compr_data_size);
      const used = Number(zr.mem_used_total);
      const ratio = (orig / compr).toFixed(2);
      const memRatio = (orig / used).toFixed(2);
      assertEq(name + " #zmRatio", text(ctx.dom, "zmRatio"), "×" + ratio);
      assertEq(name + " #zmMemRatio", text(ctx.dom, "zmMemRatio"), "×" + memRatio);
      assertEq(name + " #zmSaved", text(ctx.dom, "zmSaved"), tj.fmtBytes(Math.max(0, orig - used)));
      assertEq(name + " #zmOrig", text(ctx.dom, "zmOrig"), tj.fmtBytes(orig));
      assertEq(name + " #zmCompr", text(ctx.dom, "zmCompr"), tj.fmtBytes(compr));
      assertEq(name + " #zmUsed", text(ctx.dom, "zmUsed"), tj.fmtBytes(used));
      if (!/^×\d+\.\d\d$/.test(text(ctx.dom, "zmRatio"))) fail(name + ": ratio format is not ×N.NN");
    }
    const secondary = (st.zram && st.zram.recomp && st.zram.recomp.secondary) || cfg.zram_algo2 || zr.secondary_active || "";
    const hidden = ctx.dom.document.getElementById("recompStatsBox").classList.contains("hidden");
    if (secondary && hidden) fail(name + ": dual-compression block hidden although a secondary compressor is configured");
    if (!secondary && !hidden) fail(name + ": dual-compression block visible without a secondary compressor");
    if (secondary) {
      assertEq(name + " #rsAlgo", text(ctx.dom, "rsAlgo"), secondary);
      for (const id of ["rsPrio", "rsIdle", "rsThresh", "rsInterval", "rsPasses", "rsEffective", "rsNet"]) {
        if (text(ctx.dom, id) === "--" && id.startsWith("rsPrio") === false) {
          // counters may be "--" on a v2.1.6 status (no recomp block); config
          // fields must always have a value.
          if (["rsIdle", "rsThresh", "rsInterval", "rsPrio"].includes(id)) fail(name + ": #" + id + " should be numeric");
        }
      }
    }
    checkNoGarbage(ctx, name);
  }

  // ---- v2.1.7 recomp accounting, synthetic -------------------------------
  const st = {
    ok: true,
    zram: {
      present: 1,
      active: "lz4kd",
      orig_data_size: 11431452672,
      compr_data_size: 4069749205,
      mem_used_total: 4409094144,
      ratio: 2.81,
      mem_ratio: 2.59,
      overhead_bytes: 339344939,
      saved_bytes: 7022358528,
      compr_saved_bytes: 7361700467,
      secondary_active: "zstd",
      secondary_active_prio: 1,
      daemon_running: 1,
      recomp: {
        secondary: "zstd",
        prio: 1,
        idle: 1800,
        thresh: 2048,
        interval: 900,
        passes: 12,
        effective_passes: 12,
        effective_saved_compr_bytes: 450971566,
        effective_saved_mem_bytes: 450971566,
        last_delta_orig: 0,
        last_delta_compr: -5470876,
        last_delta_mem: -5566276,
        last_net_bytes: -5566276,
        last_pass_ago_s: 72,
        last_asleep_s: 900,
        last_dur_s: 3.42,
        last_reason: "deadline",
      },
    },
    config: { zram_algo2: "zstd", recomp_idle: 1800, recomp_thresh: 2048, recomp_interval: 900 },
  };
  tj.render(st);
  assertEq("v217 #rsPasses", text(ctx.dom, "rsPasses"), "12 次");
  assertEq("v217 #rsEffective", text(ctx.dom, "rsEffective"), "0.42 GiB");
  if (!/粗筛：压缩后下降且当场占用不升（12 轮）/.test(text(ctx.dom, "rsEffectiveSub"))) {
    fail("v217: effective sub label = " + JSON.stringify(text(ctx.dom, "rsEffectiveSub")));
  }
  assertEq("v217 #rsNet", text(ctx.dom, "rsNet"), "-5 MiB（净省）");
  assertEq("v217 #rsDOrig", text(ctx.dom, "rsDOrig"), "0 B");
  assertEq("v217 #rsDCompr", text(ctx.dom, "rsDCompr"), "-5 MiB");
  assertEq("v217 #rsDMem", text(ctx.dom, "rsDMem"), "-5 MiB");
  assertEq("v217 #rsLastPass", text(ctx.dom, "rsLastPass"), "上次压缩 1 分钟前");
  assertEq("v217 #rsAsleep", text(ctx.dom, "rsAsleep"), "睡眠 15m");
  assertEq("v217 #rsDur", text(ctx.dom, "rsDur"), "耗时 3.4s");
  assertEq("v217 #rsReason", text(ctx.dom, "rsReason"), "触发 到期即跑");
  // A round that grew memory must be labelled 净增 and coloured amber.
  st.zram.recomp.last_delta_mem = 8388608;
  st.zram.recomp.last_net_bytes = 8388608;
  tj.render(st);
  assertEq("v217 net-grow #rsNet", text(ctx.dom, "rsNet"), "+8 MiB（净增）");
  // v2.1.8: the second post-pass sample is shown next to the pass numbers.
  st.zram.recomp.settle_passes = 12;
  st.zram.recomp.settle_saved_mem_bytes = 0;
  st.zram.recomp.last_settle_mem_bytes = -115000000;
  st.zram.recomp.last_settle_after_s = 91;
  st.zram.recomp.last_settle_huge_pages = -12000;
  st.zram.recomp.last_settle_huge_compr_bytes = -15000000;
  st.zram.recomp.last_settle_same_pages = 777;
  st.zram.recomp.settle_pending = 0;
  tj.render(st);
  assertEq("v218 #rsSettleHuge", text(ctx.dom, "rsSettleHuge"), "-12000 页");
  assertEq("v218 #rsSettleHugeSize", text(ctx.dom, "rsSettleHugeSize"),
    tj.fmtSignedBytes(-15000000));
  assertEq("v218 #rsSettleSame", text(ctx.dom, "rsSettleSame"), "+777 页");
  assertEq("v218 #rsSettle", text(ctx.dom, "rsSettle"),
    tj.fmtSignedBytes(-115000000) + "（净省）");
  assertEq("v218 #rsSettleAfter", text(ctx.dom, "rsSettleAfter"), "补采于 pass 后 91 s");
  st.zram.recomp.settle_pending = 1;
  tj.render(st);
  assertEq("v218 pending #rsSettle", text(ctx.dom, "rsSettle"), "补采中…");
  // A page that predates the settle fields must not print garbage.
  delete st.zram.recomp.settle_passes;
  delete st.zram.recomp.last_settle_mem_bytes;
  delete st.zram.recomp.last_settle_after_s;
  delete st.zram.recomp.settle_pending;
  delete st.zram.recomp.last_settle_huge_pages;
  delete st.zram.recomp.last_settle_huge_compr_bytes;
  delete st.zram.recomp.last_settle_same_pages;
  tj.render(st);
  assertEq("v218 absent #rsSettle", text(ctx.dom, "rsSettle"), "--");
  assertEq("v218 absent #rsSettleHuge", text(ctx.dom, "rsSettleHuge"), "--");

  // No secondary compressor -> hidden.
  delete st.config.zram_algo2;
  delete st.zram.secondary_active;
  st.zram.recomp.secondary = "";
  tj.render(st);
  if (!ctx.dom.document.getElementById("recompStatsBox").classList.contains("hidden")) {
    fail("v217: block must hide when recomp.secondary is empty and no secondary is active");
  }

  checkNoGarbage(ctx, "synthetic");
  console.log("ui-test: " + (process.exitCode ? "FAILED" : "all assertions passed"));
}

try {
  main();
} catch (e) {
  console.error("FAIL ui: " + (e && e.stack ? e.stack : e));
  process.exit(1);
}
