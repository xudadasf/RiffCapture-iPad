"use strict";

function overlaySegments(layout) {
    const lookup = api.tickCache;
    const changes = lookup.masterBars.flatMap(bar => bar.tempoChanges);
    const segments = [];
    let tick = 0, time = 0, change = 0, tempo = preparedMetadata.bpm;
    let hit = null;
    while (tick < api.endTick) {
        while (change < changes.length && changes[change].tick <= tick) tempo = changes[change++].tempo;
        hit = lookup.findBeat(visibleTracks, tick, hit);
        const geometry = beatGeometry(api.boundsLookup, hit);
        // A tempo change can occur inside a sustained beat. Split at the same MIDI tick as the player.
        const endTick = Math.min(hit?.end ?? 0, changes[change]?.tick ?? Infinity, api.endTick);
        if (!geometry || endTick <= tick || !(tempo > 0)) throw new Error("无法定位谱面演奏时间");
        const end = time + (endTick - tick) * 60 / (tempo * 960);
        const xAt = t => {
            const fraction = Math.max(0, Math.min(1, (t - hit.start) / Math.max(1, hit.tickDuration)));
            return (geometry.start + fraction * (geometry.end - geometry.start) - layout.bounds.x) * layout.scale;
        };
        segments.push({ start: time, end, fromX: xAt(tick), toX: xAt(endTick) });
        time = end;
        tick = endTick;
    }
    return segments;
}

// Use alphaTab's canvas backend with its bundled, already loaded music font.
// Lazy partial rendering keeps only one measure and its small output bitmap in memory at a time.
async function exportScoreOverlay(layout, send) {
    await document.fonts.ready;
    const settings = Object.assign(new alphaTab.Settings(), api.settings, {
        core: Object.assign(new alphaTab.CoreSettings(), api.settings.core, { engine: "html5", enableLazyLoading: true }),
        display: Object.assign(new alphaTab.DisplaySettings(), api.settings.display, { barCountPerPartial: 1 })
    });
    const renderer = new alphaTab.rendering.ScoreRenderer(settings);
    const parts = [];
    let renderError = null;
    renderer.partialLayoutFinished.on(part => { if (part.firstMasterBarIndex >= 0) parts.push(part); });
    renderer.error.on(error => { renderError = error; });
    const canvas = document.createElement("canvas");
    try {
        renderer.width = api.renderer.width;
        renderer.renderScore(api.score, [...visibleTracks]);
        if (renderError || !parts.length) throw renderError || new Error("没有可导出的谱图");
        const liveBars = api.boundsLookup.staffSystems[0].bars;
        const rasterBounds = renderer.boundsLookup?.staffSystems[0]?.realBounds;
        if (!(rasterBounds?.h > 0)) throw new Error("无法读取谱图高度");
        // Font measurements can differ between SVG and canvas, especially with stacked techniques.
        const engravingHeight = layout.bounds.h * layout.scale;
        const verticalScale = engravingHeight / rasterBounds.h;
        const contentWidth = layout.bounds.w * layout.scale;
        const segments = overlaySegments(layout);
        const tiles = [];
        for (const [index, part] of parts.entries()) {
            const x = index === 0 ? 0 : tiles[index - 1].x + tiles[index - 1].width;
            const next = parts[index + 1];
            const right = next ? (liveBars[next.firstMasterBarIndex].realBounds.x - layout.bounds.x) * layout.scale : contentWidth;
            const width = right - x;
            if (!(width > 0)) throw new Error("谱图小节宽度无效");
            renderer.renderResult(part.id);
            const source = part.renderResult;
            if (renderError || !(source instanceof HTMLCanvasElement) || !source.width || !source.height)
                throw renderError || new Error("无法绘制谱面图块");
            // Use two pixels per preview point for the video strip, respecting WebKit's per-canvas limit.
            canvas.width = Math.min(4096, Math.max(1, Math.round(width * 2)));
            canvas.height = Math.max(1, Math.round(layout.height * 2));
            const ctx = canvas.getContext("2d");
            ctx.scale(canvas.width / width, canvas.height / layout.height);
            const top = (layout.height - engravingHeight) / 2 + (part.y - rasterBounds.y) * verticalScale;
            ctx.drawImage(source, 0, top, width, part.height * verticalScale);
            const data = canvas.toDataURL("image/png");
            source.width = 0;
            part.renderResult = null;
            if (!data.startsWith("data:image/png;base64,")) throw new Error("无法保存谱面图块");
            await send("overlayTile", { index, png: data.slice(22) });
            tiles.push({ file: `tile-${index}.png`, x, width });
        }
        const barStarts = liveBars.map((bar, index) => index === 0 ? 0 : (bar.realBounds.x - layout.bounds.x) * layout.scale);
        await send("overlayEnd", { manifest: { version: 3, viewportWidth: layout.width, viewportHeight: layout.height,
            contentWidth, density: layout.density, barStarts, tiles, segments } });
    } finally {
        canvas.width = 0;
        renderer.destroy();
    }
}
