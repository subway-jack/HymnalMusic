"use strict";

// The shared UI owns searches, mixes and listening history. Only the current
// recording and one pending download need to cross the WebView boundary.
(() => {
    const host = window.chrome.webview;
    let tracks = [], index = 0, station = "";
    let audio, pending, serial = 0, failures = 0;
    let wanted = false, failed = false, prefetched = false;

    function report(reason = "", progress = false) {
        const track = tracks[index];
        if (!track) return;
        const duration = Number.isFinite(audio.duration) ? audio.duration : 0;
        const position = audio.currentTime;
        if (position >= 10) failures = 0;
        const state = {id: track.id, backing: track.backing, index, station, reason, position, duration,
            playing: wanted, loading: !failed && (!audio.src || (wanted && audio.readyState < 3)), error: failed};
        if (!progress) state.queue = tracks.map(t => t.id);
        window.receive(state);

        const next = tracks[index + 1];
        if (!prefetched && wanted && next && duration && duration - position <= Math.min(25, duration / 3)) {
            prefetched = true;
            if (/^\d+$/.test(next.src)) request(next.src, true);
        }
    }

    function request(src, ahead, refresh = false) {
        if (pending?.src === src) {
            pending.ahead = ahead;
            return;
        }
        pending = {src, ahead, serial: ++serial};
        host.postMessage({type: "audio", id: Number(src), serial, refresh});
    }

    function fail() {
        if (failed) return;
        if (station && wanted && failures < 3 && index + 1 < tracks.length) {
            failures++;
            return step(1, "failure");
        }
        failed = true;
        wanted = false;
        report();
    }

    function play() {
        const current = audio;
        current.play().catch(() => {
            if (current === audio && wanted) fail();
        });
    }

    function load(reason = "", refresh = false) {
        if (audio) {
            audio.onended = audio.onerror = audio.ontimeupdate = null;
            audio.onplaying = audio.onwaiting = audio.onloadedmetadata = null;
            audio.pause();
            audio.removeAttribute("src");
            audio.load();
        }
        audio = new Audio();
        wanted = true;
        failed = prefetched = false;
        audio.onplaying = audio.onwaiting = audio.onloadedmetadata = () => report();
        audio.ontimeupdate = () => report("", true);
        audio.onended = () => step(1, "complete");
        audio.onerror = fail;
        const track = tracks[index];
        report(reason);
        if ("mediaSession" in navigator) {
            navigator.mediaSession.metadata = new MediaMetadata({title: track.title, artist: track.artist});
        }
        if (/^\d+$/.test(track.src)) {
            request(track.src, false, refresh);
        } else if (/^https:\/\/w247\.net\/files\/songs\/[^?#]+\.mp3$/.test(track.src)) {
            if (pending) host.postMessage({type: "audio", id: 0});
            pending = null;
            audio.src = track.src;
            play();
        } else fail();
    }

    function step(delta, reason = delta > 0 ? "skip" : "previous") {
        if (!tracks.length || (station && index + delta < 0)) return;
        index = (index + delta + tracks.length) % tracks.length;
        load(reason);
    }

    function toggle() {
        if (!audio) return;
        if (failed) return load("", !!audio.error);
        wanted = !wanted;
        if (!wanted) audio.pause();
        else if (audio.src) play();
        report();
    }

    host.addEventListener("message", ({data}) => {
        if (data.type === "score" || data.type === "platform") return window.receive(data);
        if (!pending || pending.serial !== data.serial) return;
        const {ahead, src} = pending;
        pending = null;
        if (ahead || src !== tracks[index].src) return;
        if (data.data !== src + ".mp3" && data.data !== src + ".m4a") return fail();
        audio.src = "https://recordings.example/" + data.data;
        if (wanted) play();
    });

    function dispatch(event) {
        switch (event.type) {
            case "play":
                tracks = event.items;
                station = event.station;
                index = failures = 0;
                load();
                break;
            case "step": step(event.delta); break;
            case "toggle": toggle(); break;
            case "seek":
                if (audio && Number.isFinite(audio.duration)) audio.currentTime = Math.min(event.seconds, audio.duration);
                break;
            case "score": host.postMessage(event); break;
            case "append": {
                if (!station || station !== event.station || tracks.at(-1).id !== event.last) return;
                const drop = Math.max(0, index - 8);
                tracks = tracks.slice(drop).concat(event.items).slice(0, 40);
                index -= drop;
                report();
                break;
            }
            case "jump": {
                if (!station || station !== event.station) return;
                const target = tracks.findIndex((track, i) => i >= index && track.id === event.id);
                if (target === index) toggle();
                else if (target > index) step(target - index);
                break;
            }
            case "endRadio": station = ""; report(); break;
            case "ready":
                host.postMessage(event);
                report();
                break;
            case "checkUpdates":
            case "automatic":
            case "releases":
                host.postMessage(event);
                break;
        }
    }

    window.Hymnal = {postMessage: payload => queueMicrotask(() => dispatch(JSON.parse(payload)))};
    if ("mediaSession" in navigator) {
        navigator.mediaSession.setActionHandler("nexttrack", () => step(1));
        navigator.mediaSession.setActionHandler("previoustrack", () => step(-1));
        navigator.mediaSession.setActionHandler("pause", () => { if (wanted) toggle(); });
        navigator.mediaSession.setActionHandler("play", () => { if (!wanted) toggle(); });
    }
    document.addEventListener("keydown", event => {
        if (event.target.matches("input, textarea") || event.ctrlKey || event.altKey || event.metaKey) return;
        if (event.key === " " && !event.target.matches("button") && audio) {
            event.preventDefault();
            if (!event.repeat) toggle();
        }
    });
})();
