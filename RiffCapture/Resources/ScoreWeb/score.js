"use strict";

const viewport = document.getElementById("viewport");
const line = document.getElementById("line");
const scoreElement = document.getElementById("score");
const playhead = document.getElementById("playhead");
const api = new alphaTab.AlphaTabApi(scoreElement, {
    core: {
        scriptFile: new URL("./alphaTab.min.js", location.href).href,
        fontDirectory: "./font/", useWorkers: false
    },
    display: { layoutMode: alphaTab.LayoutMode.Horizontal, scale: 0.9, stretchForce: 0.75, padding: [0, 0] },
    notation: {
        rhythmHeight: 50,
        elements: {
            scoreTitle: false, scoreSubTitle: false, scoreArtist: false, scoreAlbum: false,
            scoreWords: false, scoreMusic: false, scoreWordsAndMusic: false,
            scoreCopyright: false, chordDiagrams: false
        }
    },
    player: {
        playerMode: alphaTab.PlayerMode.EnabledExternalMedia,
        scrollElement: "#viewport", scrollMode: alphaTab.ScrollMode.Off,
        enableCursor: true, enableAnimatedBeatCursor: false,
        enableElementHighlighting: true, enableUserInteraction: false
    }
});

let generation = "";
let rendered = false;
let preparedMetadata = null;
let completing = false;
let prepared = false;
let barsPerLine = 4;
let currentBar = 0;
let lastPosition = 0;
let lastPlayableTime = 0;
let activeExporter = null;
const visibleTracks = new Set();
let strip = null;
let previousBeat = null;
let naturalLayout = null;
let layoutRevision = 0;

// The external handler has no clock or audio output. Only native elapsed time advances it.
api.player.output.handler = {
    get backingTrackDuration() { return (preparedMetadata?.duration ?? 0) * 1000; },
    playbackRate: 1, masterVolume: 0,
    seekTo() {}, play() {}, pause() {}
};

function nativeMessage(token, event, values = {}) {
    if (token !== generation) return Promise.reject(new Error("谱面准备已取消"));
    return window.webkit.messageHandlers.captureScore.postMessage({ token, event, ...values });
}

function fail(error, token = generation) {
    if (token !== generation) return;
    nativeMessage(token, "error", { message: error?.message || String(error) }).catch(() => {});
}

function layoutStrip() {
    const system = api.boundsLookup?.staffSystems[0];
    const count = api.score?.masterBars.length ?? 0;
    if (!rendered || !system || !count || !system.realBounds.w || !system.realBounds.h ||
        !viewport.clientHeight || !viewport.clientWidth) return;
    if (!naturalLayout || naturalLayout.score !== api.score) {
        const measures = system.bars.map(bounds => {
            const models = new Set([api.score.masterBars[bounds.index], ...bounds.bars.map(staff => staff.bar)]);
            return { width: bounds.realBounds.w, models: [...models].map(bar => [bar, bar.displayWidth]) };
        });
        naturalLayout = { score: api.score, width: system.realBounds.w, measures, minimumWidth: 0 };
    }
    // Density is a reading preference. Keep dense notation legible and avoid zoom changes on bar lines.
    const barsShown = Math.min(count, barsPerLine);
    const targetWidth = naturalLayout.width / count * barsShown;
    const readableScale = 1.12 - 0.04 * barsPerLine;
    const scale = Math.min((viewport.clientHeight - 2) / system.realBounds.h,
        Math.max(readableScale, viewport.clientWidth / targetWidth));
    const minWidth = viewport.clientWidth / (barsShown * scale);
    if (Math.abs(minWidth - naturalLayout.minimumWidth) > 0.1) {
        naturalLayout.minimumWidth = minWidth;
        let needsRender = false;
        // Set engraving widths, so extra room separates notes instead of stretching their glyphs.
        for (const measure of naturalLayout.measures) {
            for (const [bar, originalWidth] of measure.models) {
                const desired = measure.width < minWidth ? minWidth / api.settings.display.scale : originalWidth;
                if (bar.displayWidth !== desired) {
                    bar.displayWidth = desired;
                    needsRender = true;
                }
            }
        }
        if (needsRender) {
            invalidateStrip();
            api.render();
            return;
        }
    }
    const height = viewport.clientHeight;
    if (!strip || strip.width !== viewport.clientWidth || strip.height !== height || strip.scale !== scale
        || strip.bounds !== system.realBounds || strip.density !== barsPerLine) {
        invalidateStrip();
        strip = { scale, width: viewport.clientWidth, height, density: barsPerLine, bounds: system.realBounds };
    }
    line.style.width = "100%";
    line.style.height = `${system.realBounds.h * scale + 2}px`;
    drawPosition(api.tickPosition, false);
    completePreparation();
}

function beatGeometry(lookup, hit) {
    const beat = hit && lookup.findBeat(hit.beat);
    if (!beat) return null;
    const bar = beat.barBounds.masterBarBounds;
    const next = hit.nextBeat && lookup.findBeat(hit.nextBeat.beat);
    const nextBar = next?.barBounds.masterBarBounds.index;
    // On a repeat or a jump, read to the outgoing bar line before landing on the destination.
    const forward = (nextBar === bar.index || nextBar === bar.index + 1) && next.onNotesX >= beat.onNotesX;
    const end = forward ? next.onNotesX : bar.realBounds.x + bar.realBounds.w;
    return { bar: bar.index, start: beat.onNotesX, end };
}

function drawPosition(tick, smooth) {
    if (!strip) return;
    const hit = api.tickCache?.findBeat(visibleTracks, tick, previousBeat);
    const geometry = beatGeometry(api.boundsLookup, hit);
    if (!geometry) return;
    const progress = Math.min(1, Math.max(0, (tick - hit.start) / Math.max(1, hit.tickDuration)));
    const noteX = geometry.start + (geometry.end - geometry.start) * progress;
    const { scale, width, bounds } = strip;
    const followX = Math.max(bounds.x, Math.min(bounds.x + bounds.w - width / scale,
        noteX - width * 0.30 / scale));
    const scrollX = lastPosition === 0 ? bounds.x : followX;
    const continuous = previousBeat && (geometry.bar === currentBar || geometry.bar === currentBar + 1)
        && !(hit.masterBar !== previousBeat.masterBar && geometry.bar === currentBar);
    line.classList.toggle("tracking", Boolean(smooth && continuous));
    scoreElement.style.transform = `scale(${scale}) translate(${-scrollX}px, ${1 / scale - bounds.y}px)`;
    playhead.style.transform = `translateX(${Math.min(width - 3, Math.max(0, (noteX - scrollX) * scale - 1.5))}px)`;
    previousBeat = hit;
    currentBar = geometry.bar;
}

function invalidateStrip() {
    if (!strip) return;
    strip = null;
    layoutRevision++;
    completing = false;
    prepared = false;
}

new ResizeObserver(layoutStrip).observe(viewport);
api.postRenderFinished.on(() => { rendered = true; layoutStrip(); completePreparation(); });
// The lookup is available after the external player loads the score's MIDI.
api.playerReady.on(layoutStrip);
api.playerReady.on(completePreparation);
api.error.on(error => fail(error));
window.addEventListener("error", error => fail(error.message));
window.addEventListener("unhandledrejection", error => fail(error.reason));

function decode(base64) {
    return Uint8Array.from(atob(base64), character => character.charCodeAt(0));
}

function encodeSamples(samples) {
    const bytes = new Uint8Array(samples.buffer, samples.byteOffset, samples.byteLength);
    let binary = "";
    for (let start = 0; start < bytes.length; start += 8192) {
        binary += String.fromCharCode(...bytes.subarray(start, start + 8192));
    }
    return btoa(binary);
}

async function renderAudio(token, kind, soundFont, clickMidi) {
    const options = new alphaTab.synth.AudioExportOptions();
    options.soundFonts = [soundFont];
    options.sampleRate = 48000;
    options.useSyncPoints = false;
    options.masterVolume = 1;
    options.metronomeVolume = 0;
    await nativeMessage(token, "begin", { kind });
    if (token !== generation) throw new Error("谱面准备已取消");
    let exporter;
    if (clickMidi) {
        exporter = api.uiFacade.createWorkerAudioExporter(null);
    } else {
        const hasSolo = api.score.tracks.some(track => track.playbackInfo.isSolo);
        for (const track of api.score.tracks) {
            if (track.playbackInfo.isMute || (hasSolo && !track.playbackInfo.isSolo)) options.trackVolume.set(track.index, 0);
        }
        exporter = await api.exportAudio(options);
    }
    if (token !== generation) { exporter.destroy(); throw new Error("谱面准备已取消"); }
    activeExporter = exporter;
    let duration = 0;
    try {
        if (clickMidi) await exporter.initialize(options, clickMidi, [], new Map());
        while (token === generation) {
            const chunk = await exporter.render(500);
            if (chunk === undefined) break;
            duration = chunk.endTime / 1000;
            // Await disk-write acknowledgement before asking the synth for another chunk.
            await nativeMessage(token, "chunk", { kind, samples: encodeSamples(chunk.samples) });
        }
        await nativeMessage(token, "end", { kind });
        return duration;
    } finally {
        if (activeExporter === exporter) {
            activeExporter = null;
            exporter.destroy();
        }
    }
}

async function completePreparation() {
    if (!strip || !rendered || !api.isReadyForPlayback || !preparedMetadata || completing || prepared) return;
    completing = true;
    // The external player rewinds upon reaching its end tick. Stay two ticks inside at the final tempo.
    const finalTempo = api.tickCache.masterBars.at(-1).tempoChanges.at(-1).tempo;
    const tickMillis = 60000 / (finalTempo * 960);
    lastPlayableTime = Math.max(0, Math.min(preparedMetadata.duration * 1000, api.endTime) - 2 * tickMillis);
    const token = generation;
    const revision = layoutRevision;
    const density = barsPerLine;
    const current = () => token === generation && revision === layoutRevision;
    let overlayIssue = null;
    try {
        await nativeMessage(token, "overlayBegin", { revision, density });
        if (!current()) return;
        await exportScoreOverlay(strip, async (event, values) => {
            if (!current()) throw new Error("谱面布局已更新");
            return nativeMessage(token, event, { revision, ...values });
        });
    } catch (error) {
        overlayIssue = error?.message || String(error);
    }
    if (!current()) return;
    try {
        await nativeMessage(token, "ready", { ...preparedMetadata, revision, density, overlayIssue });
        if (current()) { prepared = true; completing = false; }
    } catch (error) { if (current()) fail(error, token); }
}

window.setBarsPerLine = count => {
    barsPerLine = Math.max(1, Math.min(8, count));
    layoutStrip();
};

window.loadCaptureScore = (scoreBase64, soundFontBase64, count, token) => {
    window.cancelCaptureScore();
    generation = token;
    rendered = false;
    prepared = false;
    completing = false;
    preparedMetadata = null;
    currentBar = 0;
    lastPosition = 0;
    window.setBarsPerLine(count);
    const score = alphaTab.importer.ScoreLoader.loadScoreFromBytes(decode(scoreBase64));
    const track = score.tracks.find(item => !item.isPercussion && item.staves.some(staff => staff.showTablature)) || score.tracks[0];
    if (!track || !score.masterBars.length) throw new Error("谱子没有可显示的音轨");
    visibleTracks.clear();
    visibleTracks.add(track.index);
    api.settings.display.resources.tablatureFont.size = 16;
    const black = new alphaTab.model.Color(0, 0, 0, 255);
    api.settings.display.resources.barNumberColor = black;
    const { StandardNotationBarNumber, GuitarTabsBarNumber, SlashBarNumber, NumberedBarNumber } = alphaTab.model.BarSubElement;
    for (const staff of track.staves) {
        for (const bar of staff.bars) {
            if (!bar.style) continue;
            for (const element of [StandardNotationBarNumber, GuitarTabsBarNumber, SlashBarNumber, NumberedBarNumber]) {
                bar.style.colors.set(element, black);
            }
        }
    }
    // Every measure needs its own cursor position, even during consecutive whole-bar rests.
    score.stylesheet.perTrackMultiBarRest?.delete(track.index);
    // Export uses the score's original tempo map; GP backing-track offsets must not remap the cursor.
    for (const bar of score.masterBars) bar.syncPoints = undefined;
    api.settings.display.staveProfile = track.staves.some(staff => staff.showTablature)
        ? alphaTab.StaveProfile.Tab : alphaTab.StaveProfile.Score;
    api.updateSettings();
    api.renderScore(score, [track.index]);
    (async () => {
        // The editor needs engraving and the performed tick map, without either audio stem.
        const first = score.masterBars[0];
        let metadata = { duration: 0, bpm: first.tempoAutomations.find(value => value.ratioPosition === 0)?.value ?? score.tempo,
            beatsPerBar: first.timeSignatureNumerator,
            beatUnit: first.timeSignatureDenominator };
        if (soundFontBase64 !== null) {
            const soundFont = decode(soundFontBase64);
            const { midi, ...timing } = createScoreClick(score, api.settings);
            const duration = await renderAudio(token, "score", soundFont);
            await renderAudio(token, "click", soundFont, midi);
            metadata = { duration, ...timing };
        }
        if (token !== generation) return;
        preparedMetadata = metadata;
        completePreparation();
    })().catch(error => fail(error, token));
    // Do not return a Promise through evaluateJavaScript's serializable-result bridge.
};

function resetPosition() {
    if (api.playerState === alphaTab.synth.PlayerState.Playing) api.pause();
    api.timePosition = 0;
    lastPosition = 0;
    currentBar = 0;
    previousBeat = null;
    drawPosition(0, false);
}

window.followCaptureTime = (seconds, isPlaying) => {
    if (!preparedMetadata || !api.isReadyForPlayback || !Number.isFinite(seconds)) return;
    if (!isPlaying) {
        if (lastPosition !== 0 || api.playerState === alphaTab.synth.PlayerState.Playing) resetPosition();
        return;
    }
    // The external-media handler only enables beat/cursor events. It has no audio or timer.
    if (api.playerState !== alphaTab.synth.PlayerState.Playing) api.play();
    const position = Math.max(0, Math.min(seconds * 1000, lastPlayableTime));
    if (position > 0 && position === lastPosition) return;
    const delta = position - lastPosition;
    if (delta < 0) api.timePosition = position;
    api.player.output.updatePosition(position);
    lastPosition = position;
    drawPosition(api.tickPosition, delta > 0 && delta < 120);
};

window.cancelCaptureScore = () => {
    generation = "";
    prepared = false;
    resetPosition();
    invalidateStrip();
    naturalLayout = null;
    activeExporter?.destroy();
    activeExporter = null;
};
