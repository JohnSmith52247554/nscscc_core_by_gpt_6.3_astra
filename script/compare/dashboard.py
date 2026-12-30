"""Offline, interactive paired CPU results. No external assets or web server."""

import json


def render(rows, path):
    fields = ("suite bench opt mode instructions ours_cycles open_cycles ours_ipc open_ipc "
              "speedup retention ours_cost open_cost ours_read_bytes open_read_bytes").split()
    records = [{k: row[k] for k in fields} for row in rows]
    if not records:
        raise ValueError("No paired measurements to plot")
    data = json.dumps(records, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
    path.write_text(PAGE.replace("__DATA__", data.replace("<", r"\u003c")), encoding="utf-8")


PAGE = r"""<!doctype html>
<html lang="zh-CN">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>LA32R 同频性能对比</title>
<style>
* { box-sizing:border-box }
body { margin:0; background:#f2f5f8; color:#142f40; font:14px/1.5 system-ui,"Noto Sans CJK SC",sans-serif;
       font-variant-numeric:tabular-nums }
main { max-width:1300px; padding:24px; margin:auto }
h1 { font-size:27px; margin:0 0 3px; letter-spacing:-.6px }
h1 small { font-size:16px; font-weight:500; color:#50677b; display:inline-block; margin-left:10px }
p { margin:4px 0; color:#54687a; font-size:13px }
nav, .cards, .heading, .options { display:flex; align-items:center; flex-wrap:wrap }
nav { margin:20px 0 12px; justify-content:space-between }
.options { padding:3px; background:#e4eaf0; border-radius:9px; margin-bottom:5px }
button, select { font:inherit; cursor:pointer; color:#385367; background:none; border:none }
button { padding:6px 12px; border-radius:6px; font-weight:550 }
button:hover, select:hover { color:#086664; background:#f6fafc }
button:focus-visible, select:focus-visible { outline:3px solid #378de1; outline-offset:1px }
button[aria-pressed=true] { color:white; background:#193c50 }
#mode button[aria-pressed=true] { background:#006e68 }
.cards { align-items:stretch; margin:0 -6px 16px }
article, section { background:white; border:1px solid #dce4eb; border-radius:12px }
article { flex:1; margin:0 6px; padding:13px 16px; min-width:175px }
article:first-child { background:#123d49; color:#fff; border-color:#123d49 }
article:first-child small { color:#bfe1df }
article small { color:#50697b; font-size:13px; display:block }
strong { display:block; font-size:25px; line-height:1.55 }
.heading { justify-content:space-between; padding:13px 16px }
.heading b { font-size:16px }
select { padding:5px 10px; border:1px solid #ccd9df; border-radius:6px; font-size:13px }
.scroll { overflow:auto; max-height:72vh; border-top:1px solid #dee6ec }
table { width:100%; min-width:920px; text-align:right; font-size:13px;
        border-spacing:0; white-space:nowrap }
th, td { padding:7px 10px; border-bottom:1px solid #e8edf1 }
th { text-align:right; color:#4a6274; background:#f5f8fa; font-weight:550; position:sticky; top:0; z-index:1 }
th:first-child, td:first-child { text-align:left; padding-left:16px }
th:nth-child(2) { text-align:left }
th.current { background:#d8e8ed; color:#153b4b }
th.ours, td.ours { color:#006a64 }
td:first-child button { padding:0; color:#243e52; font:600 13px ui-monospace,monospace }
td:first-child button:before { content:"+"; margin-right:8px; color:#51788a }
td:first-child button[aria-expanded=true]:before { content:"−" }
tr:not(.detail):hover td { background-color:#f5f9fb }
td.graph { width:23% }
.bar { display:flex; align-items:center; color:#016b65; font-weight:650 }
.bar span { display:block; min-width:62px }
.bar i { height:9px; border-radius:2px; background:#edf2f5; position:relative; flex:1 }
.bar u { display:block; background:#12877c; height:100%; border-radius:2px }
.bar em { position:absolute; width:1px; height:15px; top:-3px; background:#2a495d }
.bad { color:#b22639 }
.bad u { background:#c43547 }
.heat { padding:2px; width:7.2%; text-align:center }
.heat span { display:block; padding:4px; border-radius:4px }
.heat.current span { box-shadow:inset 0 0 0 1px #447381; font-weight:650 }
.neutral { color:#496679; background:#eaf0f4 }
.up { color:#005b47; background:#cef0e5 }
.down { color:#745000; background:#fff0c8 }
.warn { color:#843512; background:#ffc8a2; font-weight:650 }
.severe { color:white; background:#ac3242; font-weight:650 }
.detail td { background:#eef5f7; font-size:13px; padding:12px 16px }
.detail span { display:inline-block; margin-right:28px }
.legend { display:flex; flex-wrap:wrap; padding:10px 16px; font-size:12px; color:#526779 }
.legend span { border-radius:4px; padding:3px 8px; margin:2px 6px 2px 0 }
footer { padding:10px 2px 0 }
@media(max-width:880px) {
  main { padding:14px }
  h1 small { margin:0; display:block }
  nav { justify-content:flex-start }
  .options { margin-right:6px }
  article { flex:auto; width:calc(50% - 12px); min-width:125px; margin-bottom:8px; padding:10px }
  strong { font-size:20px }
  button { padding:6px 8px }
  .heading { padding:10px }
}
@media print { .scroll { overflow:visible; max-height:none } main { padding:0 } }
</style>
<main>
<h1>LA32R 同频性能对比 <small>自研三发射核与 OpenLA500</small></h1>
<p>Verilator · ChipLab 竞赛 SoC · CPU 周期 11 ns · 系统周期 10 ns · 按 get_count() 区间统计</p>
<nav aria-label="实验筛选">
<div class="options" id="suite" role="group" aria-label="负载类别"></div>
<div class="options" id="opt" role="group" aria-label="镜像或编译优化"></div>
<div class="options" id="mode" role="group" aria-label="SRAM 环境"></div>
</nav>
<div class="cards" id="summary" aria-live="polite"></div>
<section>
<div class="heading">
<div><b id="caption"></b><p>竖线标记 1×，热力图显示加速比保持率。点击程序名查看读流量及周期变化。</p></div>
<label>排序 <select id="sort">
<option value="speedup">加速比从低到高</option><option value="retention">保持率从低到高</option>
<option value="ours_cost">自研核周期增幅从高到低</option><option value="bench">程序名称</option>
</select></label>
</div>
<div class="scroll">
<table aria-labelledby="caption">
<thead><tr id="head"></tr></thead>
<tbody id="results"></tbody>
</table>
</div>
<div class="legend">
<span class="bad">红色条形表示自研核较慢</span>
<span class="up">保持率 &gt; 100%</span><span class="neutral">100%</span>
<span class="down">下降 ≤ 20%</span><span class="warn">下降 &gt; 20% 且 ≤ 40%</span>
<span class="severe">下降 &gt; 40%</span>
</div>
</section>
<footer>
<p>同频加速比 = OpenLA500 周期数 ÷ 自研核周期数。保持率 = 当前加速比 ÷ 同一镜像在默认 SRAM 下的加速比。保持率低于 100% 表示自研核相对表现下降，即使两核都变快也可能发生。</p>
<p>低延迟关闭额外等待，默认读写延迟倍数为 85 和 30，高延迟为 170 和 60。分组几何平均值按程序等权计算。条长按 log₂(1 + 加速比) 缩放。颜色和计数使用未舍入的结果。</p>
</footer>
</main>
<script type="application/json" id="data">__DATA__</script>
<script>
"use strict";
const el = id => document.getElementById(id);
const all = JSON.parse(el("data").textContent);
const titles = {official:"竞赛程序", apps:"补充应用", micro:"定向微测", embench:"Embench 子集"};
const opts = {round20:"20 轮镜像", stock:"原始镜像", O2:"-O2", O3:"-O3", Os:"-Os"};
const modes = {fast:"低延迟", default:"默认", slow:"高延迟"};
const state = {suite:"official", opt:"O2", mode:"default"};
const gm = (rows,key) => Math.exp(rows.reduce((sum,r)=>sum+Math.log(r[key]),0)/rows.length);
const ratio = n => n.toFixed(3)+"×";
const percent = n => (n*100).toFixed(1)+"%";
const count = n => String(n).replace(/\B(?=(\d{3})+(?!\d))/g,",");
const escapeName = s => s.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;");
const color = x => x<0.6?"severe":x<0.8?"warn":x<1?"down":x>1?"up":"neutral";

function select(key, names, rows) {
  const valid = Object.keys(names).filter(k=>rows.some(r=>r[key]===k));
  if (!valid.includes(state[key])) state[key] = valid[0];
  el(key).innerHTML = valid.map(k=>
    `<button aria-pressed="${k===state[key]}" data-value="${k}">${names[k]}</button>`).join("");
  el(key).onclick = e => {
    if (e.target.dataset.value) {
      state[key] = e.target.dataset.value;
      update();
    }
  };
  return rows.filter(r=>r[key]===state[key]);
}

function summary(rows) {
  const worst = rows.reduce((a,b)=>a.speedup<b.speedup?a:b);
  const below = threshold => rows.filter(r=>r.retention<threshold).length;
  const card = (label,value,sub) =>
    `<article><small>${label}</small><strong>${value}</strong><small>${sub}</small></article>`;
  el("summary").innerHTML =
    card("同频加速比 · 几何平均",ratio(gm(rows,"speedup")),
         `低于 1× 的程序有 ${rows.filter(r=>r.speedup<1).length} / ${rows.length} 项`)+
    card("IPC · 几何平均",gm(rows,"ours_ipc").toFixed(3)+" / "+gm(rows,"open_ipc").toFixed(3),
         "自研核 / OpenLA500")+
    card("最低加速比",ratio(worst.speedup),escapeName(worst.bench))+
    card("保持率 · 几何平均",percent(gm(rows,"retention")),
         `下降超 20% 有 ${below(0.8)} 项，其中超 40% 有 ${below(0.6)} 项`);
}

function update() {
  const group = select("suite", titles, all);
  const variants = select("opt", opts, group);
  const rows = select("mode", modes, variants);
  const max = Math.max(1.1, ...variants.map(r=>r.speedup))*1.03;
  const scale = x => 100 * Math.log1p(x) / Math.log1p(max);
  const by = el("sort").value;
  const compare = (a,b) => by==="bench" ? 0 : (a[by]-b[by])*(by==="ours_cost"?-1:1);
  rows.sort((a,b)=>compare(a,b)||a.bench.localeCompare(b.bench));
  summary(rows);
  el("caption").textContent = `${titles[state.suite]} · ${opts[state.opt]} · ${modes[state.mode]} SRAM · ${rows.length} 项`;
  const active = m => m===state.mode ? "current" : "";
  el("head").innerHTML = `<th>程序</th><th>同频加速比</th><th class="ours">自研 IPC</th>
      <th>LA500 IPC</th><th class="ours">自研周期</th><th>LA500 周期</th>`+
    Object.keys(modes).map(m=>`<th class="heat ${active(m)}">${modes[m]}</th>`).join("");
  el("results").innerHTML = rows.map((r,i)=>{
    const cells = Object.keys(modes).map(m=>{
      const point = variants.find(x=>x.bench===r.bench && x.mode===m);
      if (!point) return '<td class="heat">—</td>';
      return `<td class="heat ${active(m)}"><span class="${color(point.retention)}"
        title="${modes[m]}加速比 ${ratio(point.speedup)}">${percent(point.retention)}</span></td>`;
    }).join("");
    return `<tr><td><button aria-expanded="false" aria-controls="more${i}">${escapeName(r.bench)}</button></td>
      <td class="graph"><div class="bar ${r.speedup<1?"bad":""}">
      <i><em style="left:${scale(1)}%"></em><u style="width:${scale(r.speedup)}%"></u></i>
      <span>${ratio(r.speedup)}</span></div></td>
      <td class="ours">${r.ours_ipc.toFixed(3)}</td><td>${r.open_ipc.toFixed(3)}</td>
      <td class="ours">${count(r.ours_cycles)}</td><td>${count(r.open_cycles)}</td>${cells}</tr>
      <tr class="detail" id="more${i}" hidden><td colspan="9">
      <span>退休指令 ${count(r.instructions)}</span>
      <span>自研核相对默认周期 ${ratio(r.ours_cost)}，读取 ${count(r.ours_read_bytes)} B</span>
      <span>OpenLA500 相对默认周期 ${ratio(r.open_cost)}，读取 ${count(r.open_read_bytes)} B</span>
      </td></tr>`;
  }).join("");
  el("results").parentNode.parentNode.scrollTop = 0;
}

el("results").onclick = e => {
  const id = e.target.getAttribute("aria-controls");
  if (!id) return;
  const row = el(id);
  row.hidden = !row.hidden;
  e.target.setAttribute("aria-expanded", String(!row.hidden));
};
el("sort").onchange = update;
update();
</script>
</html>
"""
