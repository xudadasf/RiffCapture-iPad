"use strict";

// Exercise the same alphaTab version, SF3 presets and MIDI renderer as the iPad's WebKit score view.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const web = path.join(__dirname, "../RiffCapture/Resources/ScoreWeb");
const alphaTab = require(path.join(web, "alphaTab.min.js"));
const createScoreClick = vm.runInNewContext(fs.readFileSync(path.join(web, "score-click.js"), "utf8")
    + "\ncreateScoreClick", { alphaTab });
const soundFont = fs.readFileSync(path.join(web, "soundfont/sonivox.sf3"));
const rate = 48000;
const fixture = () => alphaTab.importer.ScoreLoader.loadScoreFromBytes(
    fs.readFileSync(path.join(__dirname, "../RiffCaptureTests/Fixtures/clock-and-rests.gp")));

function render(midi) {
    const options = new alphaTab.synth.AudioExportOptions();
    options.sampleRate = rate;
    options.metronomeVolume = 0;
    options.soundFonts = [soundFont];
    const synth = alphaTab.synth.AlphaSynth.prototype.exportAudio.call({}, options, midi, [], new Map());
    let chunk;
    const chunks = [];
    while ((chunk = synth.render(500)) !== undefined) chunks.push(chunk.samples);
    const pcm = new Float32Array(chunks.reduce((n, part) => n + part.length, 0));
    let at = 0;
    for (const part of chunks) { pcm.set(part, at); at += part.length; }
    return pcm;
}

function prepare(score) {
    const settings = new alphaTab.Settings();
    const plan = createScoreClick(score, settings);
    const clicks = render(plan.midi);
    const notes = new alphaTab.midi.MidiFile();
    new alphaTab.midi.MidiFileGenerator(score, settings, new alphaTab.midi.AlphaSynthMidiFileHandler(notes)).generate();
    assert.equal(render(notes).length, clicks.length, "The real GP stem and its click stem must end on the same frame");
    return { plan, clicks };
}

function levelNear(samples, seconds) {
    // alphaTab renders MIDI in groups of 64 frames. Inspect the audible attack in this window.
    const center = Math.round(seconds * rate);
    let peak = 0;
    for (let i = Math.max(0, center - 64); i < center + 240; i++) peak = Math.max(peak, Math.abs(samples[2 * i]));
    return peak;
}

const regular = prepare(fixture());
assert.deepEqual(Array.from(regular.plan.countInBoundaries), [0, 0.5, 1, 1.5, 2]);
for (const beat of [0, 0.5, 8, 8.5, 16, 16 + 1 / 3, 17]) assert.ok(levelNear(regular.clicks, beat) > 0.1);
assert.ok(levelNear(regular.clicks, 16.5) < 0.01, "After the repeat, the new 3/4 bar uses 180 BPM");
assert.ok(levelNear(regular.clicks, 8) > 1.1 * levelNear(regular.clicks, 8.5), "Repeated downbeat is accented");

const changed = fixture();
changed.masterBars[0].tempoAutomations.push(alphaTab.model.Automation.buildTempoAutomation(false, 0.125, 60, 2));
const midBeat = prepare(changed);
assert.deepEqual(Array.from(midBeat.plan.countInBoundaries), [0, 0.75, 1.75, 2.75, 3.75]);
for (const beat of [0, 0.75, 1.75, 2.75, 3.75]) assert.ok(levelNear(midBeat.clicks, beat) > 0.1);
assert.ok(levelNear(midBeat.clicks, 0.5) < 0.001, "No stale click before the second beat");

const pickup = fixture();
pickup.masterBars[0].isAnacrusis = true;
pickup.tracks[0].staves[0].bars[0].voices[0].beats.splice(1);
const short = prepare(pickup);
assert.deepEqual(Array.from(short.plan.countInBoundaries), [0, 0.5, 1, 1.5, 2]);
assert.ok(levelNear(short.clicks, 0) > 0.1, "The quarter-note pickup remains at recording time zero");
assert.ok(levelNear(short.clicks, 0.5) > 1.1 * levelNear(short.clicks, 0), "Next full bar receives the downbeat");
pickup.masterBars[0].tempoAutomations.push(alphaTab.model.Automation.buildTempoAutomation(false, 0.5, 60, 2));
const changedPickup = prepare(pickup);
assert.deepEqual(Array.from(changedPickup.plan.countInBoundaries), [0, 0.5, 1, 1.5, 2.25]);
assert.ok(levelNear(changedPickup.clicks, 0.75) > 1.1 * levelNear(changedPickup.clicks, 0));

const repeats = fixture();
repeats.masterBars[1].tempoAutomations.push(alphaTab.model.Automation.buildTempoAutomation(false, 0, 120, 2));
repeats.masterBars[2].tempoAutomations.push(alphaTab.model.Automation.buildTempoAutomation(false, 0, 180, 2));
const replay = prepare(repeats);
const repeatStart = 4 + 8 / 3;
assert.ok(levelNear(replay.clicks, repeatStart + 0.5) > 0.1, "Repeat restores the marked 120 BPM");
assert.ok(levelNear(replay.clicks, repeatStart + 1 / 3) < 0.001);

const compound = fixture();
compound.masterBars[0].timeSignatureNumerator = 6;
compound.masterBars[0].timeSignatureDenominator = 8;
const sixEight = prepare(compound);
assert.deepEqual(Array.from(sixEight.plan.countInBoundaries), [0, 0.25, 0.5, 0.75, 1, 1.25, 1.5]);
for (const beat of [0, 0.25, 1.25, 1.5]) assert.ok(levelNear(sixEight.clicks, beat) > 0.1);

const finalRests = fixture();
for (const beat of finalRests.tracks[0].staves[0].bars.at(-1).voices[0].beats) beat.notes.length = 0;
finalRests.masterBars.at(-1).tempoAutomations.push(alphaTab.model.Automation.buildTempoAutomation(false, 0.5, 60, 2));
const rests = prepare(finalRests);
assert.ok(levelNear(rests.clicks, 18) > 0.1, "The last beat survives a rest-only final bar with a late tempo change");
console.log("Verified rendered Guitar Pro clicks, repeats, tempo boundaries, 6/8 and a full count before a pickup.");
