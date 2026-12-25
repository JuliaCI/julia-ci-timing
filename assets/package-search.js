// The package search page: the query goes to api/search, and its results are drawn as a
// scatter of match against downloads and as a list, linked on hover.
const $ = (id) => document.getElementById(id);
const EXAMPLES = ["automatic differentiation", "linear programming", "fast fourier transform", "symbolic algebra", "units of measurement", "call python"];
const SORTS = {
  best: (a, b) => b.rank - a.rank,
  match: (a, b) => b.match - a.match,
  popular: (a, b) => (b.downloads || 0) - (a.downloads || 0),
};
const params = new URLSearchParams(location.search);
const state = { q: params.get("q") || "", open: params.get("p") || "", sort: SORTS[params.get("sort")] ? params.get("sort") : "best", corrected: "", literal: params.get("literal") === "1", results: [] };

const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const compact = new Intl.NumberFormat("en", { notation: "compact", maximumSignificantDigits: 3 });
const tenths = new Intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 });
const short = (n) => tenths.format(n < 10 ? n : Math.round(n));
const perDay = (d) => (!d ? "no downloads" : d < 1 ? "<1 a day" : `${compact.format(d)} a day`);
const risingText = ({ rising: { times, before, now } }) => `Downloads up ${times.toFixed(1)}× in two to three months, from ${short(before)} to ${short(now)} a day`;
// A bar for each week, the ones the rise is judged by in colour
function risingTip(r) {
  const { weeks } = r.rising;
  const most = Math.max(...weeks);
  const bars = weeks.map((n, i) => (n == null ? "" : `<rect class="${i >= weeks.length - 4 ? "now" : ""}" x="${i * 16}" y="${40 - (n / most) * 40}" width="13" height="${(n / most) * 40}" rx="1.5"/>`));
  return `<b>${risingText(r)}</b><svg class="ps-weeks" width="${weeks.length * 16 - 3}" height="40" aria-hidden="true">${bars.join("")}</svg>
    <div class="ps-weeks-ends"><span>${weeks.length} weeks ago</span><span>now</span></div><div>Each week's downloads, adjusted for how much people download Julia packages overall</div>`;
}
const statsText = (r) =>
  `${perDay(r.downloads)} · ${r.dependents.toLocaleString("en")} dependent${r.dependents === 1 ? "" : "s"}${r.stars == null ? "" : ` · ${r.stars.toLocaleString("en")} ★`}`;
const isNew = (r) => Boolean(r.registered_at) && Date.now() - new Date(r.registered_at) < 365.25 * 864e5;
const month = (d) => new Date(d).toLocaleDateString("en", { year: "numeric", month: "short", timeZone: "UTC" });
const datesText = (r) => `Registered ${!r.registered_at || r.registered_at < "2018-11" ? "2018 or earlier" : month(r.registered_at)}${r.released_at ? ` · latest release ${month(r.released_at)}` : ""}`;
// A phone has no room for a README beside the results, so there a result opens its repository
const phone = matchMedia("(max-width: 800px)");
const FLOOR = 1 / 30; // one download in the 30 day window: the plot's left edge
const logDl = (r) => Math.log10(Math.max(r.downloads || 0, FLOOR));

// --- search ------------------------------------------------------------------

let timer, request;
async function search() {
  request?.abort();
  request = new AbortController();
  const q = state.q.trim();
  const url = new URL(location.href);
  q ? url.searchParams.set("q", q) : url.searchParams.delete("q");
  q && state.literal ? url.searchParams.set("literal", "1") : url.searchParams.delete("literal");
  state.sort === "best" ? url.searchParams.delete("sort") : url.searchParams.set("sort", state.sort);
  history.replaceState(null, "", url);
  document.title = q ? `${q} · Julia package search` : "Julia package search";
  $("main").classList.toggle("ps-empty", !q);
  if (!q) return setOpen("");
  try {
    const r = await fetch(`../api/search?q=${encodeURIComponent(q)}${state.literal ? "&literal=1" : ""}`, { signal: request.signal });
    if (!r.ok) throw new Error(`HTTP ${r.status}`);
    const found = await r.json();
    state.results = found.results;
    drawSpelling(q, found);
  } catch (e) {
    if (e.name === "AbortError") return;
    state.results = [];
    drawSpelling(q, {});
    draw();
    $("count").textContent = `The search failed (${e.message})`;
    return;
  }
  if (!state.results.some((r) => r.name === state.open)) setOpen("");
  draw();
  $("list").scrollTop = 0;
  if (state.open) rowOf(state.open)?.scrollIntoView({ block: "nearest" });
}

// What the search made of a misspelt query, and the way to have it otherwise
function drawSpelling(q, { corrected, suggested }) {
  state.corrected = corrected || "";
  const button = (q, literal) => `<button type="button" data-q="${esc(q)}"${literal ? " data-literal" : ""}>${esc(q)}</button>`;
  $("spelling").innerHTML = (corrected ? `Showing results for <b>"${markChanged(corrected, q)}"</b>. Search instead for ${button(q, true)}.` : "") + (suggested ? `Did you mean ${button(suggested)}?` : "");
  $("spelling").hidden = !corrected && !suggested;
  drawMarks();
  if (!corrected) return;
  // The misspelt one may have been remembered before the answer came
  const list = recent();
  if (list.includes(q)) saveRecent([...new Set(list.map((r) => (r === q ? corrected : r)))]);
}
// A correction changes words and nothing between them, so the words of both pair up
const WORD = /[\p{L}\p{N}]+/gu;
function markChanged(text, other) {
  const words = other.match(WORD);
  let i = 0;
  return esc(text.replace(WORD, (w) => (w === words[i++] ? w : `\x02${w}\x03`))).replace(/\x02/g, "<u>").replace(/\x03/g, "</u>");
}
function drawMarks() {
  $("marks").innerHTML = state.corrected ? markChanged($("q").value, state.corrected) : "";
  $("marks").scrollLeft = $("q").scrollLeft;
}
$("q").addEventListener("scroll", () => ($("marks").scrollLeft = $("q").scrollLeft));
$("spelling").addEventListener("click", (e) => {
  const { q, literal } = e.target.dataset;
  if (q) choose(q, literal !== undefined);
});

// --- list --------------------------------------------------------------------

const insteadText = (r) => (r.deprecated.alternative ? `<a class="ps-instead" href="?q=${encodeURIComponent(r.deprecated.alternative)}" data-search="${esc(r.deprecated.alternative)}">Use ${esc(r.deprecated.alternative)} instead</a>` : "");

// The reason is untrusted Markdown, of which only the links are kept
function reasonText(reason) {
  const box = document.createElement("div");
  box.append(DOMPurify.sanitize(marked.parseInline(reason), { RETURN_DOM_FRAGMENT: true, ALLOWED_TAGS: ["a", "code"], ALLOWED_ATTR: ["href"] }));
  for (const a of box.querySelectorAll("a")) {
    a.target = "_blank";
    a.rel = "nofollow noopener noreferrer";
  }
  return box.innerHTML;
}

document.addEventListener("click", (e) => {
  const link = e.target.closest?.("[data-search]");
  if (!link || e.metaKey || e.ctrlKey || e.shiftKey) return;
  e.preventDefault();
  choose(link.dataset.search);
});

function drawList() {
  const rows = [...state.results].sort(SORTS[state.sort]);
  $("count").textContent = rows.length ? `${rows.length} closest packages in General` : "Nothing matches";
  for (const b of document.querySelectorAll("[data-sort]")) b.setAttribute("aria-pressed", b.dataset.sort === state.sort);
  $("list").innerHTML = rows
    .map((r) => {
      const snippet = esc(r.snippet).replace(/\x02/g, "<mark>").replace(/\x03/g, "</mark>");
      const name = r.url ? `<a class="ps-name" href="${esc(r.url)}" target="_blank" rel="nofollow noopener noreferrer" title="Open its repository">${esc(r.name)}</a>` : `<span class="ps-name">${esc(r.name)}</span>`;
      return `<li data-name="${esc(r.name)}" tabindex="0" title="${phone.matches ? "Open its repository" : "Read its README here"}"><div class="ps-row">${name}${isNew(r) ? `<span class="ps-tag ps-tag-new" title="${datesText(r)}">new</span>` : ""}${r.rising ? `<span class="ps-tag ps-tag-rising" title="">↗ rising</span>` : ""}${r.archived ? '<span class="ps-tag" title="Its repository is archived">archived</span>' : ""}${r.deprecated ? `<span class="ps-tag" title="General marks it as deprecated">deprecated</span>` : ""}
        <span class="ps-stats">${r.stars == null ? "" : `<span title="Stars of its repository">${short(r.stars)} ★</span>`}<span class="ps-downloads" title="Unique user downloads a day, the mean over 30 days">${r.downloads >= 1 ? short(r.downloads) : r.downloads ? "&lt;1" : "0"}<i>/day</i></span></span></div>
        ${r.deprecated?.alternative ? `<div>${insteadText(r)}</div>` : ""}${r.description || r.intro ? `<div class="ps-desc">${esc(r.description || r.intro)}</div>` : ""}${snippet ? `<div class="ps-snip">${snippet}</div>` : ""}</li>`;
    })
    .join("");
}

// --- plot --------------------------------------------------------------------

// Downloads across and match up, so the top row is the best matches and popularity only moves
// a package sideways. A weak match is also faint.
function drawPlot() {
  const svg = $("plot");
  const { width: W, height: H } = svg.getBoundingClientRect();
  if (!W || !H || !state.results.length) return void (svg.innerHTML = "");
  const m = { l: 38, r: 20, t: 22, b: 56 };
  const xLo = Math.log10(FLOOR), xHi = Math.max(2, ...state.results.map(logDl)) + 0.15;
  const yLo = Math.min(0.8, ...state.results.map((r) => r.match));
  const strength = (r) => (r.match - yLo) / (1 - yLo);
  const x = (l) => m.l + 14 + ((l - xLo) / (xHi - xLo)) * (W - m.l - m.r - 14);
  const y = (r) => H - m.b - 14 - strength(r) * (H - m.t - m.b - 14);
  const most = Math.max(1, ...state.results.map((r) => r.dependents));
  const narrow = W < 500;
  const radius = (r) => (narrow ? 3.5 : 4.5) + (narrow ? 5 : 9) * Math.sqrt(r.dependents / most);

  let s = `<line class="ps-grid" x1="${m.l}" x2="${W - m.r}" y1="${H - m.b}" y2="${H - m.b}"/>`;
  s += `<text class="ps-axis" x="${x(xLo)}" y="${H - m.b + 19}" text-anchor="middle">none</text>`;
  for (let e = 0; e <= xHi; e++)
    s += `<line class="ps-grid" x1="${x(e)}" x2="${x(e)}" y1="${m.t - 8}" y2="${H - m.b}"/><text class="ps-axis" x="${x(e)}" y="${H - m.b + 19}" text-anchor="middle">${compact.format(10 ** e)}</text>`;
  s += `<text class="ps-axis-title" x="${W - m.r}" y="${H - 8}" text-anchor="end">Downloads a day →</text>`;
  s += `<text class="ps-axis-title" transform="translate(20 ${m.t - 8}) rotate(-90)" text-anchor="end">Better match →</text>`;

  // Large dots first, so small ones stay reachable
  const marks = state.results.map((r) => ({ r, x: x(logDl(r)), y: y(r), R: radius(r) })).sort((a, b) => b.R - a.R);
  for (const p of marks)
    s += `<g class="ps-mark" data-name="${esc(p.r.name)}"><circle class="ps-dot${isNew(p.r) ? " new" : ""}" cx="${p.x}" cy="${p.y}" r="${p.R}" fill-opacity="${(0.45 + 0.5 * strength(p.r)).toFixed(2)}"/><circle class="ps-hit" cx="${p.x}" cy="${p.y}" r="${Math.max(p.R, 11)}"/></g>`;

  // Names where there is room, the first of the default order first. They shrink and fade
  // towards the bottom left, so that more fit and the better ones still stand out.
  const taken = marks.map((p) => [p.x - p.R, p.y - p.R, p.x + p.R, p.y + p.R, p]);
  for (const p of [...marks].sort((a, b) => b.r.rank - a.r.rank)) {
    const t = (strength(p.r) + (p.x - m.l) / (W - m.l - m.r)) / 2;
    const size = (narrow ? 8.5 : 9.5) + (narrow ? 3 : 4.5) * t;
    const w = (p.r.name.length + (p.r.rising ? 2 : 0)) * size * 0.57 + 3;
    const up = size * 0.8, mid = p.y + size * 0.35;
    const spots = [
      [p.x + p.R + 4, mid],
      [p.x - p.R - 4 - w, mid],
      [p.x - w / 2, p.y - p.R - 4],
      [p.x - w / 2, p.y + p.R + up + 3],
      ...[p.y - p.R * 0.7 - 3, p.y + p.R * 0.7 + up + 2].flatMap((y) => [[p.x + p.R * 0.7, y], [p.x - p.R * 0.7 - w, y]]),
      ...[p.y + p.R + up + 9, p.y - p.R - 10].flatMap((y) => [[p.x - w / 2, y], [p.x - w, y], [p.x, y]]),
    ];
    const spot = spots.find(([a, b]) => {
      const box = [a, b - up, a + w, b + 2];
      return box[0] > m.l - 6 && box[2] < W && box[1] > 0 && box[3] < H - m.b && !taken.some((t) => t[4] !== p && box[0] < t[2] && box[2] > t[0] && box[1] < t[3] && box[3] > t[1]);
    });
    if (!spot) continue;
    taken.push([spot[0], spot[1] - up, spot[0] + w, spot[1] + 2]);
    s += `<text class="ps-label" x="${spot[0]}" y="${spot[1]}" font-size="${size.toFixed(1)}" fill-opacity="${(0.25 + 0.75 * t ** 1.5).toFixed(2)}">${esc(p.r.name)}${p.r.rising ? ' <tspan class="ps-label-rising">↗</tspan>' : ""}</text>`;
  }
  svg.innerHTML = s;
}

function draw() {
  drawList();
  drawPlot();
  if (state.open) openReadme(state.open);
}

// --- README panel ------------------------------------------------------------

// It covers the plot and leaves the list, so the results can be read one after another
let readmeRequest;
async function openReadme(name) {
  if (phone.matches) return setOpen("");
  setOpen(name);
  if ($("readme").dataset.name === name) return highlightTerms();
  $("readme").dataset.name = name;
  readmeRequest?.abort();
  readmeRequest = new AbortController();
  try {
    const r = await fetch(`../api/search/readme/${encodeURIComponent(name)}`, { signal: readmeRequest.signal });
    if (!r.ok) throw new Error(r.status === 404 ? "no such package" : `HTTP ${r.status}`);
    showReadme(await r.json());
  } catch (e) {
    if (e.name === "AbortError") return;
    $("readme").dataset.name = "";
    $("readme-head").innerHTML = `<b class="ps-readme-name">${esc(name)}</b>${CLOSE}`;
    $("readme-body").textContent = `Could not load the README (${e.message}).`;
  }
}

function pick(name) {
  if (!phone.matches) return openReadme(name);
  const { url } = state.results.find((r) => r.name === name);
  if (url) open(url, "_blank", "noopener,noreferrer");
}

function setOpen(name) {
  state.open = name;
  const url = new URL(location.href);
  name ? url.searchParams.set("p", name) : url.searchParams.delete("p");
  history.replaceState(null, "", url);
  $("readme").hidden = !name;
  $("main").classList.toggle("ps-reading", !!name);
  if (name) highlight();
  for (const li of $("list").children) {
    li.classList.toggle("open", li.dataset.name === name);
    li.setAttribute("aria-expanded", li.dataset.name === name);
  }
}

const CLOSE = '<button class="btn btn-icon" data-close aria-label="Close the README" title="Close (Esc)">✕</button>';
const hostName = (url) => ({ "github.com": "GitHub", "gitlab.com": "GitLab", "codeberg.org": "Codeberg" })[new URL(url).hostname] || new URL(url).hostname;

function showReadme(r) {
  const updated = r.registered_at || r.released_at ? `<div class="ps-readme-stats">${datesText(r)}</div>` : "";
  $("readme-head").innerHTML = `<div><b class="ps-readme-name">${esc(r.name)}</b> <span class="ps-version">${esc(r.version)}</span>${r.archived ? ' <span class="ps-tag">archived</span>' : ""}${r.deprecated ? ` <span class="ps-tag">deprecated</span> ${insteadText(r)}` : ""}
    <div class="ps-readme-stats">${statsText(r)}</div>${r.deprecated?.reason ? `<div class="ps-readme-stats">${reasonText(r.deprecated.reason)}</div>` : ""}${updated}${r.rising ? `<div class="ps-readme-stats">${risingText(r)}</div>` : ""}</div>
    ${r.url ? `<a class="btn ps-repo" href="${esc(r.url)}" target="_blank" rel="nofollow noopener noreferrer">Open on ${esc(hostName(r.url))} ↗</a>` : ""}${CLOSE}`;
  const body = $("readme-body");
  body.classList.toggle("ps-plain", !r.markdown);
  if (!r.readme) body.innerHTML = `<p class="ps-muted">${r.description ? `${esc(r.description)}</p><p class="ps-muted">` : ""}No README was found for this package.</p>`;
  else if (!r.markdown) body.textContent = r.readme;
  else body.replaceChildren(renderMarkdown(r));
  if (r.cut) body.insertAdjacentHTML("beforeend", '<p class="ps-muted">Only the start of this long README is shown. The rest is in the repository.</p>');
  $("readme-scroll").scrollTop = 0;
  highlightTerms();
}

const BADGE = /shields\.io|badge|codecov\.io|coveralls\.io|travis-ci|appveyor|\/workflows\/.*\.svg|zenodo\.org\/.*\.svg|joss\.theoj\.org\/.*status|isitmaintained|img\.shields/i;
const DOCS = /\bdocs?\b|documentation|github\.io|\/(stable|dev|latest)\/?$/i;
const slug = (s) => s.trim().toLowerCase().replace(/[^\p{L}\p{N}\s_-]/gu, "").replace(/\s/g, "-");

// A README is untrusted HTML, so it is sanitized before it reaches the page. Its relative
// links and pictures are pointed at the repository.
function renderMarkdown(r) {
  const root = DOMPurify.sanitize(marked.parse(r.readme, { gfm: true }), {
    RETURN_DOM_FRAGMENT: true,
    USE_PROFILES: { html: true, svg: true, mathMl: true },
    FORBID_TAGS: ["style", "form", "input", "button", "textarea", "select", "audio"],
    FORBID_ATTR: ["style", "class", "id", "name", "srcset", "autoplay", "background"],
  });
  const gh = r.url.match(/^https:\/\/github\.com\/([^/]+\/[^/]+)/)?.[1];
  const dir = r.subdir ? `${r.subdir}/` : "";
  const resolve = (ref, kind) => {
    if (/^(https?:|data:|mailto:)/i.test(ref)) return ref;
    if (ref.startsWith("//")) return `https:${ref}`;
    if (!gh) return null;
    const root = kind === "raw" ? `https://raw.githubusercontent.com/${gh}/HEAD/` : `https://github.com/${gh}/blob/HEAD/`;
    return new URL(ref.startsWith("/") ? ref.slice(1) : dir + ref, root).href;
  };
  for (const img of root.querySelectorAll("img, video, source")) {
    const src = img.getAttribute("src") || "";
    const url = src && resolve(src, "raw");
    const link = img.closest("a");
    if (!url || BADGE.test(src)) {
      // A badge linking to the documentation stays, as text
      if (link && DOCS.test(`${img.alt} ${link.getAttribute("href")}`)) {
        img.replaceWith(img.alt || "Documentation");
        link.after(" ");
        continue;
      }
      img.remove();
      if (link && !link.textContent.trim() && !link.querySelector("img")) link.remove();
      continue;
    }
    // A picture linked by its page on GitHub
    img.src = url.replace(/^https:\/\/github\.com\/([^/]+\/[^/]+)\/(?:blob|raw)\//, "https://raw.githubusercontent.com/$1/");
    img.loading = "lazy";
    img.referrerPolicy = "no-referrer";
  }
  for (const h of root.querySelectorAll("h1, h2, h3, h4, h5, h6")) h.dataset.slug = slug(h.textContent);
  for (const a of root.querySelectorAll("a[href]")) {
    const href = a.getAttribute("href");
    if (href.startsWith("#")) continue;
    const url = resolve(href, "page");
    if (!url) a.removeAttribute("href");
    else {
      a.href = url;
      a.target = "_blank";
      a.rel = "nofollow noopener noreferrer";
    }
  }
  for (const p of root.querySelectorAll("p")) if (!p.textContent.trim() && !p.children.length) p.remove();
  return root;
}

// The query's words marked in the README, where the browser can do it without changing the page
const COMMON = new Set("the and for with from into that this what when how why out can use using find make need code julia package".split(" "));
function highlightTerms() {
  if (!window.Highlight || !CSS.highlights) return;
  CSS.highlights.delete("query");
  // What is in quotes is marked only as it is spelt
  const phrases = [];
  const rest = (state.corrected || state.q).toLowerCase().replace(/["“”„]([^"“”„]+)["“”„]/g, (_, p) => {
    const words = p.replace(/\.jl\b/g, "").match(WORD);
    if (words) phrases.push(words.join("[^\\p{L}\\p{N}]+"));
    return " ";
  });
  const words = (rest.match(/[\p{L}\p{N}]{3,}/gu) || []).filter((w) => !COMMON.has(w));
  if (!state.open || !(words.length || phrases.length)) return;
  const stems = words.map((w) => (w.length > 5 ? w.replace(/(ings?|ers?|ed|es|s|e)$/, "") : w.replace(/s$/, "")));
  const re = new RegExp(`(?<![\\p{L}\\p{N}])(?:${[...phrases.map((p) => `${p}(?![\\p{L}\\p{N}])`), ...stems.map((s) => `${s}[\\p{L}]*`)].join("|")})`, "giu");
  const ranges = [];
  const walk = document.createTreeWalker($("readme-body"), NodeFilter.SHOW_TEXT);
  while (walk.nextNode())
    for (const m of walk.currentNode.data.matchAll(re)) {
      const range = new Range();
      range.setStart(walk.currentNode, m.index);
      range.setEnd(walk.currentNode, m.index + m[0].length);
      ranges.push(range);
    }
  CSS.highlights.set("query", new Highlight(...ranges));
}

$("readme").addEventListener("click", (e) => {
  if (e.target.closest("[data-close]")) return setOpen("");
  const href = e.target.closest("a")?.getAttribute("href");
  if (!href?.startsWith("#")) return;
  e.preventDefault();
  const target = decodeURIComponent(href.slice(1)).toLowerCase();
  [...$("readme-body").querySelectorAll("[data-slug]")].find((h) => h.dataset.slug === target)?.scrollIntoView({ behavior: "smooth" });
});

// Up and down move through the results while a README is open
document.addEventListener("keydown", (e) => {
  if (!state.open || e.metaKey || e.ctrlKey || e.altKey) return;
  if (e.key === "Escape") {
    e.preventDefault();
    return setOpen("");
  }
  const step = { ArrowDown: 1, ArrowUp: -1 }[e.key];
  if (!step || $("readme").contains(document.activeElement)) return;
  e.preventDefault();
  const rows = [...$("list").children];
  const at = rows.findIndex((li) => li.dataset.name === state.open);
  const next = rows[at < 0 ? 0 : at + step];
  if (!next) return;
  next.scrollIntoView({ block: "nearest" });
  if ($("list").contains(document.activeElement)) next.focus({ preventScroll: true });
  openReadme(next.dataset.name);
});

// --- linked hover ------------------------------------------------------------

function highlight(name, from) {
  for (const el of document.querySelectorAll("[data-name]")) el.classList.toggle("on", el.dataset.name === name);
  const r = !state.open && state.results.find((r) => r.name === name);
  const mark = r && from && [...document.querySelectorAll(".ps-mark")].find((el) => el.dataset.name === name);
  const tip = $("tip");
  tip.hidden = !mark;
  if (!mark) return;
  tip.innerHTML = `<b>${esc(r.name)}</b> ${esc(r.version)}${from === "plot" ? `<br>${esc(r.description || r.intro)}` : ""}<div>${statsText(r)}</div><div>${datesText(r)}</div>${r.rising ? `<div>${risingText(r)}</div>` : ""}`;
  placeTip(mark.querySelector(".ps-dot"));
}
function placeTip(by) {
  const tip = $("tip");
  const c = by.getBoundingClientRect();
  const t = tip.getBoundingClientRect();
  tip.style.left = `${Math.max(8, Math.min(innerWidth - t.width - 8, c.left + c.width / 2 - t.width / 2))}px`;
  tip.style.top = `${c.top - t.height - 10 > 8 ? c.top - t.height - 10 : c.bottom + 10}px`;
}
const nameAt = (e) => e.target.closest("[data-name]")?.dataset.name;
const rowOf = (name) => [...$("list").children].find((li) => li.dataset.name === name);
$("plot").addEventListener("pointerover", (e) => highlight(nameAt(e), "plot"));
$("plot").addEventListener("pointerleave", () => highlight());
$("plot").addEventListener("click", (e) => {
  const name = nameAt(e);
  if (!name) return;
  rowOf(name).scrollIntoView({ block: "center" });
  // On a phone the tap is too coarse to leave the page for
  phone.matches ? highlight(name) : openReadme(name);
});
$("list").addEventListener("click", (e) => {
  const name = nameAt(e);
  if (!name || e.target.closest("a") || String(getSelection())) return;
  state.open === name ? setOpen("") : pick(name);
});
$("list").addEventListener("keydown", (e) => {
  if (e.key === "Enter" && e.target.tagName === "LI") pick(e.target.dataset.name);
});
$("list").addEventListener("pointerover", (e) => {
  if (e.pointerType === "touch") return;
  highlight(nameAt(e), "list");
  const tag = e.target.closest(".ps-tag-rising");
  if (!tag) return;
  $("tip").innerHTML = risingTip(state.results.find((r) => r.name === nameAt(e)));
  $("tip").hidden = false;
  placeTip(tag);
});
$("list").addEventListener("pointerleave", () => highlight());
$("list").addEventListener("focusin", (e) => highlight(nameAt(e), "list"));

// --- scrolled list -----------------------------------------------------------

// The list scrolls by itself, or with the whole page on a phone
function drawScrolled() {
  const head = document.querySelector(".ps-list-head");
  const scrolled = $("list").scrollTop > 4 || (scrollY > 0 && head.getBoundingClientRect().top <= 0);
  $("list-panel").classList.toggle("ps-scrolled", scrolled);
  $("to-top").hidden = !scrolled;
}
for (const el of [$("list"), document]) el.addEventListener("scroll", drawScrolled, { passive: true });
$("to-top").addEventListener("click", () => {
  for (const el of [$("list"), window]) el.scrollTo({ top: 0, behavior: "smooth" });
});

// --- recent searches ---------------------------------------------------------

// Kept in this browser only. The page searches while one types, so a search is remembered once
// the typing stops for a while, on Enter, or when the search box is left.
const RECENT = "package-search-recent";
let typed = false, settled, draft;
function recent() {
  try {
    const list = JSON.parse(localStorage.getItem(RECENT));
    return Array.isArray(list) ? list.filter((q) => typeof q === "string") : [];
  } catch (e) {
    return [];
  }
}
function saveRecent(list) {
  try {
    list.length ? localStorage.setItem(RECENT, JSON.stringify(list.slice(0, 12))) : localStorage.removeItem(RECENT);
  } catch (e) {}
}
function remember(done) {
  clearTimeout(settled);
  const asked = state.q.trim();
  if (typed && asked) {
    const q = state.corrected || asked;
    // A pause halfway through typing leaves a part of the query, which the rest replaces
    const part = draft && asked.startsWith(draft.asked) ? draft.q : q;
    saveRecent([q, ...recent().filter((r) => r !== part && r.toLowerCase() !== q.toLowerCase())]);
    draft = { asked, q };
  }
  if (!done) return;
  typed = false;
  draft = undefined;
}
function choose(q, literal = false) {
  remember(true);
  state.corrected = "";
  state.literal = literal;
  if ($("recent").contains(document.activeElement)) $("q").focus();
  $("q").value = state.q = q;
  drawMarks();
  typed = true;
  remember(true);
  showRecent(false);
  clearTimeout(timer);
  search();
}
function showRecent(show) {
  const list = show ? recent() : [];
  $("recent").hidden = !list.length;
  $("recent").innerHTML = `<div class="ps-recent-head"><span>Recent searches, kept in this browser</span><button type="button" data-forget-all>Clear all</button></div>${list
    .map((q) => `<div><button type="button" data-recent="${esc(q)}">${esc(q)}</button><button type="button" data-forget="${esc(q)}" aria-label="Forget ${esc(q)}" title="Forget this search">✕</button></div>`)
    .join("")}`;
}
function forget(q) {
  const at = recent().indexOf(q);
  const keyboard = $("recent").contains(document.activeElement);
  // Focus leaves the button before it is removed, so that the list stays open
  $("q").focus();
  // Otherwise leaving the box would remember the current search again
  if (q === undefined || q === state.q.trim()) {
    clearTimeout(settled);
    typed = false;
    draft = undefined;
  }
  saveRecent(q === undefined ? [] : recent().filter((r) => r !== q));
  showRecent(true);
  const rows = $("recent").querySelectorAll("[data-recent]");
  if (keyboard) rows[Math.min(at, rows.length - 1)]?.focus();
}

$("recent").addEventListener("pointerdown", (e) => e.preventDefault());
$("recent").addEventListener("click", (e) => {
  const button = e.target.closest("button");
  if (!button) return;
  if ("forgetAll" in button.dataset) forget();
  else if ("forget" in button.dataset) forget(button.dataset.forget);
  else choose(button.dataset.recent);
});
$("q").addEventListener("click", () => showRecent(true));
const form = document.querySelector(".ps-form");
form.addEventListener("focusout", (e) => {
  if (form.contains(e.relatedTarget)) return;
  remember(true);
  showRecent(false);
});
form.addEventListener("keydown", (e) => {
  if (e.isComposing) return;
  const open = !$("recent").hidden;
  const rows = [...$("recent").querySelectorAll("[data-recent]")];
  const at = rows.indexOf(document.activeElement);
  if (e.key === "Enter" && e.target === $("q")) {
    remember(true);
    return showRecent(false);
  }
  if (e.key === "Escape" && open) {
    $("q").focus();
    showRecent(false);
  } else if (e.key === "ArrowDown" && !open && !state.open) {
    showRecent(true);
  } else if (e.key === "ArrowDown" && open) {
    rows[Math.min(at + 1, rows.length - 1)].focus();
  } else if (e.key === "ArrowUp" && open) {
    (rows[at - 1] || $("q")).focus();
  } else if (e.key === "Delete" && at >= 0) {
    forget(rows[at].dataset.recent);
  } else return;
  e.preventDefault();
  e.stopPropagation();
});

// --- page --------------------------------------------------------------------

$("examples").innerHTML = EXAMPLES.map((q) => `<button type="button">${esc(q)}</button>`).join("");
// Keeps the focus in the search box, which would otherwise move as it loses it
$("examples").addEventListener("pointerdown", (e) => e.preventDefault());
$("examples").addEventListener("click", (e) => {
  if (e.target.tagName === "BUTTON") choose(e.target.textContent);
});
$("q").value = state.q;
$("q").addEventListener("input", (e) => {
  state.q = e.target.value;
  clearTimeout(timer);
  timer = setTimeout(search, 120);
  typed = true;
  state.corrected = "";
  state.literal = false;
  drawMarks();
  clearTimeout(settled);
  settled = setTimeout(remember, 2000);
  showRecent(!state.q);
});
document.querySelector(".ps-sort").addEventListener("click", (e) => {
  if (!e.target.dataset.sort) return;
  state.sort = e.target.dataset.sort;
  const url = new URL(location.href);
  state.sort === "best" ? url.searchParams.delete("sort") : url.searchParams.set("sort", state.sort);
  history.replaceState(null, "", url);
  drawList();
  setOpen(state.open);
  $("list").scrollTop = 0;
});
$("theme").addEventListener("click", () => {
  const dark = getComputedStyle(document.documentElement).getPropertyValue("--color-canvas-default").trim() === "#0d1117";
  const t = dark ? "light" : "dark";
  document.documentElement.setAttribute("data-theme", t);
  try {
    localStorage.setItem("theme", t);
  } catch (e) {}
});
$("plot-toggle").addEventListener("click", () => $("plot-toggle").setAttribute("aria-expanded", $("plot-toggle").getAttribute("aria-expanded") !== "true"));
phone.addEventListener("change", draw);
new ResizeObserver(drawPlot).observe($("plot"));
// A phone shows no keyboard for a box focused on load, yet the box would move up as if it had one
if (!phone.matches) $("q").focus();
search();
