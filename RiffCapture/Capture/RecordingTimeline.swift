import Foundation

enum RecordingTrack: String, Codable, CaseIterable {
    case video, guitar, backing, metronome

    var linksToPictureOrInput: Bool { self == .video || self == .guitar }
}

enum RecordingEdge {
    case start, end
}

struct RecordingClip: Codable, Equatable, Identifiable {
    var id = UUID()
    let track: RecordingTrack
    // Source time is on the original recording clock, including any input or backing delay.
    var sourceStart: Double
    var start: Double
    var duration: Double
    var linkID: UUID?

    var end: Double { start + duration }
}

struct RecordingTimeline: Codable, Equatable {
    private(set) var clips: [RecordingClip]
    private let sourceDuration: Double
    private static let tolerance = 0.000001

    var duration: Double { clips.map(\.end).max() ?? 0 }

    static func initial(selection: ClosedRange<Double>, hasAudio: Bool, hasBacking: Bool,
                        sourceDuration: Double? = nil, hasVideo: Bool = true, hasMetronome: Bool = false) -> Self {
        let link = hasAudio && hasVideo ? UUID() : nil
        let length = selection.upperBound - selection.lowerBound
        var tracks = [RecordingTrack]()
        if hasVideo { tracks.append(.video) }
        if hasAudio { tracks.append(.guitar) }
        if hasBacking { tracks.append(.backing) }
        if hasMetronome { tracks.append(.metronome) }
        let clips = tracks.map { track in
            RecordingClip(track: track, sourceStart: selection.lowerBound, start: 0, duration: length,
                          linkID: track.linksToPictureOrInput ? link : nil)
        }
        return Self(clips: clips, sourceDuration: sourceDuration ?? selection.upperBound)
    }

    func validate(sourceDuration actualDuration: Double) throws {
        guard !clips.isEmpty, actualDuration.isFinite, actualDuration > 0,
              sourceDuration.isFinite, sourceDuration > 0, sourceDuration <= actualDuration + Self.tolerance,
              Set(clips.map(\.id)).count == clips.count else {
            throw CaptureError.message("时间线为空或与原始录制不匹配。")
        }
        for track in RecordingTrack.allCases {
            var previousEnd = 0.0
            var links = Set<UUID>()
            for clip in clips.filter({ $0.track == track }).sorted(by: { $0.start < $1.start }) {
                guard clip.sourceStart.isFinite, clip.sourceStart >= 0, clip.start.isFinite, clip.start >= 0,
                      clip.duration.isFinite, clip.duration >= 1.0 / 60_000, clip.end.isFinite,
                      clip.end < Double(Int64.max) / 60_000,
                      clip.sourceStart + clip.duration <= sourceDuration + Self.tolerance else {
                    throw CaptureError.message("片段超出了原素材或时间线范围。")
                }
                guard clip.start >= previousEnd - Self.tolerance else {
                    throw CaptureError.message("同一轨道的片段不能重叠。")
                }
                if let link = clip.linkID, !track.linksToPictureOrInput || !links.insert(link).inserted {
                    throw CaptureError.message("片段联动关系无效。")
                }
                previousEnd = clip.end
            }
        }
    }

    func videoSourceTime(at time: Double) -> Double? {
        guard let clip = clips.first(where: { $0.track == .video && $0.start <= time && time < $0.end }) else {
            return nil
        }
        return clip.sourceStart + (time - clip.start)
    }

    private func clip(_ id: UUID) throws -> RecordingClip {
        guard let clip = clips.first(where: { $0.id == id }) else { throw CaptureError.message("请先选择片段。") }
        return clip
    }

    // Pair only the same section of the captured picture and original input. Their
    // timeline positions may differ after the user adjusts synchronization.
    func canPair(_ first: RecordingClip, with second: RecordingClip) -> Bool {
        first.track != second.track && first.track.linksToPictureOrInput && second.track.linksToPictureOrInput
            && abs(first.sourceStart - second.sourceStart) <= Self.tolerance
            && abs(first.duration - second.duration) <= Self.tolerance
    }

    func partner(of clip: RecordingClip) -> RecordingClip? {
        guard let link = clip.linkID else { return nil }
        return clips.first { $0.linkID == link && canPair(clip, with: $0) }
    }

    private func group(for clip: RecordingClip, linked: Bool) -> Set<UUID> {
        guard linked, let partner = partner(of: clip) else { return [clip.id] }
        return [clip.id, partner.id]
    }

    private func workingClips(for clip: RecordingClip, linked: Bool) -> [RecordingClip] {
        var result = clips
        if let link = clip.linkID, !linked || partner(of: clip) == nil {
            for i in result.indices where result[i].linkID == link { result[i].linkID = nil }
        }
        return result
    }

    mutating func pair(_ id: UUID, with otherID: UUID) throws {
        let first = try clip(id)
        let second = try clip(otherID)
        guard canPair(first, with: second) else {
            throw CaptureError.message("只能配对取自相同素材起止位置的画面和原音。")
        }
        var changed = workingClips(for: first, linked: false)
        let link = UUID()
        for i in changed.indices {
            if let previous = second.linkID, changed[i].linkID == previous { changed[i].linkID = nil }
            if changed[i].id == id || changed[i].id == otherID { changed[i].linkID = link }
        }
        try replace(with: changed)
    }

    mutating func unpair(_ id: UUID) throws {
        try replace(with: workingClips(for: clip(id), linked: false))
    }

    private mutating func replace(with changed: [RecordingClip]) throws {
        let result = Self(clips: changed, sourceDuration: sourceDuration)
        try result.validate(sourceDuration: sourceDuration)
        self = result
    }

    mutating func move(_ id: UUID, to start: Double, linked: Bool) throws {
        let selected = try clip(id)
        let members = group(for: selected, linked: linked)
        let delta = start - selected.start
        guard delta != 0 else { return }
        var changed = workingClips(for: selected, linked: linked)
        for i in changed.indices where members.contains(changed[i].id) {
            changed[i].start += delta
        }
        try replace(with: changed)
    }

    mutating func split(_ id: UUID, at time: Double, linked: Bool) throws {
        let selected = try clip(id)
        guard time > selected.start, time < selected.end else {
            throw CaptureError.message("请把播放头放到所选片段内部。")
        }
        let members = group(for: selected, linked: linked)
        let offset = time - selected.start
        let rightLink = members.count > 1 ? UUID() : nil
        var changed = workingClips(for: selected, linked: linked && members.count > 1)
        for item in clips where members.contains(item.id) {
            guard let i = changed.firstIndex(where: { $0.id == item.id }) else { continue }
            changed[i].duration = offset
            changed.append(RecordingClip(track: item.track, sourceStart: item.sourceStart + offset, start: item.start + offset,
                                         duration: item.duration - offset, linkID: rightLink))
        }
        try replace(with: changed)
    }

    mutating func trimStart(_ id: UUID, to time: Double, linked: Bool) throws {
        let selected = try clip(id)
        let members = group(for: selected, linked: linked)
        let delta = time - selected.start
        guard delta != 0 else { return }
        var changed = workingClips(for: selected, linked: linked)
        for i in changed.indices where members.contains(changed[i].id) {
            changed[i].start += delta
            changed[i].sourceStart += delta
            changed[i].duration -= delta
        }
        try replace(with: changed)
    }

    mutating func trimEnd(_ id: UUID, to time: Double, linked: Bool) throws {
        let selected = try clip(id)
        let members = group(for: selected, linked: linked)
        let delta = time - selected.end
        guard delta != 0 else { return }
        var changed = workingClips(for: selected, linked: linked)
        for i in changed.indices where members.contains(changed[i].id) {
            changed[i].duration += delta
        }
        try replace(with: changed)
    }

    mutating func remove(_ id: UUID, linked: Bool) throws {
        let selected = try clip(id)
        let members = group(for: selected, linked: linked)
        try replace(with: workingClips(for: selected, linked: linked).filter { !members.contains($0.id) })
    }

    mutating func crop(to range: ClosedRange<Double>) throws {
        guard range.lowerBound >= 0, range.upperBound <= duration + Self.tolerance,
              range.upperBound > range.lowerBound else { throw CaptureError.message("成片裁剪范围无效。") }
        let kept = clips.compactMap { clip -> RecordingClip? in
            let start = max(clip.start, range.lowerBound)
            let end = min(clip.end, range.upperBound)
            guard end - start >= 1.0 / 60_000 else { return nil }
            var result = clip
            result.sourceStart += start - clip.start
            result.start = start - range.lowerBound
            result.duration = end - start
            return result
        }
        try replace(with: kept)
    }

    mutating func align(_ id: UUID, edge: RecordingEdge, to otherID: UUID, edge targetEdge: RecordingEdge,
                        linked: Bool) throws {
        let selected = try clip(id)
        let target = try clip(otherID)
        guard !group(for: selected, linked: linked).contains(otherID) else {
            throw CaptureError.message("对齐同组片段前请先关闭联动。")
        }
        let boundary = targetEdge == .start ? target.start : target.end
        try move(id, to: edge == .start ? boundary : boundary - selected.duration, linked: linked)
    }

    /// Touch edits are evaluated from the timeline at gesture start; no draft can alter the source.
    func dragged(_ id: UUID, edge: RecordingEdge?, to proposed: Double, linked: Bool,
                 playhead: Double, snapTolerance: Double) throws -> (timeline: Self, guide: Double?) {
        let clip = try self.clip(id)
        if edge == nil, clip.track == .video, let reordered = try reorderContiguousVideo(clip, to: proposed, linked: linked) {
            return (reordered, nil)
        }
        let group = self.group(for: clip, linked: linked)
        let others = clips.filter { !group.contains($0.id) }
        let baseline = edge == .end ? clip.end : clip.start
        var minimum = -Double.infinity
        var maximum = Double.infinity
        for member in clips where group.contains(member.id) {
            let minimumLength = min(member.duration, 1.0 / 60)
            switch edge {
            case .start:
                let previous = others.filter { $0.track == member.track && $0.end <= member.start + Self.tolerance }.map(\.end).max() ?? 0
                minimum = max(minimum, -member.sourceStart, previous - member.start)
                maximum = min(maximum, member.duration - minimumLength)
            case .end:
                let next = others.filter { $0.track == member.track && $0.start >= member.end - Self.tolerance }.map(\.start).min() ?? .infinity
                minimum = max(minimum, minimumLength - member.duration)
                maximum = min(maximum, sourceDuration - member.sourceStart - member.duration, next - member.end)
            case nil:
                minimum = max(minimum, -member.start)
            }
        }
        let lower = baseline + minimum
        let upper = baseline + maximum
        let target = min(max(proposed, lower), upper)
        func edited(at time: Double) throws -> Self {
            var draft = self
            switch edge {
            case .start: try draft.trimStart(id, to: time, linked: linked)
            case .end: try draft.trimEnd(id, to: time, linked: linked)
            case nil: try draft.move(id, to: time, linked: linked)
            }
            return draft
        }
        let anchors = Set([0, playhead] + others.flatMap { [$0.start, $0.end] })
        var candidates: [(position: Double, guide: Double)] = []
        for anchor in anchors {
            for offset in edge == nil ? [0.0, clip.duration] : [0.0] {
                let position = anchor - offset
                if position >= lower, position <= upper, abs(position - target) <= snapTolerance {
                    candidates.append((position, anchor))
                }
            }
        }
        candidates.sort {
            let lhs = abs($0.position - target), rhs = abs($1.position - target)
            if lhs != rhs { return lhs < rhs }
            if $0.guide != $1.guide { return $0.guide < $1.guide }
            return $0.position < $1.position
        }
        for candidate in candidates {
            if let draft = try? edited(at: candidate.position) { return (draft, candidate.guide) }
        }
        return (try edited(at: target), nil)
    }

    private func reorderContiguousVideo(_ selected: RecordingClip, to proposed: Double, linked: Bool) throws -> Self? {
        let pictures = clips.filter { $0.track == .video }.sorted { $0.start < $1.start }
        guard let index = pictures.firstIndex(where: { $0.id == selected.id }) else { return nil }
        let left = proposed < selected.start
        let center = proposed + selected.duration / 2
        var slot = index
        while (left ? slot > 0 : slot + 1 < pictures.count) {
            let next = left ? slot - 1 : slot + 1
            let neighbor = pictures[next]
            let gap = left ? pictures[slot].start - neighbor.end : neighbor.start - pictures[slot].end
            let midpoint = neighbor.start + neighbor.duration / 2
            guard abs(gap) <= Self.tolerance else { break }
            if left ? center > midpoint : center < midpoint {
                if slot == index { return self }
                break
            }
            slot = next
        }
        guard slot != index else { return nil }
        let target = pictures[slot]
        // A drop completely beyond the block can still place a clip freely in an empty gap.
        if left && proposed >= 0 && proposed + selected.duration < target.start - Self.tolerance { return nil }
        if !left && proposed > target.end + Self.tolerance { return nil }
        let destination = left ? target.start : target.end - selected.duration
        var deltas: [UUID: Double] = [:]
        var severedLinks = Set<UUID>()
        for picture in pictures[min(index, slot)...max(index, slot)] {
            let move = picture.id == selected.id ? destination - selected.start : (left ? selected.duration : -selected.duration)
            let members = group(for: picture, linked: linked)
            if members.count == 1, let link = picture.linkID { severedLinks.insert(link) }
            for member in members { deltas[member] = move }
        }
        var changed = clips
        for i in changed.indices {
            if let delta = deltas[changed[i].id] { changed[i].start += delta }
            if let link = changed[i].linkID, severedLinks.contains(link) { changed[i].linkID = nil }
        }
        var result = self
        try result.replace(with: changed)
        return result
    }
}

extension RecordingTimeline {
    func recoveredForMixedMP4(duration: Double, hasAudio: Bool) throws -> Self {
        try validate(sourceDuration: sourceDuration)
        let available = clips.compactMap { clip -> RecordingClip? in
            var kept = clip
            kept.duration = min(clip.duration, duration - clip.sourceStart)
            return kept.duration >= 1.0 / 60_000 ? kept : nil
        }
        // A baked-in mix can follow only one audio edit. Prefer surviving input cuts, then backing cuts.
        let mixedTrack: RecordingTrack? = hasAudio ? [RecordingTrack.guitar, .backing, .metronome].first { kind in
            available.contains { $0.track == kind }
        } : nil
        let videoLinks = Set(available.filter { $0.track == .video }.compactMap(\.linkID))
        let audioLinks = Set(available.filter { $0.track == mixedTrack }.compactMap(\.linkID))
        let survivingLinks = videoLinks.intersection(audioLinks)
        let recovered = available.compactMap { clip -> RecordingClip? in
            guard clip.track == .video || clip.track == mixedTrack else { return nil }
            return RecordingClip(id: clip.id, track: clip.track == .video ? .video : .guitar,
                                 sourceStart: clip.sourceStart, start: clip.start, duration: clip.duration,
                                 linkID: clip.linkID.flatMap { survivingLinks.contains($0) ? $0 : nil })
        }
        guard !recovered.isEmpty else {
            throw CaptureError.message("原 MP4 没有可恢复的已剪片段。")
        }
        let result = Self(clips: recovered, sourceDuration: duration)
        try result.validate(sourceDuration: duration)
        return result
    }
}
