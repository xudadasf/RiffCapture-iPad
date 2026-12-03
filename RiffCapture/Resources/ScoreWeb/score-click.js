"use strict";

// Use performed bars (including repeats) and the actual MIDI tempo events used for the notes.
// The synth's built-in metronome advances its next click using the previous beat's tempo.
function createScoreClick(score, settings) {
    const source = new alphaTab.midi.MidiFile();
    const generator = new alphaTab.midi.MidiFileGenerator(score, settings, new alphaTab.midi.AlphaSynthMidiFileHandler(source));
    generator.generate();
    const midi = new alphaTab.midi.MidiFile();
    midi.division = source.division;
    const writer = new alphaTab.midi.AlphaSynthMidiFileHandler(midi);
    writer.addTimeSignature(0, 4, 4);
    writer.addProgramChange(0, 0, 9, 0);
    const events = source.tracks[0].events;
    const tempos = [{ tick: 0, bpm: 120, seconds: 0 }];
    for (const event of events) {
        if (event.type !== alphaTab.midi.MidiEventType.TempoChange) continue;
        const last = tempos[tempos.length - 1];
        const seconds = last.seconds + (event.tick - last.tick) * 60 / (source.division * last.bpm);
        tempos.push({ tick: event.tick, bpm: event.beatsPerMinute, seconds });
        midi.addEvent(event);
    }
    const bars = generator.tickLookup.masterBars;
    const opening = bars[0];
    const firstTick = opening.start + source.tickShift;
    const tempoAt = tick => tempos.findLast(change => change.tick <= tick);
    const secondsAt = tick => {
        const change = tempoAt(tick);
        return change.seconds + (tick - change.tick) * 60 / (source.division * change.bpm);
    };
    for (const bar of bars) {
        const { timeSignatureNumerator: beats, timeSignatureDenominator: unit, isAnacrusis } = bar.masterBar;
        const step = source.division * 4 / unit;
        const start = bar.start + source.tickShift, end = bar.end + source.tickShift;
        const downbeat = isAnacrusis ? Math.min(start, end - beats * step) : start;
        for (let beat = 0; beat < beats; beat++) {
            const tick = downbeat + beat * step;
            if (tick >= start && tick < end) {
                // Sonivox percussion key and normal velocity match alphaTab's metronome.
                writer.addNote(0, tick, Math.min(step, end - tick), 33, beat === 0 ? 110 : 95, 9);
            }
        }
    }
    writer.finishTrack(0, events[events.length - 1].tick);

    const beatsPerBar = opening.masterBar.timeSignatureNumerator, beatUnit = opening.masterBar.timeSignatureDenominator;
    const step = source.division * 4 / beatUnit;
    const bpm = tempoAt(firstTick).bpm;
    // A pickup gets a full count-in. Supply its unwritten leading beats at the opening tempo.
    const missing = Math.max(0, beatsPerBar * step - (opening.end - opening.start));
    const countInBoundaries = Array.from({ length: beatsPerBar + 1 }, (_, beat) => {
        const tick = beat * step;
        return Math.min(tick, missing) * 60 / (source.division * bpm)
            + secondsAt(firstTick + Math.max(0, tick - missing)) - secondsAt(firstTick);
    });
    return { midi, bpm, beatsPerBar, beatUnit, countInBoundaries };
}
