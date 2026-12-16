"use strict";

const $ = id => document.getElementById(id);
const {books, catalog, details, neighbors, scenes} = window.library;
const indexById = [];
const versionCounts = new Uint32Array(catalog.ids.length);
const byBook = new Map(Object.keys(books).map(id => [Number(id), []]));
const albums = new Map();
const topics = new Map();
const keySuffix = /[（(]([A-G][b♭#♯]?原?[调調])[）)]$/u;
function baseTitle(title) {
    return title.replace(keySuffix, "").trimEnd() || title;
}
const titleKey = id => catalog.family[indexById[id]];
const text = value => String(value).replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");

function group(map, key, id) {
    if (!map.has(key)) map.set(key, []);
    map.get(key).push(id);
}

// Keep the catalog columnar. Only materialize a row for a visible item or a playback request.
const byId = {
    has(id) { return Number.isInteger(id) && indexById[id] !== undefined; },
    get(id) {
        const i = indexById[id];
        if (i === undefined) return;
        return [id, catalog.books[i], catalog.numbers[i], catalog.names[i], catalog.vocals[i], catalog.backings[i]];
    }
};
for (let i = 0; i < catalog.ids.length; i++) {
    const id = catalog.ids[i];
    indexById[id] = i;
    versionCounts[catalog.family[i]]++;
    byBook.get(catalog.books[i]).push(id);
    const info = details[id];
    if (info?.albumId && info.cover) group(albums, info.albumId, id);
    for (const tag of info?.tags || []) group(topics, tag, id);
}

function stored(key) {
    try {
        return JSON.parse(localStorage.getItem(key) || "[]").filter(id => byId.has(id));
    } catch {
        return [];
    }
}

const favorites = new Set(stored("favorites"));
let historyIds = stored("played");
let recommended = stored("recommended");
let skipped = stored("skipped");
let completed = stored("completed");
let pairs = loadPairs();
let refillRequest = "";
let active = {id: 0, playing: false, position: 0, duration: 0, backing: false};
let screen = "home";
let viewKey = "";
let title = "";
let limit = 60;
let versionId = 0;
let scoreId = 0;
let lastScore = null;
let visible = [];
let queue = [];
let mix = [];
let startedMix = false;
let dragging = false;
let heard = 0;
let recorded = false;
let toastTimer;
const pool = Object.keys(neighbors).map(Number).filter(id => catalog.vocals[indexById[id]]);
if (!pool.length) {
    for (const ids of byBook.values()) {
        pool.push(...ids.filter(id => catalog.vocals[indexById[id]]).slice(0, 12));
    }
}
const coreTracks = new Set(pool);
const discovery = new Map();
for (let i = 0; i < catalog.ids.length; i++) {
    const book = catalog.books[i];
    if (catalog.vocals[i] && !coreTracks.has(catalog.ids[i])) group(discovery, book, catalog.ids[i]);
}
const sceneBits = new Map(scenes.map((scene, i) => [scene.id, 1 << i]));
const scenePools = new Map();

function identity(id) {
    return JSON.stringify(byId.get(id)?.slice(0, 4));
}

function loadPairs() {
    try {
        return JSON.parse(localStorage.getItem("pairs") || "[]").filter(p => p && byId.has(p.score) &&
            byId.has(p.voice) && identity(p.score) === p.scoreIdentity && identity(p.voice) === p.voiceIdentity &&
            byId.get(p.voice)[p.backing ? 5 : 4] === p.source);
    } catch { return []; }
}

function pairFor(id) {
    return pairs.find(p => p.score === id || p.voice === id);
}

function saveCurrentPair() {
    if (!scoreId || lastScore?.id !== scoreId || !forCurrentTitle(active.id) || active.error || active.loading) return;
    const {id:voice, backing} = active;
    const existing = pairFor(voice);
    const remove = existing?.score === scoreId && existing.voice === voice && existing.backing === backing;
    pairs = pairs.filter(p => ![voice,scoreId].includes(p.voice) && ![voice,scoreId].includes(p.score));
    if (!remove) {
        pairs.unshift({voice, score:scoreId, backing, source:byId.get(voice)[backing ? 5 : 4],
            scoreIdentity:identity(scoreId), voiceIdentity:identity(voice)});
    }
    save("pairs", pairs);
    showListening();
    render();
}

function send(event) {
    const payload = JSON.stringify(event);
    if (window.webkit?.messageHandlers?.music) window.webkit.messageHandlers.music.postMessage(payload);
    else if (window.Hymnal) window.Hymnal.postMessage(payload);
    else showToast("请在诗歌本 Music 应用中播放");
}

function showToast(message) {
    $("toast").textContent = message;
    $("toast").hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => $("toast").hidden = true, 3500);
}

function save(key, ids) {
    try { localStorage.setItem(key, JSON.stringify([...ids])); }
    catch { showToast("未能保存本机听歌记录"); }
}

const mixTitles = new Map();
function mixTitle(id) {
    if (mixTitles.has(id)) return mixTitles.get(id);
    const index = indexById[id];
    const title = baseTitle(catalog.simple[index] || catalog.names[index]);
    const normalized = title.toLowerCase().replaceAll("祢", "你").replace(/[^\p{L}\p{N}]/gu, "") || title;
    mixTitles.set(id, normalized);
    return normalized;
}

function uniqueTracks(ids, maxCount = Infinity, excludedTitle = null, key = mixTitle) {
    const seen = new Set();
    const sources = new Set();
    const tracks = [];
    for (const id of ids) {
        const source = catalog.vocals[indexById[id]];
        const title = key(id);
        if (!source || seen.has(title) || sources.has(source)) continue;
        seen.add(title);
        sources.add(source);
        if (title === excludedTitle) continue;
        tracks.push(id);
        if (tracks.length === maxCount) break;
    }
    return tracks;
}

function randomItem(items) {
    return items[Math.floor(Math.random() * items.length)];
}

function inScene(id, scene) {
    return Boolean(catalog.scenes[indexById[id]] & sceneBits.get(scene.id));
}

function otherBooks(scene) {
    if (!scene) return discovery;
    if (!scenePools.has(scene.id)) {
        const matches = new Map();
        for (const [book, ids] of discovery) {
            const filtered = ids.filter(id => inScene(id, scene));
            if (filtered.length) matches.set(book, filtered);
        }
        scenePools.set(scene.id, matches);
    }
    return scenePools.get(scene.id);
}

function rememberRecommendations(ids) {
    if (!ids.length) return;
    recommended = [...new Set([...ids].reverse().concat(recommended))];
    save("recommended", recommended);
}

function chooseMix(previous = [], scene = null, excluded = [], avoidSkips = true) {
    const scores = new Map();
    // Keep exposure separate from listening. A new title beats every recent
    // title or recording, even when the latter has many matching neighbors.
    const recent = [active.id, ...previous.slice(-12).reverse(), ...recommended, ...historyIds];
    const recentTitles = new Map();
    const recentSources = new Map();
    for (const [index, id] of recent.reverse().entries()) {
        if (!byId.has(id)) continue;
        recentTitles.set(mixTitle(id), index + 1);
        recentSources.set(catalog.vocals[indexById[id]], index + 1);
    }
    function recency(id) {
        return Math.max(recentTitles.get(mixTitle(id)) || 0, recentSources.get(catalog.vocals[indexById[id]]) || 0);
    }
    const blocked = new Set([...(avoidSkips ? skipped : []), ...excluded].filter(id => byId.has(id)));
    const usedSources = new Set([...blocked].map(id => byId.get(id)[4]));
    const usedKeys = new Set(excluded.filter(id => byId.has(id)).map(mixTitle));
    const affinity = new Map();
    const anchors = [...new Set([...favorites, ...completed, ...historyIds.slice(0, 20)])]
        .filter(id => !skipped.includes(id));
    for (const [i, id] of anchors.entries()) {
        const strength = favorites.has(id) ? 1.3 : (completed.includes(id) ? 1.15 : 1) / (1 + i / 8);
        scores.set(id, 0.4 * strength);
        for (const [rank, other] of (neighbors[id] || []).entries()) {
            scores.set(other, (scores.get(other) || 0) + strength / (rank + 2));
        }
        for (const tag of details[id]?.tags || []) {
            affinity.set(tag, (affinity.get(tag) || 0) + strength);
        }
    }
    function available(id) {
        const source = catalog.vocals[indexById[id]];
        return source && !blocked.has(id) && !usedSources.has(source) && !usedKeys.has(mixTitle(id));
    }
    const candidates = [...new Set([...pool, ...anchors, ...scores.keys()])]
        .filter(id => available(id) && (!scene || inScene(id, scene)));
    const byOrigin = new Map();
    const priority = new Map();
    for (const id of candidates) {
        const row = byId.get(id);
        const terms = details[id]?.tags || [];
        const shared = terms.reduce((sum, tag) => sum + (affinity.get(tag) || 0), 0);
        const base = (scores.get(id) || 0) + Math.min(0.3, shared * 0.04);
        priority.set(id, recency(id));
        scores.set(id, base + Math.random() * 0.45);
        if (!priority.get(id)) group(byOrigin, row[1], id);
    }
    if (!anchors.length && byOrigin.size) {
        const opener = randomItem(randomItem([...byOrigin.values()]));
        scores.set(opener, 1);
    }
    const ranked = uniqueTracks(candidates.sort((a, b) => priority.get(a) - priority.get(b) || scores.get(b) - scores.get(a)));
    const picks = [];
    function take(id, position) {
        const row = byId.get(id);
        usedKeys.add(mixTitle(id));
        usedSources.add(row[4]);
        picks.splice(position, 0, id);
    }
    while (picks.length < 12 && ranked.length && !priority.get(ranked[0])) {
        const last = byId.get(picks.at(-1));
        const next = ranked.findIndex(id => !priority.get(id) && byId.get(id)[1] !== last?.[1]);
        take(ranked.splice(Math.max(0, next), 1)[0], picks.length);
    }
    const extras = otherBooks(scene);
    const bookIDs = [...extras.keys()];
    const favored = anchors.map(id => byId.get(id)[1]).filter(book => extras.has(book));
    const needed = Math.max(2, 12 - picks.length);
    let added = 0;
    while (bookIDs.length && added < needed) {
        const book = bookIDs.length === extras.size && favored.length ? randomItem(favored) : randomItem(bookIDs);
        bookIDs.splice(bookIDs.indexOf(book), 1);
        const ids = extras.get(book).filter(id => available(id) && !recency(id));
        if (!ids.length) continue;
        take(randomItem(ids), added === 0 ? 4 : 9);
        added++;
    }
    if (picks.length < 12) {
        // A narrow scene may have all its remaining songs in one book.
        const remaining = [...new Set([...ranked, ...[...extras.values()].flat()])].filter(available);
        for (const id of remaining) priority.set(id, recency(id));
        remaining.sort((a, b) => priority.get(a) - priority.get(b));
        for (const id of remaining) {
            if (picks.length >= 12) break;
            if (available(id)) take(id, picks.length);
        }
    }
    const result = picks.slice(0, 12);
    if (!result.length && avoidSkips && skipped.length) return chooseMix(previous, scene, excluded, false);
    rememberRecommendations(result);
    return result;
}

function artwork(id) {
    const row = byId.get(id);
    const cover = details[id]?.cover;
    if (cover) return `<img class="cover" src="${cover}" alt="">`;
    return `<span class="art c${row[1] % 4}">${text(books[row[1]].slice(0, 1))}</span>`;
}

function subtitle(id) {
    const row = byId.get(id);
    const key = row[3].match(keySuffix)?.[1];
    return [books[row[1]], row[2], key, ...(details[id]?.artists || [])].filter(Boolean).join(" · ");
}

function label(id, extra = "") {
    return `${artwork(id)}<span><span class="name">${text(byId.get(id)[3])}</span><small>${text(extra || subtitle(id))}</small></span>`;
}

function songRow(id, position) {
    const row = byId.get(id);
    const versions = versionCounts[titleKey(id)];
    const favorite = favorites.has(id);
    const playable = row[4] || pairFor(id);
    return `<div class="row ${active.id === id ? "active" : ""}" data-row="${id}">
        <button class="label" data-action="${playable ? "play" : "versions"}" data-id="${id}" data-position="${position}">${label(id, playable ? "" : subtitle(id) + " · 查谱")}</button>
        <button class="variants" data-action="versions" data-id="${id}">${versions > 1 ? versions + " 版" : "谱"}</button>
        <button class="heart" data-action="like" data-id="${id}" aria-label="${favorite ? "取消喜爱" : "加入喜爱"}">${favorite ? "♥" : "♡"}</button>
    </div>`;
}

function list(ids, empty = "暂无曲目") {
    visible = ids;
    if (!ids.length) return `<p>${empty}</p>`;
    return ids.slice(0, limit).map(songRow).join("") +
        (limit < ids.length ? '<button class="more" data-action="more">显示更多</button>' : "");
}

const tags = [...topics].sort((a, b) => b[1].length - a[1].length);
const albumIds = [...albums.keys()];
const stations = [{id:"private",name:"私人电台"}, ...scenes, {id:"mix",name:"为你推荐"}];

function stationFor(token) {
    return stations.find(scene => scene.id === token?.split("#")[0]);
}

function stationBanner() {
    const scene = stationFor(active.station);
    return scene ? `<div class="station">正在连播 · ${text(scene.name)}
        <button data-action="endRadio">结束电台</button></div>` : "";
}


function savedVersions(items) {
    return items.map(p =>
        `<div class="row saved"><button class="label" data-action="saved" data-id="${p.voice}">
        ${label(p.voice, "谱 · " + subtitle(p.score) + (p.backing ? " ／ 伴奏 · " : " ／ 演唱 · ") + subtitle(p.voice))}
        </button><button data-action="forget" data-id="${p.voice}">移除</button></div>`).join("");
}

function home() {
    visible = mix;
    const station = stationFor(active.station);
    const radio = station
        ? `<button data-action="endRadio" aria-label="结束${text(station.name)}">结束 · ${text(station.name)}</button>`
        : '<button data-action="radio" data-id="0"><span class="wave" aria-hidden="true"></span>私人电台</button>';
    const saved = pairs.length ? `<div class="section"><h2>我的常用版本</h2>
        ${pairs.length > 2 ? '<button data-action="pairs">查看全部</button>' : ""}</div>
        ${savedVersions(pairs.slice(0,2))}` : "";
    return `<div class="playModes">
        <button data-action="quick" ${mix.length ? "" : "disabled"}><span aria-hidden="true">▶</span>随便听听</button>
        ${radio}</div>
        <div class="scenes">${scenes.map((scene,i) =>
            `<button data-action="radio" data-id="${i+1}" aria-pressed="${station === scene}">${text(scene.name)}</button>`).join("")}</div>
        ${saved}
        <div class="section"><h2>为你推荐</h2><button data-action="refresh">换一批</button></div>
        <div id="recommendations">${mix.map(songRow).join("")}</div>`;
}

function booksPage() {
    const topics = tags.length ? `<div class="strip">${tags.map(([tag], i) =>
        `<button class="chip" data-action="topic" data-id="${i}">${text(tag)}</button>`).join("")}</div>` : "";
    const covers = albumIds.length ? `<div class="strip">${albumIds.map((key, i) => {
        const item = details[albums.get(key)[0]];
        return `<button class="album" data-action="album" data-id="${i}"><img loading="lazy" src="${item.cover}" alt="">${text(item.album)}</button>`;
    }).join("")}</div>` : "";
    return topics + covers + [...byBook].map(([id, group]) =>
        `<div class="row"><button class="label" data-action="book" data-id="${id}">
        <span class="art c${id % 4}">${text(books[id][0])}</span>
        <span>${text(books[id])}<small>${group.length} 首</small></span></button></div>`).join("");
}

function search(query) {
    const term = query.trim().toLowerCase();
    if (!term) return list(historyIds, "可按歌名、歌本、主题或编号搜索");
    const groups = new Map();
    const bookHits = new Set(Object.keys(books).filter(id => books[id].toLowerCase().includes(term)).map(Number));
    const savedVoices = new Set(pairs.map(p => p.voice));
    const foldCase = term.toUpperCase() !== term;
    const {ids, names, simple, numbers, initials, family, vocals} = catalog;
    for (let i = 0; i < ids.length; i++) {
        const name = foldCase ? names[i].toLowerCase() : names[i];
        const exact = name === term || simple[i] === term;
        const id = ids[i];
        const entry = details[id];
        if (!exact && numbers[i] !== term && !simple[i].includes(term) && !name.includes(term)
            && !bookHits.has(catalog.books[i]) && !initials[i].startsWith(term)
            && !(entry && [entry.search, ...entry.tags, ...entry.artists, entry.album].some(t => t.toLowerCase().includes(term)))) continue;
        const key = family[i];
        const weight = (exact || initials[i] === term ? 8 : 0) + (savedVoices.has(id) ? 4 : 0)
            + (vocals[i] ? 2 : 0) + (entry?.cover ? 1 : 0);
        if (!groups.has(key) || groups.get(key).weight < weight) groups.set(key, {id, weight});
    }
    const results = [...groups.values()].sort((a,b) => b.weight - a.weight).map(x => x.id);
    return list(results, "没有找到相关诗歌");
}

// Keep a bounded DOM even when the user scrolls through thousands of tracks.
const feedObserver = new IntersectionObserver(entries => {
    const rows = $("recommendations");
    if (screen !== "home" || !rows || !entries.some(e => e.isIntersecting && e.target === rows.lastElementChild)) return;
    feedObserver.disconnect();
    const more = chooseMix(mix);
    if (!more.length) return;
    const main = $("main");
    const start = mix.length;
    mix.push(...more);
    rows.insertAdjacentHTML("beforeend", more.map((id, index) => songRow(id, start + index)).join(""));
    if (mix.length > 240) {
        const oldHeight = main.scrollHeight;
        const position = main.scrollTop;
        mix.splice(0, 48);
        rows.innerHTML = mix.map(songRow).join("");
        main.scrollTop = position + main.scrollHeight - oldHeight;
    }
    feedObserver.observe(rows.lastElementChild);
}, {root: $("main"), rootMargin: "0px 0px 160px"});

function refreshMix() {
    mix = chooseMix(mix);
    startedMix = false;
    render();
    $("main").scrollTop = 0;
}

function render() {
    feedObserver.disconnect();
    $("title").textContent = title;
    $("finder").hidden = screen !== "search";
    for (const button of document.querySelectorAll("nav button")) {
        button.setAttribute("aria-current", button.dataset.action === screen);
    }
    let html = "";
    switch (screen) {
        case "home": html = home(); break;
        case "favorites": html = list([...favorites].reverse(), "点歌曲旁的爱心，收藏这个版本"); break;
        case "queue": html = stationBanner() + list(queue, "播放歌曲后可查看待播列表"); break;
        case "book": html = list(byBook.get(viewKey), "当前导入的歌本只有目录名"); break;
        case "album": html = list(albums.get(albumIds[viewKey])); break;
        case "topic": html = list(tags[viewKey][1]); break;
        case "search": html = search($("query").value); break;
        case "books": html = booksPage(); break;
        case "pairs": html = savedVersions(pairs) || "<p>暂无常用版本</p>"; break;
    }
    $("main").innerHTML = html;
    if (screen === "home" && mix.length > 1) feedObserver.observe($("recommendations").lastElementChild);
}

function openPage(name, heading, key = "") {
    screen = name;
    title = heading;
    viewKey = key;
    limit = 60;
    render();
    $("main").scrollTop = 0;
}

function showListening() {
    const control = $("listening");
    const saved = pairFor(active.id);
    const paired = saved?.score === scoreId && saved?.voice === active.id && saved?.backing === active.backing;
    $("savePair").hidden = !scoreId || lastScore?.id !== scoreId || !forCurrentTitle(active.id) || active.loading || active.error;
    $("savePair").textContent = paired ? "取消常用" : "记住搭配";
    control.hidden = !active.id;
    if (!active.id) return;
    const action = active.error ? "重试" : active.playing ? "Ⅱ" : "▶";
    const kind = active.backing ? "伴奏" : "演唱";
    const state = active.loading ? "正在缓冲 · " : "";
    control.textContent = `${action}  ${state}${kind}《${byId.get(active.id)[3]}》 · ${subtitle(active.id)}`;
}

function forCurrentTitle(id) {
    return id && byId.has(versionId) && titleKey(id) === titleKey(versionId);
}

function versions(id) {
    versionId = id;
    scoreId = 0;
    showListening();
    $("back").hidden = true;
    $("sheetTitle").textContent = baseTitle(byId.get(id)[3]);
    const key = titleKey(id);
    const ids = versionCounts[key] === 1 ? [id] : catalog.ids.filter((_, i) => catalog.family[i] === key);
    const pinned = forCurrentTitle(lastScore?.id) ? [lastScore.id] : [];
    const ordered = [...new Set([...pinned, id, ...ids])];
    const voices = new Set(ids.map(i => byId.get(i)[4]).filter(Boolean));
    const keyed = ids.filter(i => keySuffix.test(byId.get(i)[3])).length;
    const keys = keyed ? " · " + keyed + " 条标有调号" : "";
    const summary = ids.length > 1 ? `<p>${ids.length} 条候选${keys} · ${voices.size} 个演唱来源。词曲可能不同，请核对歌谱。</p>` : "";
    const filter = ids.length > 6 ? '<input id="versionFilter" type="search" placeholder="筛选歌本、编号、调号或演唱者">' : "";
    $("body").innerHTML = summary + filter +
        ordered.map(i => {
            const row = byId.get(i);
            return `<div class="version"><strong>${text(subtitle(i))}</strong>
            <div class="actions">
              <button data-action="score" data-id="${i}">${lastScore?.id === i ? "当前谱" : "看谱"}</button>
              <button data-action="voice" data-id="${i}" ${row[4] ? "" : "disabled"}>演唱</button>
              <button data-action="backing" data-id="${i}" ${row[5] ? "" : "disabled"}>伴奏</button>
              <button data-action="like" data-id="${i}">${favorites.has(i) ? "已喜爱" : "喜爱"}</button>
            </div></div>`;
        }).join("");
    if (filter) {
        $("versionFilter").oninput = event => {
            const term = event.target.value.trim().toLowerCase();
            for (const row of $("body").querySelectorAll(".version")) {
                row.hidden = !row.querySelector("strong").textContent.toLowerCase().includes(term);
            }
        };
    }
    if (!$("sheet").open) $("sheet").showModal();
    $("sheet").scrollTop = 0;
}

function showScore(id) {
    scoreId = id;
    showListening();
    $("sheetTitle").textContent = "谱 · " + subtitle(id);
    $("back").hidden = false;
    if (!$("sheet").open) $("sheet").showModal();
    if (lastScore?.id === id) {
        $("body").replaceChildren(lastScore.image);
        $("sheet").scrollTop = lastScore.scroll;
    } else {
        $("body").innerHTML = "<p>正在取谱…</p>";
        send({type:"score", id});
    }
}

$("sheet").onscroll = () => {
    if (scoreId === lastScore?.id) lastScore.scroll = $("sheet").scrollTop;
};

function itemsFor(ids, explicitBacking = null) {
    const seen = new Set();
    const items = [];
    for (const [index, original] of ids.entries()) {
        const explicit = index === 0 && explicitBacking !== null;
        const pair = explicit ? null : pairFor(original);
        const id = pair?.voice ?? original;
        const row = byId.get(id);
        const backing = explicit ? explicitBacking : (pair?.backing ?? false);
        const src = row[backing ? 5 : 4];
        if (!src || seen.has(src)) continue;
        seen.add(src);
        items.push({id, title:row[3], artist:subtitle(id), backing, src:String(src)});
    }
    return items;
}

function* followingTracks(sequence, start) {
    for (let i = start + 1; i < sequence.length; i++) yield sequence[i];
    for (let i = 0; i < start; i++) yield sequence[i];
}

// The phone's audio service can outlive its WebView. Send only track metadata
// for a shuffled reserve, keeping Android's service message comfortably small.
function backgroundTracks(station, queued) {
    const scene = stationFor(station);
    if (!scene || platformInfo?.platform === "Windows") return;
    const candidates = scene.terms ? pool.filter(id => inScene(id, scene)) : [...pool];
    for (const ids of otherBooks(scene.terms ? scene : null).values()) {
        if (ids.length) candidates.push(randomItem(ids));
    }
    const seen = new Set([...queued.map(item => item.id), ...skipped, ...recommended]);
    const titles = new Set([...seen].map(mixTitle));
    const sources = new Set([...seen].map(id => catalog.vocals[indexById[id]]));
    const reserve = [];
    while (candidates.length && reserve.length < 240) {
        const index = Math.floor(Math.random() * candidates.length);
        const id = candidates[index];
        candidates[index] = candidates.at(-1);
        candidates.pop();
        const title = mixTitle(id);
        const source = catalog.vocals[indexById[id]];
        if (titles.has(title) || sources.has(source)) continue;
        reserve.push(id);
        titles.add(title);
        sources.add(source);
    }
    return itemsFor(reserve);
}

function play(id, backing = null, sequence = visible, station = "") {
    const selected = byId.get(id);
    const pair = backing === null ? pairFor(id) : null;
    if (!pair && !selected[backing ? 5 : 4]) return versions(id);
    const start = sequence.indexOf(id);
    const rest = start < 0 ? (neighbors[id] || mix) :
        station ? sequence.slice(start + 1) : followingTracks(sequence, start);
    const key = station ? mixTitle : titleKey;
    const following = uniqueTracks(rest, 39, key(id), key);
    const items = itemsFor([id, ...following], backing);
    if (!items.length) return;
    if (station.startsWith("mix#")) startedMix = true;
    refillRequest = "";
    send({type:"play", items, station, reserve:backgroundTracks(station, items)});
    if (pair && (!station || station.startsWith("mix#"))) {
        versionId = pair.voice;
        showScore(pair.score);
    }
}

function startRadio(scene) {
    const ids = chooseMix(queue.slice(0, 12), scene.terms ? scene : null);
    if (!ids.length) return showToast("暂时没有适合这个场景的录音");
    play(ids[0], null, ids, scene.id + "#" + Date.now());
}

function refillRadio(state) {
    const scene = stationFor(state.station);
    if (!scene || state.queue.length - state.index > 4) {
        refillRequest = "";
        return;
    }
    const last = state.queue.at(-1);
    const key = state.station + ":" + last + ":" + state.index;
    if (key === refillRequest) return;
    const playing = state.queue.slice(state.index);
    const picks = chooseMix([], scene.terms ? scene : null, playing);
    const items = itemsFor(picks);
    if (items.length) {
        refillRequest = key;
        send({type:"append", station:state.station, last, items, reserve:backgroundTracks(state.station, items)});
    }
}

function recordTransition(state) {
    if (!active.id || active.station !== state.station || !active.station) return;
    if (state.reason === "complete") {
        completed = [active.id, ...completed.filter(id => id !== active.id)].slice(0, 20);
        save("completed", completed);
    } else if (state.reason === "skip" && heard < 10 && !active.error) {
        skipped = [active.id, ...skipped.filter(id => id !== active.id)].slice(0, 24);
        save("skipped", skipped);
    }
}

const headings = {home:"现在聆听", books:"歌本", favorites:"喜爱的诗歌", queue:"待播列表", search:"搜索", pairs:"我的常用版本"};

let platformInfo, checking = false;

function newerVersion(candidate, current) {
    const valid = /^\d{1,6}\.\d{1,6}\.\d{1,6}$/;
    if (!valid.test(candidate) || !valid.test(current)) return false;
    const installed = current.split(".").map(Number);
    const next = candidate.split(".").map(Number);
    const diff = next.findIndex((value, i) => value !== installed[i]);
    return diff !== -1 && next[diff] > installed[diff];
}

function showUpdate(version) {
    const newer = newerVersion(version, platformInfo.version);
    $("about").classList.toggle("newVersion", newer);
    $("about").setAttribute("aria-label", newer ? "发现新版本 " + version : "版本与更新");
    $("upgrade").hidden = !newer;
    $("check").hidden = newer;
    $("upgrade").textContent = platformInfo.platform === "iOS" ? "下载 Xcode 工程" : "下载 APK";
    $("updateStatus").textContent = newer ? "有新版本 " + version : "已是最新版本";
}

function checkUpdates(manual) {
    if (!platformInfo || checking) return;
    if (platformInfo.platform === "Windows") {
        if (manual) {
            $("updates").close();
            send({type:"checkUpdates"});
        }
        return;
    }
    if (!manual) {
        if (!$("automatic").checked || document.hidden) return;
        try {
            const last = JSON.parse(localStorage.getItem("lastUpdateCheck"));
            const age = Date.now() - last?.time;
            if (age >= 0 && age < 86400000 && last.checked === platformInfo.version) {
                if (newerVersion(last.latest, platformInfo.version)) showUpdate(last.latest);
                return;
            }
        } catch { /* A fresh check can replace an unreadable saved result. */ }
    }
    checking = true;
    $("check").disabled = true;
    $("updateStatus").textContent = "正在检查…";
    send({type:"checkUpdates"});
}

function configureUpdates(info) {
    platformInfo = info;
    $("about").hidden = false;
    $("build").textContent = "诗歌本 Music · " + info.platform + " " + info.version;
    if (info.platform === "Windows") {
        $("automatic").checked = info.enabled;
        $("check").disabled = $("automatic").disabled = !info.available;
        if (!info.available) $("updateStatus").textContent = "更新组件不可用，请从 GitHub 下载。";
    } else {
        $("automatic").checked = true;
        try { $("automatic").checked = localStorage.getItem("automaticUpdates") !== "off"; } catch {}
        checkUpdates(false);
    }
}

$("automatic").onchange = () => {
    const enabled = $("automatic").checked;
    if (platformInfo.platform === "Windows") return send({type:"automatic", enabled});
    try { localStorage.setItem("automaticUpdates", enabled ? "on" : "off"); }
    catch { showToast("未能保存更新偏好"); }
    if (enabled) checkUpdates(false);
};
document.addEventListener("visibilitychange", () => checkUpdates(false));
document.addEventListener("click", event => {
    const button = event.target.closest("[data-action]");
    if (!button) return;
    const action = button.dataset.action;
    const id = Number(button.dataset.id);
    if (headings[action]) {
        openPage(action, headings[action]);
        if (action === "search") $("query").focus();
        return;
    }
    switch (action) {
        case "about": $("updates").showModal(); break;
        case "dismissUpdates": $("updates").close(); break;
        case "checkUpdates": checkUpdates(true); break;
        case "releases": send({type:"releases"}); break;
        case "upgrade": send({type:"upgrade"}); break;
        case "cancel": $("query").value = ""; openPage("home", headings.home); break;
        case "book": openPage(action, books[id], id); break;
        case "topic": openPage(action, tags[id][0], id); break;
        case "album": openPage(action, details[albums.get(albumIds[id])[0]].album, id); break;
        case "quick":
            if (startedMix || active.id === mix[0]) refreshMix();
            if (mix.length) play(mix[0], null, mix, "mix#" + Date.now());
            break;
        case "refresh": refreshMix(); break;
        case "radio": startRadio(stations[id]); break;
        case "endRadio": send({type:"endRadio"}); break;
        case "savePair": saveCurrentPair(); break;
        case "saved": play(id, null, [id]); break;
        case "forget":
            pairs = pairs.filter(p => p.voice !== id);
            save("pairs", pairs);
            render();
            break;
        case "more":
            button.insertAdjacentHTML("beforebegin", visible.slice(limit, limit + 60).map(songRow).join(""));
            limit += 60;
            if (limit >= visible.length) button.remove();
            break;
        case "play":
            if (screen === "queue" && active.station) send({type:"jump", station:active.station, id});
            else if (screen === "home" && mix.includes(id)) {
                const index = Number(button.dataset.position);
                play(id, null, mix.slice(index), "mix#" + Date.now());
            }
            else play(id);
            break;
        case "versions": versions(id || active.id); break;
        case "voice":
        case "backing": {
            const current = forCurrentTitle(active.id);
            play(id, action === "backing", current ? [id, ...queue] : [], current ? active.station : "");
            if (forCurrentTitle(lastScore?.id)) showScore(lastScore.id);
            else $("sheet").close();
            break;
        }
        case "like":
            if (favorites.has(id)) favorites.delete(id);
            else {
                favorites.add(id);
                skipped = skipped.filter(other => other !== id);
                save("skipped", skipped);
            }
            save("favorites", favorites);
            if ($("sheet").open) button.textContent = favorites.has(id) ? "已喜爱" : "喜爱";
            render();
            break;
        case "score": showScore(id); break;
        case "back": versions(versionId); break;
        case "close": $("sheet").close(); break;
        case "toggle": send({type:"toggle"}); break;
        case "next": send({type:"step", delta:1}); break;
        case "previous": send({type:"step", delta:-1}); break;
    }
});

let queryTimer;
$("query").oninput = () => {
    clearTimeout(queryTimer);
    queryTimer = setTimeout(() => { if (screen === "search") {limit = 60; render(); $("main").scrollTop = 0;} }, 100);
};
$("seek").oninput = () => { dragging = true; };
$("seek").onchange = () => {
    dragging = false;
    send({type:"seek", seconds:Number($("seek").value)});
};
$("seek").onpointercancel = () => { dragging = false; };
$("sheet").onclose = () => {
    scoreId = 0;
    lastScore = null;
    $("body").replaceChildren();
};
window.goBack = () => {
    if ($("updates").open) $("updates").close();
    else if ($("sheet").open) {
        if (scoreId) versions(versionId);
        else $("sheet").close();
    } else if (screen !== "home") openPage("home", headings.home);
    else return false;
    return true;
};

window.receive = state => {
    if (state.type === "platform") return configureUpdates(state);
    if (state.type === "update" && platformInfo) {
        checking = false;
        $("check").disabled = false;
        if (!/^\d{1,6}\.\d{1,6}\.\d{1,6}$/.test(state.latest)) {
            $("updateStatus").textContent = "暂时无法检查更新，请稍后再试。";
            return;
        }
        showUpdate(state.latest);
        try {
            localStorage.setItem("lastUpdateCheck", JSON.stringify({
                latest:state.latest, checked:platformInfo.version, time:Date.now()
            }));
        } catch {}
        return;
    }
    if (state.type === "score") {
        if (scoreId !== state.id || !$("sheet").open) return;
        if (!state.data) { $("body").innerHTML = "<p>暂时无法取谱，请返回后重试或选择其他歌谱。</p>"; return; }
        const image = new Image();
        image.id = "scoreImage";
        image.alt = subtitle(state.id);
        image.onerror = () => {
            if (lastScore?.image === image) lastScore = null;
            if (scoreId === state.id) {
                showListening();
                $("body").textContent = "歌谱图片无法读取。";
            }
        };
        image.onload = () => {
            if (scoreId !== state.id || !$("sheet").open) return;
            lastScore = {id: state.id, image, scroll: 0};
            showScore(state.id);
        };
        const format = state.data.startsWith("iVBOR") ? "png" : state.data.startsWith("R0lG") ? "gif" : "jpeg";
        image.src = "data:image/" + format + ";base64," + state.data;
        return;
    }
    if (!byId.has(state.id)) return;
    const changed = active.id !== state.id || active.backing !== state.backing;
    const stationChanged = active.station !== state.station;
    if (changed) {
        recordTransition(state);
        heard = 0;
        recorded = false;
        for (const row of document.querySelectorAll("[data-row]")) {
            row.classList.toggle("active", Number(row.dataset.row) === state.id);
        }
    } else if (state.playing && active.playing && !recorded) {
        const delta = state.position - active.position;
        if (delta > 0 && delta < 2) heard += delta;
        if (heard >= 10) {
            historyIds = [state.id, ...historyIds.filter(i => i !== state.id)].slice(0, 100);
            save("played", historyIds);
            if (skipped.includes(state.id)) {
                skipped = skipped.filter(id => id !== state.id);
                save("skipped", skipped);
            }
            recorded = true;
        }
    }
    const updateLabel = changed || active.error !== state.error || active.loading !== state.loading;
    const updateSheet = updateLabel || active.playing !== state.playing;
    const queueChanged = state.queue && (changed || stationChanged || state.index !== active.index ||
        state.queue.length !== active.queue?.length || state.queue.some((id, i) => id !== active.queue[i]));
    if (!state.queue) state.queue = active.queue;
    active = state;
    if ($("sheet").open && updateSheet) showListening();
    if (queueChanged) {
        const ids = state.queue.filter(id => byId.has(id));
        if (state.station && state.fromReserve) rememberRecommendations(ids);
        const index = ids[state.index] === state.id ? state.index : Math.max(0, ids.indexOf(state.id));
        queue = state.station ? ids.slice(index) : [...ids.slice(index), ...ids.slice(0, index)];
        if (screen === "queue") render();
        refillRadio(state);
    }
    if (stationChanged && screen === "home") render();
    if (updateLabel) {
        $("current").innerHTML = label(state.id, state.error ? "暂时无法播放 · 点播放键重试" :
            state.loading ? "正在缓冲…" : (state.backing ? "伴奏 · " : "") + subtitle(state.id));
    }
    if ($("now").hidden) $("now").hidden = false;
    if (updateSheet) $("toggle").textContent = state.playing ? "Ⅱ" : "▶";
    if (!dragging) {
        if (Number($("seek").max) !== Math.max(1, state.duration)) $("seek").max = Math.max(1, state.duration);
        $("seek").value = state.position;
        if ($("seek").disabled !== !state.duration) $("seek").disabled = !state.duration;
    }
};
mix = chooseMix();
openPage("home", headings.home);
send({type:"ready"});
