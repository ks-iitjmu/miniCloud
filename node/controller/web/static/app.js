/* MiniCloud console — single-page app over the controller's JSON API.
   No framework: hash routing, template strings (every value escaped), and a
   per-page refresh timer. Inline styles are avoided because the server's
   Content-Security-Policy forbids them; widths are applied via the CSSOM. */
"use strict";

const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];
const main = $("#main");
let csrf = null;
let refreshTimer = null;
let flavorsCache = null;

// ------------------------------------------------------------------ helpers
function esc(v) {
  return String(v ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}
const pct = (a, b) => (b ? Math.min(100, Math.max(0, (100 * a) / b)) : 0);
const gb = mb => (mb / 1024).toFixed(1);
const fmtTime = t => (t ? esc(String(t).replace("T", " ").replace(/\.\d+/, "").replace(/\+\d\d:\d\d$/, "")) : "");

function applyWidths(root = main) {
  $$("[data-w]", root).forEach(el => { el.style.width = `${el.dataset.w}%`; });
}

function toast(message, kind = "success", ms = 5000) {
  const box = document.createElement("div");
  box.className = `alert ${kind}`;
  box.textContent = message;
  $("#toast").append(box);
  setTimeout(() => box.remove(), ms);
}

async function api(method, path, body) {
  const opts = { method, headers: {}, credentials: "same-origin" };
  if (method !== "GET") opts.headers["X-CSRF-Token"] = csrf || "";
  if (body !== undefined) {
    opts.headers["Content-Type"] = "application/json";
    opts.body = JSON.stringify(body);
  }
  const res = await fetch(path, opts);
  const data = await res.json().catch(() => ({}));
  if (res.status === 401 && path !== "/api/login") {
    showLogin();
    throw new Error("not signed in");
  }
  if (!res.ok) {
    const err = new Error(data.error || `HTTP ${res.status}`);
    err.data = data;
    throw err;
  }
  return data;
}

async function flavors() {
  if (!flavorsCache) flavorsCache = await api("GET", "/api/flavors");
  return flavorsCache;
}

function stateBadge(state) {
  const map = { running: "good", "shut off": "critical", paused: "warning", missing: "critical" };
  const label = { running: "Running", "shut off": "Stopped", paused: "Paused", missing: "Missing" }[state] || state;
  return `<span class="status ${map[state] || ""}">${esc(label)}</span>`;
}

function nodeHealth(e) {
  if (e.metrics.error) return `<span class="status critical">Unreachable</span>`;
  if (e.metrics.cpu_util > 90) return `<span class="status serious">Saturated</span>`;
  return `<span class="status good">Healthy</span>`;
}

function meter(label, valueText, percent, over = false) {
  return `<div class="meter"><div class="row"><span>${esc(label)}</span><b>${esc(valueText)}</b></div>
    <div class="track"><div class="fill${over ? " over" : ""}" data-w="${percent.toFixed(1)}"></div></div></div>`;
}

function scoreBar(parts) {
  if (!parts) return "";
  const seg = k => `<div class="seg ${k}" data-w="${(parts[k] * 100).toFixed(1)}" title="${k}: ${parts[k].toFixed(3)}"></div>`;
  return `<div class="scorebar" title="cpu ${parts.cpu.toFixed(3)} + ram ${parts.ram.toFixed(3)} + latency ${parts.latency.toFixed(3)}">${seg("cpu")}${seg("ram")}${seg("latency")}</div>`;
}
const legend = `<div class="legend"><span><i class="cpu"></i>CPU idle</span><span><i class="ram"></i>RAM unallocated</span><span><i class="latency"></i>Low latency</span></div>`;

function panel(title, body, { actions = "", count = null, flush = false } = {}) {
  return `<section class="panel"><div class="panel-head"><h2>${title}${count !== null ? ` <span class="count">(${esc(count)})</span>` : ""}</h2><span class="grow"></span>${actions}</div>
    ${flush ? body : `<div class="panel-body">${body}</div>`}</section>`;
}

function pageHead(crumb, title, subtitle = "", actions = "") {
  return `<div class="crumbs">MiniCloud › ${esc(crumb)}</div>
    <div class="page-head"><div class="grow"><h1>${esc(title)}</h1>${subtitle ? `<p class="subtitle">${subtitle}</p>` : ""}</div>${actions}</div>`;
}

function loading() {
  main.innerHTML = `<div class="empty"><span class="spinner"></span> Loading…</div>`;
}

function every(ms, fn) {
  clearInterval(refreshTimer);
  refreshTimer = setInterval(() => { if (!document.hidden) fn().catch(() => {}); }, ms);
}

// Per-node scheduler table, used by the launch preview and decision history
function placementTable(nodes, chosen) {
  const rows = nodes.map(e => {
    const m = e.metrics || {};
    const verdict = e.rejected
      ? `<span class="badge critical" title="${esc(e.rejected)}">Rejected</span> <span class="muted">${esc(e.rejected)}</span>`
      : `<span class="badge${e.node === chosen ? " good" : ""}">${e.node === chosen ? "Chosen" : "Passed"}</span>`;
    const facts = m.error ? `<span class="muted">${esc(m.error)}</span>`
      : `<span class="muted nowrap">cpu ${esc(m.cpu_util)}% · ram ${esc(m.mem_alloc_mb)}/${esc(m.mem_total_mb)} MB · ${esc(m.guests)} guests · ${esc(m.latency_ms ?? "-")} ms</span>`;
    return `<tr class="${e.node === chosen ? "selected" : ""}"><td><b>${esc(e.node)}</b></td><td>${facts}</td><td>${verdict}</td>
      <td>${scoreBar(e.parts)}</td><td class="num">${e.score !== undefined ? e.score.toFixed(3) : "—"}</td></tr>`;
  }).join("");
  return `<div class="table-wrap"><table><thead><tr><th>Node</th><th>Metrics at decision time</th><th>Filters</th><th>Weighted score</th><th class="num">Score</th></tr></thead><tbody>${rows}</tbody></table></div>`;
}

// ------------------------------------------------------------------- pages
const pages = {};

pages.dashboard = async () => {
  const d = await api("GET", "/api/overview");
  const nodes = d.nodes.nodes;
  const up = nodes.filter(n => !n.metrics.error);
  const running = d.instances.filter(i => i.state === "running").length;
  const sum = (arr, f) => arr.reduce((a, x) => a + f(x), 0);
  const vAlloc = sum(up, n => n.metrics.vcpus_alloc), vCap = sum(up, n => n.vcpu_cap);
  const rAlloc = sum(up, n => n.metrics.mem_alloc_mb), rCap = sum(up, n => n.ram_capacity_mb);
  const sec = d.security.counts || {};

  const tiles = `<div class="tiles">
    <div class="tile"><div class="label">Instances running</div><div class="value">${running} <small>/ ${d.instances.length}</small></div><div class="hint"><a href="#/instances">View instances</a></div></div>
    <div class="tile"><div class="label">Compute nodes healthy</div><div class="value">${up.length} <small>/ ${nodes.length}</small></div><div class="hint"><a href="#/nodes">View nodes</a></div></div>
    <div class="tile"><div class="label">vCPUs allocated</div><div class="value">${vAlloc} <small>/ ${vCap}</small></div><div class="hint">4× overcommit</div></div>
    <div class="tile"><div class="label">RAM allocated</div><div class="value">${gb(rAlloc)} <small>/ ${gb(rCap)} GB</small></div><div class="hint">after host reserve</div></div>
    <div class="tile"><div class="label">Security events</div><div class="value">${d.security.total}</div><div class="hint">${sec["ssh-fail"] || 0} SSH failures · ${sec.firewall || 0} firewall drops · <a href="#/security">View</a></div></div>
  </div>`;

  const cards = nodes.map(e => {
    const m = e.metrics;
    if (m.error) return panel(esc(e.node), `${nodeHealth(e)}<p class="muted">${esc(m.error)}</p>`);
    return `<section class="panel node-card"><div class="panel-head"><h2>${esc(e.node)}</h2><span class="grow"></span>${nodeHealth(e)}</div><div class="panel-body">
      ${meter("CPU utilisation", `${m.cpu_util}%`, m.cpu_util, m.cpu_util > 90)}
      ${meter("RAM allocated to guests", `${m.mem_alloc_mb} / ${e.ram_capacity_mb} MB`, pct(m.mem_alloc_mb, e.ram_capacity_mb))}
      ${meter("vCPUs allocated", `${m.vcpus_alloc} / ${e.vcpu_cap}`, pct(m.vcpus_alloc, e.vcpu_cap))}
      <dl class="kv mt"><dt>Guests</dt><dd>${m.guests}</dd><dt>RAM free (actual)</dt><dd>${m.mem_avail_mb} MB</dd>
      <dt>Disk free</dt><dd>${m.disk_free_gb} GB</dd><dt>Controller RTT</dt><dd>${m.latency_ms ?? "—"} ms</dd></dl></div></section>`;
  }).join("");

  const decRows = d.decisions.map(x => {
    const scores = x.nodes.map(n => `${esc(n.node)} ${n.score !== undefined ? n.score.toFixed(3) : "✗"}`).join(" · ");
    return `<tr><td class="nowrap">${fmtTime(x.time)}</td><td><b>${esc(x.instance)}</b></td><td>${esc(x.flavor)}</td><td>${esc(x.strategy)}</td>
      <td>${x.chosen ? `<span class="badge good">${esc(x.chosen)}</span>` : `<span class="badge critical">No valid host</span>`}</td><td class="muted">${scores}</td></tr>`;
  }).join("");

  main.innerHTML = pageHead("Dashboard", "MiniCloud Dashboard", "Live view of the controller, compute nodes and workloads.",
    `<a class="btn primary" href="#/launch">Launch instance</a>`) +
    panel("Resources", tiles, { flush: true }) +
    `<div class="grid cols-2">${cards}</div>` +
    panel("Recent scheduler decisions", decRows
      ? `<div class="table-wrap"><table><thead><tr><th>Time</th><th>Instance</th><th>Flavor</th><th>Strategy</th><th>Placed on</th><th>Node scores</th></tr></thead><tbody>${decRows}</tbody></table></div>`
      : `<div class="empty">No placements yet.</div>`, { flush: true, actions: `<a href="#/scheduler">Scheduler details</a>` });
  applyWidths();
};

// ----------------------------------------------------------------- instances
let selectedInstance = null;
let instanceTab = "details";

pages.instances = async () => {
  const [list, decisions] = await Promise.all([api("GET", "/api/instances"), api("GET", "/api/decisions?limit=200")]);
  const filter = ($("#inst-filter")?.value || "").toLowerCase();
  const shown = list.filter(i => !filter || JSON.stringify(i).toLowerCase().includes(filter));
  if (selectedInstance && !list.some(i => i.name === selectedInstance)) selectedInstance = null;
  const sel = list.find(i => i.name === selectedInstance);

  const rows = shown.map(i => `<tr class="clickable${i.name === selectedInstance ? " selected" : ""}" data-name="${esc(i.name)}">
      <td><input type="radio" name="pick" ${i.name === selectedInstance ? "checked" : ""} aria-label="select ${esc(i.name)}"></td>
      <td><b>${esc(i.name)}</b>${i.tracked ? "" : ` <span class="badge warning">untracked</span>`}</td><td>${stateBadge(i.state)}</td>
      <td>${esc(i.flavor)}</td><td>${esc(i.image)}</td><td>${esc(i.node)}</td><td class="mono">${esc(i.ip)}</td><td>${esc(i.secgroup)}</td>
      <td>${siteLinks(i)}</td><td class="nowrap">${esc(i.created)}</td></tr>`).join("");

  const actions = `<button class="btn icon" id="inst-refresh" title="Refresh">⟳</button>
    <div class="dropdown"><button class="btn" id="inst-actions" ${sel ? "" : "disabled"}>Instance state ▾</button>
      <div class="dropdown-menu hidden" id="inst-menu">
        <button data-act="start">Start instance</button><button data-act="stop">Stop instance</button>
        <button data-act="reboot">Reboot instance</button>
        <button data-act="publish">Publish website</button><button data-act="unpublish">Unpublish website</button>
        <button data-act="terminate" class="danger">Terminate instance</button>
      </div></div>
    <a class="btn primary" href="#/launch">Launch instances</a>`;

  const table = `<div class="panel-body"><input type="search" id="inst-filter" placeholder="Find instances by any attribute" value="${esc(filter)}"></div>
    ${shown.length ? `<div class="table-wrap"><table><thead><tr><th></th><th>Name</th><th>Instance state</th><th>Instance type</th><th>Image</th><th>Compute node</th><th>Private IP</th><th>Security group</th><th>Website</th><th>Launched</th></tr></thead><tbody>${rows}</tbody></table></div>`
      : `<div class="empty">No instances. <a href="#/launch">Launch one</a>.</div>`}`;

  let detail = "";
  if (sel) {
    const dec = decisions.find(x => x.request === sel.request);
    const tabs = `<div class="tabs"><button data-tab="details" class="${instanceTab === "details" ? "active" : ""}">Details</button>
      <button data-tab="placement" class="${instanceTab === "placement" ? "active" : ""}">Placement</button>
      <button data-tab="console" class="${instanceTab === "console" ? "active" : ""}">Console log</button></div>`;
    let body = "";
    if (instanceTab === "details") {
      body = `<div class="panel-body"><dl class="kv"><dt>Instance</dt><dd><b>${esc(sel.name)}</b></dd><dt>State</dt><dd>${stateBadge(sel.state)}</dd>
        <dt>Instance type</dt><dd>${esc(sel.flavor)}</dd><dt>Compute node</dt><dd>${esc(sel.node)}</dd><dt>Private IP</dt><dd class="mono">${esc(sel.ip)}</dd>
        <dt>Security group</dt><dd><a href="#/secgroups">${esc(sel.secgroup)}</a></dd><dt>Launched</dt><dd>${esc(sel.created)}</dd>
        <dt>Scheduler request</dt><dd class="mono">${esc(sel.request || "—")}</dd><dt>Image</dt><dd>${esc(sel.image)}</dd>
        <dt>Website</dt><dd>${siteLinks(sel)}${sel.image === "ubuntu-web" ? `<div class="muted">Upload content from the laptop: <code>host/site-upload.sh ${esc(sel.name)} ./my-site</code></div>` : ""}</dd></dl></div>`;
    } else if (instanceTab === "placement") {
      body = dec ? `<div class="panel-body"><p>Placed on <b>${esc(dec.chosen)}</b> with strategy <b>${esc(dec.strategy)}</b> at ${fmtTime(dec.time)}.</p>${legend}</div>${placementTable(dec.nodes, dec.chosen)}`
        : `<div class="empty">No scheduler record for this instance.</div>`;
    } else {
      body = `<div class="panel-body"><pre class="console" id="console-out">Loading console output…</pre></div>`;
    }
    detail = `<section class="panel"><div class="panel-head"><h2>Instance: ${esc(sel.name)}</h2></div>${tabs}${body}</section>`;
  }

  const focus = document.activeElement?.id === "inst-filter";
  main.innerHTML = pageHead("Instances", "Instances", "Virtual machines running on the compute nodes.") +
    panel("Instances", table, { count: list.length, actions, flush: true }) + detail;
  applyWidths();
  if (focus) { const f = $("#inst-filter"); f.focus(); f.setSelectionRange(f.value.length, f.value.length); }

  $("#inst-filter").addEventListener("input", () => pages.instances());
  $("#inst-refresh").addEventListener("click", () => pages.instances());
  $$("tr[data-name]").forEach(tr => tr.addEventListener("click", () => { selectedInstance = tr.dataset.name; pages.instances(); }));
  $$("[data-tab]").forEach(b => b.addEventListener("click", () => { instanceTab = b.dataset.tab; pages.instances(); }));
  $("#inst-actions")?.addEventListener("click", ev => { ev.stopPropagation(); $("#inst-menu").classList.toggle("hidden"); });
  $$("#inst-menu [data-act]").forEach(b => b.addEventListener("click", () => instanceAction(sel.name, b.dataset.act)));
  if (sel && instanceTab === "console") {
    api("GET", `/api/instances/${encodeURIComponent(sel.name)}/console?lines=200`)
      .then(r => { const out = $("#console-out"); if (out) { out.textContent = r.log || "(empty)"; out.scrollTop = out.scrollHeight; } })
      .catch(e => { const out = $("#console-out"); if (out) out.textContent = e.message; });
  }
};

function siteLinks(i) {
  if (i.urls && i.urls.length) return i.urls.map(u => `<a href="${esc(u)}" target="_blank" rel="noopener">${esc(u)}</a>`).join("<br>");
  return `<span class="muted">${i.image === "ubuntu-web" ? "not published" : "—"}</span>`;
}

async function instanceAction(name, act) {
  if (act === "terminate" && !confirm(`Terminate ${name}? Its disk is deleted and this cannot be undone.`)) return;
  toast(`${act[0].toUpperCase() + act.slice(1)} requested for ${name}…`, "info", 3000);
  try {
    if (act === "terminate") await api("DELETE", `/api/instances/${encodeURIComponent(name)}`);
    else {
      const r = await api("POST", `/api/instances/${encodeURIComponent(name)}/action`, { action: act });
      if (act === "publish") { toast(`${name} published at ${r.url}`, "success", 10000); }
    }
    if (act !== "publish") toast(`${name}: ${act} complete`);
  } catch (e) {
    toast(`${name}: ${e.message}`, "error", 8000);
  }
  if (location.hash.startsWith("#/instances")) pages.instances();
}

// -------------------------------------------------------------------- launch
pages.launch = async () => {
  const [fl, groups, cfg, nodes, imgs] = await Promise.all([flavors(), api("GET", "/api/secgroups"), api("GET", "/api/config"), api("GET", "/api/nodes"), api("GET", "/api/images")]);
  const imgOptions = Object.entries(imgs).map(([n, i]) => `<option value="${esc(n)}">${esc(n)} — ${esc(i.description)}</option>`).join("");
  const names = Object.keys(fl);
  const cards = names.map((n, i) => `<label class="choice${n === "small" || (i === 0 && !fl.small) ? " selected" : ""}">
      <input type="radio" name="flavor" value="${esc(n)}" ${n === "small" ? "checked" : ""}>
      <div class="name">${esc(n)}</div><div class="spec">${fl[n].vcpus} vCPU · ${fl[n].ram_mb} MB · ${fl[n].disk_gb} GB</div></label>`).join("");
  const sgOptions = groups.map(g => `<option value="${esc(g.name)}">${esc(g.name)}</option>`).join("");
  const hostOptions = nodes.nodes.map(n => `<option value="${esc(n.node)}">${esc(n.node)}</option>`).join("");

  main.innerHTML = pageHead("Instances › Launch an instance", "Launch an instance",
    "The MiniCloud scheduler filters and scores every compute node, then boots the instance on the best one.") +
    `<div class="launch-layout"><div>
      ${panel("Name", `<label class="field"><span>Name</span><input type="text" id="l-name" placeholder="e.g. web-1" maxlength="31">
        <small>1–31 characters: lowercase letters, digits and hyphens.</small></label>`)}
      ${panel("Image", `<label class="field"><span>Operating system image</span><select id="l-image">${imgOptions}</select>
        <small id="l-image-hint"></small></label>`)}
      ${panel("Instance type", `<div class="choices" id="l-flavors">${cards}</div>`)}
      ${panel("Network settings", `<label class="field"><span>Security group</span><select id="l-sg">${sgOptions}</select></label>
        <div id="l-sg-rules" class="muted"></div>
        <p class="muted mt">Every group allows all outbound traffic and blocks MAC/IP spoofing. Guests are isolated from each other and from the management network.</p>`)}
      ${panel("Placement", `<div class="field-row">
          <label class="field"><span>Strategy</span><select id="l-strategy"><option value="">Default (${esc(cfg.scheduler.strategy)})</option><option value="spread">spread — emptiest node</option><option value="pack">pack — fullest node that fits</option></select></label>
          <label class="field"><span>Compute node</span><select id="l-host"><option value="">Any (let the scheduler decide)</option>${hostOptions}</select>
          <small>Pinning still runs every filter.</small></label></div>`)}
      <div id="l-result"></div>
    </div>
    <aside class="sticky">${panel("Summary", `<dl class="kv" id="l-summary"></dl>
      <div class="mt"><button class="btn" id="l-preview">Preview placement</button></div>
      <div class="mt"><button class="btn primary" id="l-launch">Launch instance</button></div>
      <p class="muted mt">Weights: cpu ${esc(cfg.weights.cpu)} · ram ${esc(cfg.weights.ram)} · latency ${esc(cfg.weights.latency)}</p>`)}</aside></div>`;

  const form = () => ({
    name: $("#l-name").value.trim(),
    flavor: $("input[name=flavor]:checked").value,
    secgroup: $("#l-sg").value,
    image: $("#l-image").value,
    strategy: $("#l-strategy").value || null,
    host: $("#l-host").value || null,
  });
  const summary = () => {
    const f = form(), spec = fl[f.flavor];
    $("#l-summary").innerHTML = `<dt>Name</dt><dd>${esc(f.name || "—")}</dd><dt>Type</dt><dd>${esc(f.flavor)} (${spec.vcpus} vCPU, ${spec.ram_mb} MB)</dd>
      <dt>Image</dt><dd>${esc(f.image)}</dd><dt>Security group</dt><dd>${esc(f.secgroup)}</dd><dt>Strategy</dt><dd>${esc(f.strategy || cfg.scheduler.strategy)}</dd><dt>Node</dt><dd>${esc(f.host || "scheduler decides")}</dd>`;
    const g = groups.find(x => x.name === f.secgroup);
    $("#l-sg-rules").textContent = g ? `Inbound allowed: ${g.inbound.join(", ")}` : "";
  };
  $$("#l-flavors .choice").forEach(c => c.addEventListener("click", () => {
    $$("#l-flavors .choice").forEach(x => x.classList.remove("selected"));
    c.classList.add("selected"); $("input", c).checked = true; summary();
  }));
  ["#l-name", "#l-sg", "#l-strategy", "#l-host"].forEach(s => $(s).addEventListener("input", summary));
  // A website image needs a bigger flavor and the "web" security group: preselect both
  $("#l-image").addEventListener("input", () => {
    const img = imgs[$("#l-image").value];
    $("#l-image-hint").textContent = `Needs at least ${img.min_ram_mb} MB RAM and ${img.min_disk_gb} GB disk.`;
    if ($("#l-image").value === "ubuntu-web") {
      const pick = $$("#l-flavors .choice").find(c => $("input", c).value === "site");
      if (pick) pick.click();
      if (groups.some(g => g.name === "web")) $("#l-sg").value = "web";
    }
    summary();
  });
  $("#l-image").dispatchEvent(new Event("input"));
  summary();

  const run = async dryRun => {
    const f = form();
    if (!f.name) { toast("Enter a name for the instance", "error"); $("#l-name").focus(); return; }
    const out = $("#l-result");
    $("#l-preview").disabled = $("#l-launch").disabled = true;
    out.innerHTML = panel(dryRun ? "Placement preview" : "Launching", `<span class="spinner"></span> ${dryRun ? "Collecting live metrics from every compute node…" : "Scheduling and booting the instance (about 10–15 s)…"}`);
    try {
      const r = await api("POST", "/api/instances", { ...f, dry_run: dryRun });
      const d = r.decision;
      const head = dryRun
        ? `<div class="alert">Would place <b>${esc(f.name)}</b> on <b>${esc(d.chosen)}</b> (request ${esc(d.request)}). Nothing was launched.</div>`
        : `<div class="alert success">Launched <b>${esc(r.instance.name)}</b> on <b>${esc(r.instance.node)}</b> — IP <span class="mono">${esc(r.instance.ip)}</span>. <a href="#/instances">View instances</a></div>`;
      out.innerHTML = panel(dryRun ? "Placement preview" : "Placement decision", `${head}${legend}`) ;
      out.querySelector(".panel").insertAdjacentHTML("beforeend", placementTable(d.nodes, d.chosen));
      if (!dryRun) { selectedInstance = r.instance.name; toast(`Instance ${r.instance.name} launched on ${r.instance.node}`); }
    } catch (e) {
      const d = e.data && e.data.decision;
      out.innerHTML = panel("Placement failed", `<div class="alert error">${esc(e.message)}</div>${d ? legend : ""}`);
      if (d) out.querySelector(".panel").insertAdjacentHTML("beforeend", placementTable(d.nodes, null));
    } finally {
      $("#l-preview").disabled = $("#l-launch").disabled = false;
      applyWidths(out);
    }
  };
  $("#l-preview").addEventListener("click", () => run(true));
  $("#l-launch").addEventListener("click", () => run(false));
};

// --------------------------------------------------------------------- nodes
pages.nodes = async () => {
  const fl = await flavors();
  const flavor = $("#n-flavor")?.value || "small";
  const strategy = $("#n-strategy")?.value || "";
  const v = await api("GET", `/api/nodes?flavor=${encodeURIComponent(flavor)}&strategy=${encodeURIComponent(strategy)}`);
  const rows = v.nodes.map(e => {
    const m = e.metrics;
    if (m.error) return `<tr><td><b>${esc(e.node)}</b></td><td>${nodeHealth(e)}</td><td colspan="6" class="muted">${esc(m.error)}</td><td><span class="badge critical">Rejected</span></td></tr>`;
    return `<tr><td><b>${esc(e.node)}</b></td><td>${nodeHealth(e)}</td>
      <td>${meter("", `${m.cpu_util}%`, m.cpu_util, m.cpu_util > 90)}</td>
      <td>${meter("", `${m.mem_alloc_mb}/${e.ram_capacity_mb}`, pct(m.mem_alloc_mb, e.ram_capacity_mb))}</td>
      <td class="num">${m.mem_avail_mb}</td><td class="num">${m.vcpus_alloc}/${e.vcpu_cap}</td><td class="num">${m.guests}</td><td class="num">${m.latency_ms ?? "—"}</td>
      <td>${e.rejected ? `<span class="badge critical">Rejected</span> <span class="muted">${esc(e.rejected)}</span>` : `<div class="scorecell">${scoreBar(e.parts)} <b>${e.score.toFixed(3)}</b></div>`}</td></tr>`;
  }).join("");
  const opts = Object.keys(fl).map(n => `<option ${n === flavor ? "selected" : ""}>${esc(n)}</option>`).join("");
  main.innerHTML = pageHead("Compute nodes", "Compute nodes", "Hypervisors (nested KVM) and what the scheduler would decide for a request right now.") +
    panel("Scheduler view", `<div class="field-row">
        <label class="field"><span>If I launch flavor…</span><select id="n-flavor">${opts}</select></label>
        <label class="field"><span>…with strategy</span><select id="n-strategy"><option value="">default (${esc(v.strategy)})</option>
          <option value="spread" ${strategy === "spread" ? "selected" : ""}>spread</option><option value="pack" ${strategy === "pack" ? "selected" : ""}>pack</option></select></label></div>${legend}`) +
    panel("Nodes", `<div class="table-wrap"><table><thead><tr><th>Node</th><th>Health</th><th>CPU</th><th>RAM allocated (MB)</th><th class="num">RAM free</th><th class="num">vCPU</th><th class="num">Guests</th><th class="num">RTT ms</th><th>Filters / score</th></tr></thead><tbody>${rows}</tbody></table></div>`,
      { count: v.nodes.length, flush: true, actions: `<span class="muted">Auto-refresh 8 s</span>` });
  applyWidths();
  $("#n-flavor").addEventListener("change", () => pages.nodes());
  $("#n-strategy").addEventListener("change", () => pages.nodes());
};

// ----------------------------------------------------------------- scheduler
let openDecision = null;
pages.scheduler = async () => {
  const [cfg, decisions] = await Promise.all([api("GET", "/api/config"), api("GET", "/api/decisions?limit=15")]);
  const w = cfg.weights, f = cfg.filters;
  const total = Number(w.cpu) + Number(w.ram) + Number(w.latency);
  const wBar = scoreBar({ cpu: w.cpu / total, ram: w.ram / total, latency: w.latency / total });
  const rows = decisions.map(d => `<tr class="clickable${d.request === openDecision ? " selected" : ""}" data-req="${esc(d.request)}">
      <td class="nowrap">${fmtTime(d.time)}</td><td class="mono">${esc(d.request)}</td><td><b>${esc(d.instance)}</b></td><td>${esc(d.flavor)}</td><td>${esc(d.strategy)}</td>
      <td>${d.chosen ? `<span class="badge good">${esc(d.chosen)}</span>` : `<span class="badge critical">No valid host</span>`}</td>
      <td class="muted">${d.nodes.filter(n => n.rejected).length} rejected</td></tr>
      ${d.request === openDecision ? `<tr><td colspan="7">${legend}${placementTable(d.nodes, d.chosen)}</td></tr>` : ""}`).join("");

  main.innerHTML = pageHead("Scheduler", "Scheduler", "Filter → weigh placement, configured in <code>scheduler.conf</code>.") +
    `<div class="grid cols-2">` +
    panel("Weighing", `<p>score = Σ weight × metric, normalised to 0–1. Strategy <b>${esc(cfg.scheduler.strategy)}</b> ${cfg.scheduler.strategy === "pack" ? "inverts CPU and RAM to consolidate" : "prefers the emptiest node"}.</p>
      <div class="mt">${wBar}</div><div class="mt">${legend}</div>
      <dl class="kv mt"><dt>cpu</dt><dd>${esc(w.cpu)} — 1 − CPU utilisation</dd><dt>ram</dt><dd>${esc(w.ram)} — unallocated RAM after placement</dd><dt>latency</dt><dd>${esc(w.latency)} — 1 − RTT / max latency</dd></dl>`) +
    panel("Filters", `<dl class="kv"><dt>RamFilter</dt><dd>ratio ${esc(f.ram_allocation_ratio)}, host reserve ${esc(f.reserved_host_ram_mb)} MB</dd>
      <dt>CoreFilter</dt><dd>${esc(f.cpu_allocation_ratio)}× vCPU overcommit</dd><dt>DiskFilter</dt><dd>keep ${esc(f.min_disk_free_gb)} GB free</dd>
      <dt>CpuUtilFilter</dt><dd>skip nodes above ${esc(f.max_cpu_util)}%</dd><dt>LatencyFilter</dt><dd>skip nodes slower than ${esc(f.max_latency_ms)} ms or unreachable</dd>
      <dt>Concurrency</dt><dd>one placement at a time (file lock)</dd></dl>`) +
    `</div>` +
    panel("Decision history", decisions.length ? `<div class="table-wrap"><table><thead><tr><th>Time</th><th>Request</th><th>Instance</th><th>Flavor</th><th>Strategy</th><th>Placed on</th><th>Filters</th></tr></thead><tbody>${rows}</tbody></table></div>`
      : `<div class="empty">No decisions yet.</div>`, { count: decisions.length, flush: true, actions: `<span class="muted">Click a row for the per-node breakdown</span>` });
  applyWidths();
  $$("tr[data-req]").forEach(tr => tr.addEventListener("click", () => {
    openDecision = openDecision === tr.dataset.req ? null : tr.dataset.req; pages.scheduler();
  }));
};

// ---------------------------------------------------------------- secgroups
pages.secgroups = async () => {
  const groups = await api("GET", "/api/secgroups");
  const cards = groups.map(g => panel(esc(g.name), `<table><thead><tr><th>Direction</th><th>Protocol / port</th><th>Source</th></tr></thead><tbody>
      ${g.inbound.map(r => `<tr><td>Inbound</td><td class="mono">${esc(r)}</td><td>any</td></tr>`).join("")}
      <tr><td>Outbound</td><td class="mono">all</td><td>any</td></tr>
      <tr><td>Both</td><td class="mono">replies to allowed flows</td><td>stateful</td></tr>
      <tr><td>Both</td><td class="mono">clean-traffic</td><td>no MAC / IP / ARP spoofing</td></tr></tbody></table>`, { flush: true })).join("");
  main.innerHTML = pageHead("Network & Security › Security groups", "Security groups",
    "Implemented as libvirt nwfilters on each guest NIC. Pick one when launching an instance.") +
    `<div class="alert">Independently of security groups, the tenant bridge isolates guests from each other at layer 2, and nftables on every compute node blocks guest traffic to the management network and to the hypervisor.</div>` +
    `<div class="grid cols-3">${cards}</div>`;
};

// ----------------------------------------------------------------- security
let secFilter = "all";
const SEC_TYPES = { "ssh-fail": "SSH failure", ban: "fail2ban", firewall: "Firewall drop", audit: "Audit", resource: "Resource", web: "Web console", login: "SSH login" };
pages.security = async () => {
  const [s, bans] = await Promise.all([api("GET", "/api/security?limit=500"), api("GET", "/api/security/bans")]);
  const c = s.counts;
  const tiles = `<div class="tiles">${Object.entries(SEC_TYPES).map(([k, label]) =>
    `<div class="tile"><div class="label">${esc(label)}</div><div class="value">${c[k] || 0}</div></div>`).join("")}</div>`;
  const chips = ["all", ...Object.keys(SEC_TYPES)].map(k =>
    `<button class="chip${secFilter === k ? " active" : ""}" data-f="${k}">${k === "all" ? "All" : esc(SEC_TYPES[k])}</button>`).join("");
  const sev = { "ssh-fail": "serious", ban: "critical", firewall: "warning", audit: "warning", resource: "serious", web: "", login: "good" };
  const events = s.events.filter(e => secFilter === "all" || e.type === secFilter).slice(0, 300);
  const rows = events.map(e => `<tr><td class="nowrap">${fmtTime(e.time)}</td><td>${esc(e.node)}</td>
      <td><span class="status ${sev[e.type] || ""}">${esc(SEC_TYPES[e.type] || e.type)}</span></td><td class="mono">${esc(e.summary)}</td></tr>`).join("");
  const banRows = bans.map(b => `<tr><td><b>${esc(b.node)}</b></td><td>${b.banned.length ? b.banned.map(ip =>
      `<span class="mono">${esc(ip)}</span> <button class="btn small" data-unban="${esc(ip)}">Unban</button>`).join(" ") : `<span class="muted">none</span>`}</td></tr>`).join("");

  main.innerHTML = pageHead("Network & Security › Security events", "Security events",
    "Central security log on the controller, fed by rsyslog from every node.") +
    panel("Totals", tiles, { flush: true, actions: `<span class="muted">${s.total} events · auto-refresh 10 s</span>` }) +
    panel("fail2ban — currently banned", `<table><tbody>${banRows}</tbody></table>`, { flush: true }) +
    panel("Events", `<div class="panel-body"><div class="chips">${chips}</div></div>
      ${rows ? `<div class="table-wrap"><table><thead><tr><th>Time</th><th>Node</th><th>Type</th><th>Detail</th></tr></thead><tbody>${rows}</tbody></table></div>` : `<div class="empty">No events of this type.</div>`}`,
      { flush: true, count: events.length });
  $$("[data-f]").forEach(b => b.addEventListener("click", () => { secFilter = b.dataset.f; pages.security(); }));
  $$("[data-unban]").forEach(b => b.addEventListener("click", async () => {
    try { await api("POST", "/api/security/unban", { ip: b.dataset.unban }); toast(`Unbanned ${b.dataset.unban}`); }
    catch (e) { toast(e.message, "error"); }
    pages.security();
  }));
};

// ------------------------------------------------------------------ flavors
pages.flavors = async () => {
  const fl = await flavors();
  const rows = Object.entries(fl).map(([n, f]) => `<tr><td><b>${esc(n)}</b></td><td class="num">${f.vcpus}</td><td class="num">${f.ram_mb}</td><td class="num">${f.disk_gb}</td></tr>`).join("");
  main.innerHTML = pageHead("Instances › Instance types", "Instance types", "Flavors defined in <code>flavors.conf</code> on the controller.") +
    panel("Instance types", `<table><thead><tr><th>Name</th><th class="num">vCPUs</th><th class="num">Memory (MB)</th><th class="num">Disk (GB)</th></tr></thead><tbody>${rows}</tbody></table>`, { flush: true, count: Object.keys(fl).length });
};

// ------------------------------------------------------------------- router
const REFRESH = { dashboard: 10000, instances: 10000, nodes: 8000, security: 10000 };

async function route() {
  clearInterval(refreshTimer);
  const page = (location.hash.replace(/^#\//, "").split("/")[0]) || "dashboard";
  const render = pages[page] || pages.dashboard;
  $$(".sidebar a").forEach(a => a.classList.toggle("active", a.dataset.nav === page));
  $("#sidebar").classList.remove("open");
  loading();
  try {
    await render();
    if (REFRESH[page]) every(REFRESH[page], () => (document.querySelector(".dropdown-menu:not(.hidden)") ? Promise.resolve() : render()));
  } catch (e) {
    if (e.message !== "not signed in") main.innerHTML = `<div class="alert error">Could not load this page: ${esc(e.message)}</div>`;
  }
}

// --------------------------------------------------------------------- auth
function showLogin() {
  clearInterval(refreshTimer);
  csrf = null;
  $("#app").classList.add("hidden");
  $("#login").classList.remove("hidden");
  $("#login-form input[name=username]").focus();
}

function showApp(session) {
  csrf = session.csrf;
  $("#whoami").textContent = session.user;
  $("#login").classList.add("hidden");
  $("#app").classList.remove("hidden");
  route();
}

$("#login-form").addEventListener("submit", async ev => {
  ev.preventDefault();
  const fd = new FormData(ev.target);
  const err = $("#login-error");
  err.classList.add("hidden");
  try {
    showApp(await api("POST", "/api/login", { username: fd.get("username"), password: fd.get("password") }));
    ev.target.reset();
  } catch (e) {
    err.textContent = e.message;
    err.classList.remove("hidden");
  }
});

$("#logout").addEventListener("click", async () => {
  try { await api("POST", "/api/logout"); } catch (_) { /* already signed out */ }
  showLogin();
});

$("#menu-toggle").addEventListener("click", () => $("#sidebar").classList.toggle("open"));
$("#theme-toggle").addEventListener("click", () => {
  const dark = document.documentElement.dataset.theme
    ? document.documentElement.dataset.theme === "dark"
    : matchMedia("(prefers-color-scheme: dark)").matches;
  document.documentElement.dataset.theme = dark ? "light" : "dark";
  try { localStorage.setItem("mc-theme", document.documentElement.dataset.theme); } catch (_) { /* storage blocked */ }
});
try { const t = localStorage.getItem("mc-theme"); if (t) document.documentElement.dataset.theme = t; } catch (_) { /* storage blocked */ }

document.addEventListener("click", () => $$(".dropdown-menu").forEach(m => m.classList.add("hidden")));
window.addEventListener("hashchange", route);
api("GET", "/api/session").then(showApp).catch(() => {});
