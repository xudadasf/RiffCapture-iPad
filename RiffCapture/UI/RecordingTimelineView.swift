import SwiftUI

struct RecordingTimelineView: View {
    let timeline: RecordingTimeline
    @Binding var linked: Bool
    let playhead: Double
    let inputTrackName: String
    let sourceVideoURL: URL?
    let showsClipActions: Bool
    let showsAudioControls: Bool
    let audioTrack: RecordingTrack
    let selectAudio: (RecordingTrack) -> Void
    let showVolume: (RecordingTrack) -> Void
    let seek: (Double) -> Void
    let scrub: (Double) -> Void
    let apply: (RecordingTimeline) -> Void
    let report: (String) -> Void

    @State private var selectedID: UUID?
    @State private var zoom = 1.0
    @State private var dragging: UUID?
    @State private var draft: RecordingTimeline?
    @State private var snapGuide: Double?
    @State private var panOrigin: Double?
    @State private var gesturePlayhead = 0.0
    @State private var unselectedTouch: Date?
    @GestureState private var touchingClip = false
    @GestureState private var magnifying = false
    @State private var pinchOrigin: Double?
    @State private var discardClipDrag = false
    @State private var discardRulerDrag = false

    @ScaledMetric(relativeTo: .caption) private var labelWidth: CGFloat = 78
    @ScaledMetric(relativeTo: .caption) private var rowHeight: CGFloat = 44
    private var tracks: [RecordingTrack] {
        RecordingTrack.allCases.filter { track in timeline.clips.contains { $0.track == track } }
    }
    private var selected: RecordingClip? {
        timeline.clips.first { $0.id == selectedID } ?? timeline.clips.first
    }
    private var extent: Double { 2 * max(1, timeline.duration) }
    private var span: Double { extent / zoom }
    private var origin: Double { playhead - span / 2 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("时间线").font(.headline)
                Spacer()
                Button { zoomBy(0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .accessibilityLabel("缩小时间线")
                    .accessibilityValue("\(Int((zoom * 100).rounded()))%")
                    .disabled(zoom <= 1)
                Button { zoomBy(2) } label: { Image(systemName: "plus.magnifyingglass") }
                    .accessibilityLabel("放大时间线")
                    .accessibilityValue("\(Int((zoom * 100).rounded()))%")
                    .disabled(span <= 0.25)
                if showsClipActions {
                    Button {
                        linked.toggle()
                    } label: {
                        Label(linked ? "联动编辑" : "独立编辑", systemImage: linked ? "link" : "scissors")
                    }
                    .tint(linked ? CapturePalette.accent : CapturePalette.secondaryText)
                    .disabled(!tracks.contains(.video) || !tracks.contains(.guitar))
                }
            }
            .buttonStyle(.bordered)
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("时间").font(.caption).foregroundStyle(.secondary).frame(height: 25)
                    ForEach(tracks, id: \.self) { track in
                        Text(title(of: track)).font(.caption.weight(.medium)).lineLimit(2)
                            .frame(height: rowHeight)
                    }
                }.frame(width: labelWidth, alignment: .leading)
                GeometryReader { geo in
                    let width = max(1, geo.size.width)
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: 3) {
                            ruler(width: width)
                            ForEach(tracks, id: \.self) { track in lane(track, width: width) }
                        }
                        Rectangle().fill(.white).frame(width: 2)
                            .overlay(alignment: .top) {
                                RoundedRectangle(cornerRadius: 2).fill(.white).frame(width: 8, height: 8)
                            }
                            .shadow(color: .black.opacity(0.65), radius: 1)
                            .offset(x: (width - 2) / 2)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("播放头")
                            .accessibilityValue(Self.time(playhead))
                            .accessibilityIdentifier("timeline.playhead")
                            .allowsHitTesting(false)
                        if let guide = snapGuide {
                            Rectangle().fill(CapturePalette.accent).frame(width: 2)
                                .offset(x: point(guide, width: width) - 1).allowsHitTesting(false)
                        }
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .simultaneousGesture(timelinePinch)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("timeline.surface")
                }
            }
            .frame(height: 25 + CGFloat(tracks.count) * (rowHeight + 3))
            if showsClipActions, let clip = selected { actions(for: clip) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(CapturePalette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(CapturePalette.border).allowsHitTesting(false) }
        .onChange(of: touchingClip) { _, touching in
            if !touching, dragging != nil {
                dragging = nil
                draft = nil
                snapGuide = nil
                unselectedTouch = nil
                panOrigin = nil
            }
        }
        .onChange(of: magnifying) { _, active in
            if !active { pinchOrigin = nil }
        }
    }

    private func ruler(width: CGFloat) -> some View {
        Canvas { context, size in
            let approximate = span * 80 / Double(width)
            let magnitude = pow(10, floor(log10(approximate)))
            let major = ([1.0, 2, 5, 10].first { $0 * magnitude >= approximate } ?? 10) * magnitude
            let step = major / 5
            let first = Int(ceil(max(0, origin) / step))
            let last = Int(floor(min(timeline.duration, origin + span) / step))
            guard first <= last else { return }
            for tick in first...last {
                let time = Double(tick) * step
                let x = point(time, width: width)
                let labeled = tick.isMultiple(of: 5)
                let tickHeight: CGFloat = labeled ? 7 : 3
                context.fill(Path(CGRect(x: x, y: size.height - tickHeight, width: 1, height: tickHeight)),
                             with: .color(CapturePalette.secondaryText))
                if labeled {
                    let label = Text(Self.time(time, hundredths: major < 0.1)).font(.caption2.monospacedDigit())
                        .foregroundColor(CapturePalette.secondaryText)
                    context.draw(label, at: CGPoint(x: x + 4, y: 0), anchor: .topLeading)
                }
            }
        }
        .frame(width: width, height: 25)
        .contentShape(Rectangle())
        .gesture(scrub(width: width))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("时间游标")
        .accessibilityValue(Self.time(playhead))
        .accessibilityIdentifier("timeline.ruler")
        .accessibilityAdjustableAction { direction in
            seek(playhead + (direction == .increment ? 0.1 : -0.1))
        }
    }

    private func scrub(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if panOrigin == nil {
                    discardRulerDrag = pinchOrigin != nil
                    panOrigin = playhead
                }
                guard !discardRulerDrag, pinchOrigin == nil else { return }
                if abs(value.translation.width) >= 3 { scrub(to: value, width: width) }
            }
            .onEnded { value in
                if !discardRulerDrag, pinchOrigin == nil, abs(value.translation.width) < 3 {
                    seek(min(timeline.duration, max(0, origin + Double(value.location.x / width) * span)))
                } else if !discardRulerDrag, pinchOrigin == nil {
                    scrub(to: value, width: width, finished: true)
                }
                panOrigin = nil
                discardRulerDrag = false
            }
    }

    private var timelinePinch: some Gesture {
        MagnifyGesture(minimumScaleDelta: 0)
            .updating($magnifying) { _, active, _ in active = true }
            .onChanged { value in
                if pinchOrigin == nil {
                    pinchOrigin = zoom
                    if dragging != nil { discardClipDrag = true }
                    if panOrigin != nil { discardRulerDrag = true }
                    draft = nil
                    snapGuide = nil
                    seek(playhead)
                }
                guard let anchor = pinchOrigin else { return }
                zoom = min(max(1, anchor * Double(value.magnification)), max(1, extent / 0.25))
            }
            .onEnded { _ in pinchOrigin = nil }
    }

    private func scrub(to value: DragGesture.Value, width: CGFloat, finished: Bool = false) {
        let anchor = panOrigin ?? playhead
        panOrigin = anchor
        let time = min(timeline.duration, max(0, anchor - Double(value.translation.width / width) * span))
        if finished { seek(time) } else { scrub(time) }
    }

    private func lane(_ track: RecordingTrack, width: CGFloat) -> some View {
        let previewClips = Dictionary(uniqueKeysWithValues: (draft?.clips ?? []).map { ($0.id, $0) })
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4).fill(CapturePalette.raised)
                .gesture(scrub(width: width))
            if track == .video, let sourceVideoURL {
                RecordingTimelineFilmstrip(source: sourceVideoURL, clips: (draft ?? timeline).clips,
                                           origin: origin, span: span, width: width, height: rowHeight - 2,
                                           samplingEnabled: !magnifying)
                    .id(sourceVideoURL)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            ForEach(timeline.clips.filter { $0.track == track }) { clip in
                let visible = previewClips[clip.id] ?? clip
                let left = max(0, point(visible.start, width: width))
                let right = min(width, point(visible.end, width: width))
                if right > left || dragging == clip.id {
                    clipBody(visible, width: max(1, right - left))
                        .offset(x: left)
                        .gesture(clipGesture(clip, edge: nil, width: width))
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAddTraits(showsClipActions && selected?.id == clip.id ? .isSelected : [])
                        .accessibilityIdentifier("timeline.clip.\(clip.id.uuidString)")
                        .accessibilityLabel("\(title(of: track))，从 \(Self.time(visible.start)) 到 \(Self.time(visible.end))")
                        .accessibilityAction {
                            select(clip)
                        }
                }
            }
            if showsClipActions, let clip = selected, clip.track == track {
                let visible = previewClips[clip.id] ?? clip
                let head = point(visible.start, width: width), tail = point(visible.end, width: width)
                let handleWidth = min(30, max(6, (tail - head) / 3))
                if head >= 0, head < width {
                    trimHandle(clip, edge: .start, width: width, hitWidth: handleWidth).offset(x: head)
                }
                if tail > 0, tail <= width {
                    trimHandle(clip, edge: .end, width: width, hitWidth: handleWidth).offset(x: tail - handleWidth)
                }
            }
        }
        .frame(width: width, height: rowHeight)
        .coordinateSpace(name: track.rawValue)
    }

    private func trimHandle(_ clip: RecordingClip, edge: RecordingEdge, width: CGFloat, hitWidth: CGFloat) -> some View {
        let isHead = edge == .start
        return ZStack(alignment: isHead ? .leading : .trailing) {
            Color.clear
            Capsule().fill(CapturePalette.accent).frame(width: 4, height: 20)
                .shadow(color: .black.opacity(0.75), radius: 1)
                .padding(isHead ? .leading : .trailing, min(4, hitWidth / 4))
        }
        .frame(width: hitWidth, height: rowHeight)
        .contentShape(Rectangle())
        .gesture(clipGesture(clip, edge: edge, width: width))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isHead ? "片头修剪手柄" : "片尾修剪手柄")
        .accessibilityIdentifier(isHead ? "timeline.trim.start" : "timeline.trim.end")
        .accessibilityAdjustableAction { direction in
            let time = isHead ? clip.start : clip.end
            let target = time + (direction == .increment ? 0.1 : -0.1)
            if let result = try? timeline.dragged(clip.id, edge: edge, to: target, linked: linked,
                                                  playhead: playhead, snapTolerance: 0) {
                apply(result.timeline)
            }
        }
    }

    private func clipGesture(_ clip: RecordingClip, edge: RecordingEdge?, width: CGFloat) -> some Gesture {
        let initial = edge == .end ? clip.end : clip.start
        func update(_ distance: CGFloat, committing: Bool = false) {
            let target = initial + Double(distance / width) * span
            do {
                let result = try timeline.dragged(clip.id, edge: edge, to: target, linked: linked,
                                                  playhead: gesturePlayhead, snapTolerance: min(0.25, 8 * span / Double(width)))
                draft = result.timeline
                snapGuide = result.guide
                if committing, result.timeline != timeline { apply(result.timeline) }
            } catch {
                draft = nil
                snapGuide = nil
                if committing { report(error.localizedDescription) }
            }
        }
        return DragGesture(minimumDistance: 0, coordinateSpace: .named(clip.track.rawValue))
            .updating($touchingClip) { _, touching, _ in touching = true }
            .onChanged { value in
                if dragging == nil {
                    discardClipDrag = pinchOrigin != nil
                    unselectedTouch = edge == nil && selectedID != clip.id ? value.time : nil
                    dragging = clip.id
                    gesturePlayhead = playhead
                }
                guard !discardClipDrag, pinchOrigin == nil else { return }
                if abs(value.translation.width) >= 3 {
                    // On an unselected clip a swipe scrubs. Holding it first picks it up.
                    if !showsClipActions || panOrigin != nil {
                        scrub(to: value, width: width)
                    } else if let began = unselectedTouch, value.time.timeIntervalSince(began) < 0.35 {
                        scrub(to: value, width: width)
                    } else {
                        unselectedTouch = nil
                        if draft == nil { seek(gesturePlayhead) }
                        selectedID = clip.id
                        update(value.translation.width)
                    }
                }
            }
            .onEnded { value in
                defer {
                    dragging = nil
                    draft = nil
                    snapGuide = nil
                    panOrigin = nil
                    unselectedTouch = nil
                    discardClipDrag = false
                }
                guard !discardClipDrag, pinchOrigin == nil, dragging == clip.id else { return }
                if panOrigin != nil || (!showsClipActions && abs(value.translation.width) >= 3) {
                    scrub(to: value, width: width, finished: true)
                } else if abs(value.translation.width) >= 3 {
                    update(value.translation.width, committing: true)
                } else {
                    select(clip)
                    if edge != nil { seek(initial) }
                    else if !showsClipActions && !showsAudioControls { seek(origin + Double(value.location.x / width) * span) }
                }
            }
    }

    private func select(_ clip: RecordingClip) {
        selectedID = clip.id
        if clip.track != .video { selectAudio(clip.track) }
    }

    private func clipBody(_ clip: RecordingClip, width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(clip.track == .video && sourceVideoURL != nil
                    ? Color.clear : color(of: clip.track).opacity(selected?.id == clip.id ? 1 : 0.72))
            .overlay(alignment: .leading) {
                if clip.track != .video, width > 78 {
                    Text("\(Self.time(clip.start))  ·  \(Self.time(clip.duration))")
                        .font(.caption2.monospacedDigit()).lineLimit(1).padding(.horizontal, 12)
                        .foregroundStyle(.white)
                }
            }
            .overlay {
                let active = (showsClipActions && selected?.id == clip.id) || (showsAudioControls && audioTrack == clip.track)
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(active ? CapturePalette.accent : CapturePalette.border, lineWidth: active ? 2 : 1)
            }
            .frame(width: width, height: rowHeight - 2)
            .contentShape(Rectangle())
    }

    private func actions(for clip: RecordingClip) -> some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(tracks, id: \.self) { track in
                    Section(title(of: track)) {
                        ForEach(timeline.clips.filter { $0.track == track }.sorted { $0.start < $1.start }) { option in
                            Button("\(Self.time(option.start)) – \(Self.time(option.end))") {
                                select(option)
                            }
                        }
                    }
                }
                Section("所选片段") {
                    Button("游标到片头") { seek(clip.start) }
                    Button("游标到片尾") { seek(clip.end) }
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title(of: clip.track)).fontWeight(.semibold)
                    Text("\(Self.time(clip.start)) – \(Self.time(clip.end))")
                        .font(.caption.monospacedDigit()).foregroundStyle(CapturePalette.secondaryText)
                }
                .lineLimit(1)
            }
            .accessibilityLabel("选择片段")
            .accessibilityValue("\(title(of: clip.track))，\(Self.time(clip.start)) 至 \(Self.time(clip.end))")
            Spacer()
            let inside = playhead > clip.start && playhead < clip.end
            Button("分割", systemImage: "scissors") {
                change { try $0.split(clip.id, at: playhead, linked: linked) }
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(CapturePalette.canvas)
            .disabled(!inside)
            if clip.track != .video {
                Button("音量", systemImage: "speaker.wave.2") { showVolume(clip.track) }
                    .accessibilityIdentifier("timeline.volume")
            }
            if clip.track.linksToPictureOrInput && tracks.contains(.guitar) && tracks.contains(.video) {
                if timeline.partner(of: clip) != nil {
                    Button("分离音画", systemImage: "waveform") {
                        change { try $0.unpair(clip.id) }
                        linked = false
                    }
                } else {
                    pairMenu(for: clip)
                }
            }
            let targets = timeline.clips.filter { $0.id != clip.id }
            Menu {
                ForEach(targets) { target in
                    Menu("\(title(of: target.track))  \(Self.time(target.start)) – \(Self.time(target.end))") {
                        if target.track != clip.track {
                            Button("片头对齐") { align(clip, edge: .start, to: target, edge: .start) }
                            Button("片尾对齐") { align(clip, edge: .end, to: target, edge: .end) }
                        }
                        Button("所选片头接到此片尾") { align(clip, edge: .start, to: target, edge: .end) }
                        Button("所选片尾接到此片头") { align(clip, edge: .end, to: target, edge: .start) }
                    }
                }
            } label: { Label("对齐到", systemImage: "align.horizontal.left") }
                .disabled(targets.isEmpty)
            Menu {
                Section("裁剪所选片段") {
                    Button("游标设为片头") { change { try $0.trimStart(clip.id, to: playhead, linked: linked) } }
                        .disabled(playhead >= clip.end)
                    Button("游标设为片尾") { change { try $0.trimEnd(clip.id, to: playhead, linked: linked) } }
                        .disabled(playhead <= clip.start)
                }
                Section("全部轨道") {
                    Button("裁去游标之前") {
                        change(seekAfter: 0) { try $0.crop(to: playhead...timeline.duration) }
                    }.disabled(playhead <= 0 || playhead >= timeline.duration)
                    Button("裁去游标之后") {
                        change { try $0.crop(to: 0...playhead) }
                    }.disabled(playhead <= 0 || playhead >= timeline.duration)
                }
                Divider()
                Button(role: .destructive) {
                    change { try $0.remove(clip.id, linked: linked) }
                } label: { Label("删除片段", systemImage: "trash") }
            } label: {
                Label("更多片段操作", systemImage: "ellipsis").labelStyle(.iconOnly)
            }
            .accessibilityLabel("更多片段操作")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .font(.subheadline)
        .padding(.top, 3)
    }

    private func change(seekAfter: Double? = nil, _ operation: (inout RecordingTimeline) throws -> Void) {
        var revised = timeline
        do {
            try operation(&revised)
            apply(revised)
            if let seekAfter { seek(seekAfter) }
        } catch { report(error.localizedDescription) }
    }

    private func pairMenu(for clip: RecordingClip) -> some View {
        let matches = timeline.clips.filter { timeline.canPair(clip, with: $0) }
        return Menu {
            ForEach(matches) { match in
                Button("联动\(title(of: match.track))  \(Self.time(match.start)) – \(Self.time(match.end))") {
                    change { try $0.pair(clip.id, with: match.id) }
                    linked = true
                }
            }
            if matches.isEmpty {
                Text("请先将画面和原音分割为相同的素材区间。")
            }
        } label: {
            Label("配对片段", systemImage: "link")
        }
    }

    private func align(_ clip: RecordingClip, edge: RecordingEdge, to target: RecordingClip, edge targetEdge: RecordingEdge) {
        var revised = timeline
        do {
            // A cross-track alignment moves only the selected side; same-track joins
            // keep its paired sound/picture with it when the user enabled linked editing.
            let movePair = linked && clip.track == target.track
            try revised.align(clip.id, edge: edge, to: target.id, edge: targetEdge, linked: movePair)
            apply(revised)
        } catch { report(error.localizedDescription) }
    }

    private func zoomBy(_ factor: Double) {
        zoom = min(max(1, zoom * factor), max(1, extent / 0.25))
    }

    private func point(_ time: Double, width: CGFloat) -> CGFloat {
        CGFloat((time - origin) / span) * width
    }

    private func title(of track: RecordingTrack) -> String {
        switch track {
        case .video: return "画面"
        case .guitar: return inputTrackName
        case .backing: return "伴奏"
        case .metronome: return "节拍器"
        }
    }

    private func color(of track: RecordingTrack) -> Color {
        switch track {
        case .video: return Color(red: 0.27, green: 0.36, blue: 0.45)
        case .guitar: return Color(red: 0.19, green: 0.36, blue: 0.34)
        case .backing: return Color(red: 0.35, green: 0.29, blue: 0.37)
        case .metronome: return Color(red: 0.43, green: 0.31, blue: 0.19)
        }
    }

    private static func time(_ seconds: Double, hundredths: Bool = false) -> String {
        let scale = hundredths ? 100 : 10
        let ticks = Int((max(0, seconds) * Double(scale)).rounded())
        return String(format: hundredths ? "%02d:%02d.%02d" : "%02d:%02d.%d",
                      ticks / (60 * scale), ticks / scale % 60, ticks % scale)
    }
}
