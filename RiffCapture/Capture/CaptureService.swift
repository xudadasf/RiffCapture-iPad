import AVFoundation
import Combine
import UIKit

final class CaptureService: NSObject, ObservableObject {
    static let missingUSBMessage = "未检测到 USB 音频输入，请检查声卡连接。"
    let session = AVCaptureSession()
    let usbInputMeter = USBInputMeter()
    @Published private(set) var phase: CapturePhase = .idle
    @Published private(set) var statusMessage = "选择音源后准备录制"
    @Published private(set) var inputName = "尚未连接"
    @Published private(set) var isUSBInput = false
    @Published private(set) var monitorMode: USBMonitorMode = .off
    @Published private(set) var monitorMessage = ""
    @Published private(set) var elapsedSeconds: Double = 0
    @Published private(set) var countInBeat: Int?
    @Published private(set) var playbackSeconds: Double = 0
    @Published private(set) var transportID: UUID?
    @Published private(set) var inputStatsDescription = "尚未收到音频采样"
    var onRecordingFinished: ((Result<CapturedTake, Error>) -> Void)?

    private let controlQueue = DispatchQueue(label: "RiffCapture.session")
    private let sampleQueue = DispatchQueue(label: "RiffCapture.samples", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    // Session state belongs to controlQueue; activeTake belongs only to sampleQueue.
    private var controlPhase: CapturePhase = .idle
    private var activeTake: TakeWriter?
    private var startupTrace: CaptureStartupTrace? // sampleQueue
    private var startupSequence = 0 // controlQueue
    private var generation = 0
    private var wantsPreview = false
    private var selectedInput: AVAudioSessionPortDescription?
    private var routeSignature = ""
    private var orientation: AVCaptureVideoOrientation = .landscapeRight
    private var observations: [NSObjectProtocol] = []
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var playbackEngine = RecordingPlaybackEngine()
    private var monitorGain: Float = 0.5
    // These two properties are read and written only on sampleQueue.
    private var monitorStream: USBInputMonitor?
    private var captureAudioFormat: (description: CMFormatDescription, format: AVAudioFormat)?
    private var captureVideoDimensions: CMVideoDimensions?
    private var captureGeneration: Int?
    private var sampleInput: AVAudioSessionPortDescription?
    private var activeAudioConnection: AVCaptureConnection?
    private var activeVideoConnection: AVCaptureConnection?
    private var inputStats = AudioInputStats()
    private var measuresUSBInput = false
    private var meterAnalyzer = USBInputMeterAnalyzer()
    private var frameReadiness = CaptureReadinessGate()
    private var sampleFaultQueued = false
    private var sampleInputVerified = false
    private var transportTimer: DispatchSourceTimer?
    private var recordingStartHostTime: UInt64?
    private var runID: UUID?
    private var finishingID: UUID?
    private var takeSnapshots: [URL] = []
    private var routeWait: CaptureRouteWait?
    private var healthTimer: DispatchSourceTimer?
    private var frameDeadline: Double?
    private var lastStatsPublication: Double = 0
    private var lastStatsLog: Double = 0
    private var captureLease: UUID?
    private var previewRequest: (source: CaptureAudioSource, camera: AVCaptureDevice.Position)?
    private var previewMode: RecordingMode = .video // controlQueue
    private var audioInterrupted = false
    private var captureInterrupted = false
    private var recoveryPending = false
    private var automaticRecoveryUsed = false

    override init() {
        super.init()
        let center = NotificationCenter.default
        observations.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            self?.sampleQueue.async { [weak self] in
                guard let self, let stream = self.monitorStream, !stream.matches(AVAudioSession.sharedInstance().currentRoute) else { return }
                self.muteMonitor(stream, message: "声卡或监听输出已改变，软件返听已关闭。")
            }
            self?.controlQueue.async { [weak self] in
                AudioDiagnostics.shared.record("capture.routeChanged")
                self?.handleRouteChange(reason: reason)
            }
        })
        observations.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            self?.controlQueue.async { [weak self] in
                guard let self else { return }
                self.audioInterrupted = AVAudioSession.InterruptionType(rawValue: raw) == .began
                AudioDiagnostics.shared.record("capture.audioInterruption \(self.audioInterrupted ? "began" : "ended")")
                if self.audioInterrupted {
                    self.interruptOnQueue("音频被其他应用中断，录制已停止。")
                } else {
                    self.requestPreviewRecovery(newEvent: true)
                }
            }
        })
        observations.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] _ in
            self?.controlQueue.async { [weak self] in
                self?.captureInterrupted = true
                self?.interruptOnQueue("采集设备暂时不可用，录制已停止。")
            }
        })
        observations.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.controlQueue.async { [weak self] in
                self?.captureInterrupted = false
                self?.requestPreviewRecovery(newEvent: true)
            }
        })
        observations.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.controlQueue.async { [weak self] in
                AudioDiagnostics.shared.record("capture.runtimeError", error: error)
                self?.interruptOnQueue(error?.localizedDescription ?? "采集设备运行异常，已停止录制。")
                self?.requestPreviewRecovery()
            }
        })
        observations.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            self?.controlQueue.async { [weak self] in
                guard let self else { return }
                AudioDiagnostics.shared.record("capture.mediaServicesReset")
                self.interruptOnQueue("系统音频服务已重置，正在重新准备输入。")
                self.playbackEngine = RecordingPlaybackEngine()
                self.audioInterrupted = false
                self.captureInterrupted = false
                self.requestPreviewRecovery(newEvent: true)
            }
        })
        observations.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            self?.controlQueue.async { [weak self] in
                guard let self, self.playbackEngine.ownsNotification(note.object) else { return }
                AudioDiagnostics.shared.record("capture.outputConfigurationChanged running=\(self.playbackEngine.isRunning)")
                guard !self.playbackEngine.isRunning else { return }
                if self.controlPhase == .recording || self.controlPhase == .countingIn {
                    self.interruptOnQueue("音频播放输出已中断，已停止本次录制。")
                    self.requestPreviewRecovery()
                } else if self.playbackEngine.monitor != nil {
                    self.stopMonitor()
                    self.publishMonitor(.off, "音频输出已中断，请重新启用软件返听。")
                }
            }
        })
        observations.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stopPreview()
        })
    }

    deinit {
        observations.forEach(NotificationCenter.default.removeObserver)
        let captureSession = session
        let output = playbackEngine
        let lease = captureLease
        healthTimer?.cancel()
        transportTimer?.cancel()
        controlQueue.async {
            output.stopMonitoring()
            output.stop()
            if captureSession.isRunning { captureSession.stopRunning() }
            if let lease { try? AudioSessionOwner.shared.releaseCapture(token: lease) }
        }
    }

    func startPreview(source: CaptureAudioSource = .builtInMicrophone, camera: AVCaptureDevice.Position = .back,
                      mode: RecordingMode = .video) {
        controlQueue.async { [self] in
            guard controlPhase != .countingIn, controlPhase != .recording, controlPhase != .finishing else { return }
            let modeChanged = previewMode != mode
            previewRequest = (source, camera)
            previewMode = mode
            wantsPreview = true
            // A background interruption may never send an ended notification.
            // A fresh foreground/user request checks the hardware again.
            audioInterrupted = false
            captureInterrupted = !modeChanged && session.isInterrupted
            automaticRecoveryUsed = false
            recoveryPending = false
            beginPreview(source: source, camera: camera)
        }
    }

    private func beginPreview(source: CaptureAudioSource, camera: AVCaptureDevice.Position) {
        generation += 1
        let attempt = generation
        stopSession()
        let mode = previewMode
        publish(.preparing, mode == .video ? "正在检查相机与麦克风权限…" : "正在检查麦克风权限…")
        AudioDiagnostics.shared.record("capture.prepare generation=\(attempt) source=\(source.rawValue) mode=\(mode.rawValue)")
        #if targetEnvironment(simulator)
        guard mode == .audioOnly || source == .usb || AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: camera) != nil else {
            failPreparation("摄像头不可用。请在 iPad 真机上录制；模拟器可用于查看界面和测试文件合成。", generation: attempt)
            return
        }
        #endif
        Task { [weak self] in
            let permissions = await Self.permissions(for: mode, check: Self.permission(for:))
            self?.controlQueue.async { [weak self] in
                guard let self, self.generation == attempt, self.wantsPreview else { return }
                let cameraPermission = permissions.camera.map { String($0) } ?? "skipped"
                AudioDiagnostics.shared.record("capture.permissions camera=\(cameraPermission) audio=\(permissions.audio)")
                guard permissions.camera != false && permissions.audio else {
                    self.failPreparation(mode == .video ? "请在系统设置中允许 RiffCapture 使用摄像头和麦克风。" : "请在系统设置中允许 RiffCapture 使用麦克风。", generation: attempt)
                    return
                }
                guard !self.audioInterrupted, !self.captureInterrupted else {
                    self.failPreparation("系统仍在占用音频或摄像头，解除中断后会重新准备。", generation: attempt)
                    return
                }
                do {
                    self.captureLease = try AudioSessionOwner.shared.activateCapture(source: source)
                    self.publish(.preparing, "正在检测音频输入…")
                    self.selectInput(source: source, camera: camera, generation: attempt,
                                     deadline: ProcessInfo.processInfo.systemUptime + 3)
                } catch {
                    AudioDiagnostics.shared.record("capture.activationFailed", error: error)
                    self.failPreparation(error.localizedDescription, generation: attempt)
                }
            }
        }
    }

    private func selectInput(source: CaptureAudioSource, camera: AVCaptureDevice.Position, generation attempt: Int, deadline: Double) {
        guard generation == attempt, wantsPreview, controlPhase == .preparing, let lease = captureLease else { return }
        let audio = AVAudioSession.sharedInstance()
        let inputs = audio.availableInputs ?? []
        let ports = inputs.map { (type: $0.portType, name: $0.portName) }
        if let index = CaptureInputPolicy.preferredIndex(for: source, in: ports) {
            let input = inputs[index]
            do {
                try AudioSessionOwner.shared.preferInput(input, token: lease)
            } catch {
                AudioDiagnostics.shared.record("capture.preferredInputFailed", error: error)
                failPreparation(error.localizedDescription, generation: attempt)
                return
            }
            selectedInput = input
            AudioDiagnostics.shared.record("capture.inputRequested name=\(input.portName) type=\(input.portType.rawValue)")
            do {
                try configure(camera: camera, generation: attempt)
                routeWait = CaptureRouteWait(generation: attempt, inputUID: input.uid,
                                             deadline: ProcessInfo.processInfo.systemUptime + 3)
                publish(.preparing, "正在等待系统切换到所选输入…")
                waitForRoute(generation: attempt)
            } catch {
                AudioDiagnostics.shared.record("capture.configurationFailed", error: error)
                failPreparation(error.localizedDescription, generation: attempt)
            }
        } else if ProcessInfo.processInfo.systemUptime < deadline {
            controlQueue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.selectInput(source: source, camera: camera, generation: attempt, deadline: deadline)
            }
        } else if source == .usb && ports.contains(where: { $0.type == .headsetMic || $0.type == .lineIn }) {
            failPreparation("检测到有线输入，但无法确认为 USB 声卡。请查看音频诊断中的端口名称与类型。", generation: attempt)
        } else {
            failPreparation(source == .usb ? Self.missingUSBMessage : "没有可用的内置麦克风。", generation: attempt)
        }
    }

    private func waitForRoute(generation attempt: Int) {
        guard wantsPreview, controlPhase == .preparing, let wait = routeWait, wait.generation == attempt else { return }
        let audio = AVAudioSession.sharedInstance()
        let actual = audio.currentRoute.inputs.first
        switch wait.evaluate(generation: generation, actualInputUID: actual?.portType == selectedInput?.portType ? actual?.uid : nil,
                             now: ProcessInfo.processInfo.systemUptime) {
        case .cancelled: return
        case .waiting:
            controlQueue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.waitForRoute(generation: attempt)
            }
        case .timedOut:
            failPreparation("系统未能切换到所选音频输入，请检查设备后重试。", generation: attempt)
        case .matched:
            routeWait = nil
            AudioDiagnostics.shared.record("capture.actualInputMatched")
            publish(.preparing, previewMode == .video ? "正在等待有效音频和摄像头画面…" : "正在等待有效音频采样…")
            frameDeadline = ProcessInfo.processInfo.systemUptime + 5
            startHealthTimer(generation: attempt)
        }
    }

    func setOrientation(_ orientation: AVCaptureVideoOrientation) {
        controlQueue.async { [self] in
            guard controlPhase != .countingIn, controlPhase != .recording, controlPhase != .finishing else { return }
            self.orientation = orientation
            if let connection = videoOutput.connection(with: .video), connection.isVideoOrientationSupported {
                connection.videoOrientation = orientation
            }
        }
    }

    func startRecording(in directory: URL, plan requestedPlan: RecordingPlaybackPlan = .init()) {
        controlQueue.async { [self] in
            guard controlPhase == .ready, session.isRunning, let selectedInput else {
                rejectStart("采集尚未就绪或录制仍在保存，请重新准备后再开始。")
                return
            }
            guard Self.signature() == routeSignature else {
                handleRouteChange()
                rejectStart("音频设备已改变，本次录制没有开始。请重新准备音源。")
                return
            }
            guard sampleQueue.sync(execute: { frameReadiness.isReady(at: ProcessInfo.processInfo.systemUptime) }) else {
                interruptOnQueue("输入数据尚未稳定或已经停流，请重新准备后再录制。")
                rejectStart("本次录制没有开始：尚未收到持续有效的采集数据。")
                requestPreviewRecovery()
                return
            }
            publish(.countingIn, "正在准备伴奏与预备拍…")
            var preparingTake: TakeWriter?
            do {
                var plan = requestedPlan
                try plan.validate()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var backingFilename: String?
                if let source = plan.backingURL {
                    let destination = try BackingTrackStore.snapshot(source: source, in: directory)
                    takeSnapshots.append(destination)
                    plan.backingURL = destination
                    backingFilename = destination.lastPathComponent
                    if plan.backingDisplayName == nil { plan.backingDisplayName = source.lastPathComponent }
                }
                if previewMode == .video, let source = plan.scoreOverlayURL {
                    takeSnapshots.append(try RecordingScoreOverlay.snapshot(source: source, in: directory))
                }
                let playback = RecordedPlayback(
                    backingFilename: backingFilename, backingDisplayName: plan.backingDisplayName,
                    backingSourceStartSeconds: plan.backingSourceStartSeconds, backingOffsetSeconds: 0,
                    countInBars: plan.countInEnabled ? 1 : 0, bpm: plan.bpm, beatsPerBar: plan.beatsPerBar, beatUnit: plan.beatUnit,
                    scoreStartSeconds: previewMode == .video && plan.scoreOverlayURL != nil ? 0 : nil
                )
                let output = playbackEngine
                try prepareOutput(output, plan: plan)
                let formats = sampleQueue.sync { (captureAudioFormat?.format, captureVideoDimensions, sampleFaultQueued) }
                let dimensions = formats.1
                guard let audioFormat = formats.0, previewMode == .audioOnly || dimensions != nil, !formats.2 else {
                    throw CaptureError.message("播放准备过程中输入数据已中断，请重新准备音源。")
                }
                let usb = CaptureInputPolicy.isUSB(type: selectedInput.portType, name: selectedInput.portName)
                let take = try TakeWriter(directory: directory, inputName: selectedInput.portName,
                                          inputUID: selectedInput.uid, isUSBInput: usb, playback: playback, mode: previewMode,
                                          metronomePlan: plan)
                preparingTake = take
                if output.monitor != nil {
                    take.onStartupPhase = { [weak self] stage, edge in
                        guard let self else { return }
                        let endTime = edge == .end ? ProcessInfo.processInfo.systemUptime : nil
                        self.sampleQueue.sync { self.markStartup(stage, edge, operationTime: endTime) }
                    }
                }
                // Open and start the writers before choosing T0. Capture and monitoring continue throughout.
                try take.prepare(audioFormat: audioFormat, videoDimensions: dimensions)
                guard Self.signature() == routeSignature else {
                    throw CaptureError.message("录制准备过程中音频路由发生变化，请重新准备音源。")
                }
                guard output.isRunning else { throw CaptureError.message("播放输出在录制准备期间停止，请重新准备。") }
                guard let clock = session.synchronizationClock else {
                    throw CaptureError.message("无法取得录制同步时钟，请重新准备。")
                }
                let schedule = RecordingSchedule(plan: plan, countInDuration: output.countInDuration,
                                                 nowHostTime: RecordingSchedule.currentHostTime)
                let startPTS = CMSyncConvertTime(CMClockMakeHostTimeFromSystemUnits(schedule.recordingStartHostTime),
                                                from: CMClockGetHostTimeClock(), to: clock)
                guard startPTS.isNumeric else { throw CaptureError.message("无法对齐播放与录制时钟。") }
                take.arm(at: startPTS)
                if output.monitor != nil {
                    take.onStartupPhase = { [weak self] stage, edge in self?.markStartup(stage, edge) }
                }
                let id = take.recordingID
                // Arm the sample gate before any scheduled sound can start.
                try sampleQueue.sync {
                    guard !sampleFaultQueued, frameReadiness.isReady(at: ProcessInfo.processInfo.systemUptime),
                          captureAudioFormat?.format == audioFormat,
                          captureVideoDimensions?.width == dimensions?.width, captureVideoDimensions?.height == dimensions?.height else {
                        throw CaptureError.message("准备期间采集格式或输入数据已改变，请重新准备。")
                    }
                    guard RecordingSchedule.currentHostTime < schedule.countInStartHostTime else {
                        throw CaptureError.message("录制准备超时，请再次开始。")
                    }
                    activeTake = take
                }
                runID = id
                recordingStartHostTime = schedule.recordingStartHostTime
                output.schedule(schedule)
                guard output.isScheduled else {
                    let captured = sampleQueue.sync { take.stopAcceptingSamples(); return take.hasSamples }
                    if captured {
                        finishRecording(warning: "播放输出未启动，已采集的原始素材将保留。")
                        return
                    }
                    throw CaptureError.message("播放输出未启动，请重新准备。")
                }
                preparingTake = nil
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.elapsedSeconds = 0
                    self.playbackSeconds = 0
                    self.countInBeat = nil
                    self.transportID = id
                    UIApplication.shared.isIdleTimerDisabled = true
                    self.beginBackgroundTask()
                }
                startTransportTimer(id: id, schedule: schedule)
                AudioDiagnostics.shared.record("capture.recordArmed countIn=\(plan.countInEnabled) USB=\(usb)")
            } catch {
                var failure = error
                sampleQueue.sync { activeTake = nil }
                do { try preparingTake?.discardUnusedFiles() }
                catch { failure = CaptureError.message("\(failure.localizedDescription)；清理准备文件失败：\(error.localizedDescription)") }
                stopPlayback()
                for snapshot in takeSnapshots { try? FileManager.default.removeItem(at: snapshot) }
                takeSnapshots.removeAll()
                AudioDiagnostics.shared.record("capture.recordStartFailed", error: failure)
                stopSession()
                publish(.failed, failure.localizedDescription)
                DispatchQueue.main.async { [weak self, failure] in self?.onRecordingFinished?(.failure(failure)) }
            }
        }
    }

    private func prepareOutput(_ output: RecordingPlaybackEngine, plan: RecordingPlaybackPlan) throws {
        guard output.monitor != nil else {
            try output.prepare(plan)
            return
        }
        startupSequence += 1
        let sequence = startupSequence
        let trace = sampleQueue.sync {
            let trace = CaptureStartupTrace(number: sequence, lastAudioTime: frameReadiness.lastAudioHostTime, mode: frameReadiness.mode)
            startupTrace = trace
            trace.mark(.outputPrepare, .begin, monitor: monitorStream, pcmFrames: inputStats.frames)
            return trace
        }
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            let end = ProcessInfo.processInfo.systemUptime
            sampleQueue.sync {
                trace.setPrepareStartTime(start)
                trace.mark(.outputPrepare, .end, operationTime: end, monitor: monitorStream, pcmFrames: inputStats.frames)
            }
            sampleQueue.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self, weak trace] in
                guard let self, let trace, self.startupTrace === trace else { return }
                self.markStartup(.outputPrepareSettled, .point)
            }
        }
        try output.prepare(plan)
    }

    // Writer phase callbacks and audio arrival measurements run on sampleQueue only.
    private func markStartup(_ stage: CaptureStartupTrace.Stage, _ edge: CaptureStartupTrace.Edge, operationTime: Double? = nil) {
        guard let trace = startupTrace else { return }
        if trace.mark(stage, edge, operationTime: operationTime, monitor: monitorStream, pcmFrames: inputStats.frames) {
            sampleQueue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self, weak trace] in
                guard let self, let trace, self.startupTrace === trace else { return }
                self.finishStartupTrace(.settled)
            }
        }
    }

    private func finishStartupTrace(_ stage: CaptureStartupTrace.Stage) {
        guard let trace = startupTrace else { return }
        trace.mark(stage, .point, monitor: monitorStream, pcmFrames: inputStats.frames)
        startupTrace = nil
        trace.publish()
    }

    func setPlaybackEnabled(metronome: Bool, scoreAudio: Bool) {
        controlQueue.async { [weak self] in
            self?.playbackEngine.setEnabled(metronome: metronome, scoreAudio: scoreAudio)
        }
    }

    func setMonitorMix(backing: Float, click: Float) {
        controlQueue.async { [weak self] in self?.playbackEngine.setMonitorMix(backing: backing, click: click) }
    }

    func setMonitorMode(_ mode: USBMonitorMode) {
        controlQueue.async { [self] in
            stopMonitor()
            guard mode != .off else { return }
            guard [.ready, .countingIn, .recording].contains(controlPhase),
                  let selectedInput, CaptureInputPolicy.isUSB(type: selectedInput.portType, name: selectedInput.portName) else {
                publishMonitor(.off, "请先准备 USB 声卡输入。")
                return
            }
            guard mode == .software else { publishMonitor(.hardware, ""); return }
            let session = AVAudioSession.sharedInstance()
            let route = session.currentRoute
            guard let actual = route.inputs.first, actual.uid == selectedInput.uid, actual.portType == selectedInput.portType,
                  USBInputMonitor.allows(input: actual.portType, inputName: actual.portName, outputs: route.outputs.map(\.portType)) else {
                publishMonitor(.off, "软件返听需要 USB 输入，并使用声卡输出或有线耳机。")
                return
            }
            let captured = sampleQueue.sync { (captureAudioFormat?.format, frameReadiness.isReady(at: ProcessInfo.processInfo.systemUptime)) }
            guard captured.1, let actualFormat = captured.0,
                  let format = AVAudioFormat(standardFormatWithSampleRate: actualFormat.sampleRate, channels: actualFormat.channelCount) else {
                publishMonitor(.off, "USB 输入尚未提供音频格式，请稍后重试。")
                return
            }
            do {
                let stream = try playbackEngine.startMonitoring(inputUID: selectedInput.uid, format: format, gain: monitorGain)
                guard playbackEngine.isRunning, Self.signature() == routeSignature else {
                    playbackEngine.stopMonitoring()
                    throw CaptureError.message("监听输出启动时设备状态改变，请重新准备音源。")
                }
                sampleQueue.sync { monitorStream = stream }
                publishMonitor(.software, "输出：\(route.outputs.map(\.portName).joined(separator: "、"))")
            } catch { publishMonitor(.off, error.localizedDescription) }
        }
    }

    func setMonitorGain(_ gain: Float) {
        controlQueue.async { [self] in
            monitorGain = min(1, max(0, gain))
            playbackEngine.monitor?.node.volume = monitorGain
        }
    }

    private func publishMonitor(_ mode: USBMonitorMode, _ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.monitorMode = mode
            self?.monitorMessage = message
        }
    }

    private func stopMonitor() {
        let stream = sampleQueue.sync {
            let stream = monitorStream
            monitorStream = nil
            return stream
        }
        playbackEngine.stopMonitoring()
        if let stream { logMonitorFrames(stream) }
        publishMonitor(.off, "")
    }

    // Called on the control queue. Counters belong to the capture sample queue.
    private func logMonitorFrames(_ stream: USBInputMonitor) {
        let (scheduled, dropped) = sampleQueue.sync { (stream.scheduledFrames, stream.droppedFrames) }
        AudioDiagnostics.shared.record("monitor.frames scheduled=\(scheduled) dropped=\(dropped) underrun=\(stream.underrunFrames)")
    }

    // Mute pending playback immediately on the sample queue, even during a long take preparation.
    private func muteMonitor(_ stream: USBInputMonitor, message: String) {
        stream.node.volume = 0
        monitorStream = nil
        controlQueue.async { [weak self] in
            guard let self, self.playbackEngine.monitor === stream else { return }
            AudioDiagnostics.shared.record("capture.monitorStopped \(message)")
            self.logMonitorFrames(stream)
            self.playbackEngine.stopMonitoring()
            self.publishMonitor(.off, message)
        }
    }

    func stopRecording() {
        controlQueue.async { [self] in finishRecording(warning: nil) }
    }

    private func rejectStart(_ message: String) {
        let error = CaptureError.message(message)
        AudioDiagnostics.shared.record("capture.recordStartRejected phase=\(controlPhase.rawValue)", error: error)
        DispatchQueue.main.async { [weak self] in
            self?.onRecordingFinished?(.failure(error))
        }
    }

    func stopPreview(completion: @escaping () -> Void = {}) {
        controlQueue.async { [self] in
            wantsPreview = false
            previewRequest = nil
            recoveryPending = false
            generation += 1
            if controlPhase == .recording || controlPhase == .countingIn {
                finishRecording(warning: "离开录制页面或进入后台，已保存此前片段。")
            }
            stopSession()
            if controlPhase != .finishing { publish(.idle, "录制已暂停，重新准备后可继续") }
            DispatchQueue.main.async(execute: completion)
        }
    }

    static func permissions(for mode: RecordingMode, check: (AVMediaType) async -> Bool) async -> (camera: Bool?, audio: Bool) {
        let camera: Bool? = mode == .video ? await check(.video) : nil
        let audio = camera == false ? false : await check(.audio)
        return (camera, audio)
    }

    private static func permission(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: mediaType)
        default: return false
        }
    }

    private func configure(camera: AVCaptureDevice.Position, generation attempt: Int) throws {
        guard let input = selectedInput, captureLease != nil else {
            throw CaptureError.message("音频输入准备已失效，请重新准备。")
        }
        guard let audioDevice = AVCaptureDevice.default(for: .audio) else {
            throw CaptureError.message("当前录音设备不可用。")
        }
        let microphoneInput = try AVCaptureDeviceInput(device: audioDevice)
        session.beginConfiguration()
        do {
            session.inputs.forEach(session.removeInput)
            session.outputs.forEach(session.removeOutput)
            session.usesApplicationAudioSession = true
            session.automaticallyConfiguresApplicationAudioSession = false
            if previewMode == .video {
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: camera) else {
                    throw CaptureError.message("摄像头不可用。")
                }
                let cameraInput = try AVCaptureDeviceInput(device: device)
                if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
                guard session.canAddInput(cameraInput) else { throw CaptureError.message("无法添加摄像头。") }
                session.addInput(cameraInput)
                videoOutput.alwaysDiscardsLateVideoFrames = true
                videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                guard session.canAddOutput(videoOutput) else { throw CaptureError.message("无法建立画面采集通道。") }
                session.addOutput(videoOutput)
                videoOutput.setSampleBufferDelegate(self, queue: sampleQueue)
            }
            guard session.canAddInput(microphoneInput) else { throw CaptureError.message("无法添加当前录音设备。") }
            session.addInput(microphoneInput)
            guard session.canAddOutput(audioOutput) else { throw CaptureError.message("无法建立音频采集通道。") }
            session.addOutput(audioOutput)
            audioOutput.setSampleBufferDelegate(self, queue: sampleQueue)
            if let connection = videoOutput.connection(with: .video) {
                if connection.isVideoOrientationSupported { connection.videoOrientation = orientation }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
            }
            session.commitConfiguration()
        } catch {
            session.commitConfiguration()
            throw error
        }
        let videoConnection = videoOutput.connection(with: .video)
        guard let audioConnection = audioOutput.connection(with: .audio), previewMode == .audioOnly || videoConnection != nil else {
            throw CaptureError.message("采集连接没有建立。")
        }
        sampleQueue.sync {
            captureGeneration = attempt
            sampleInput = input
            measuresUSBInput = CaptureInputPolicy.isUSB(type: input.portType, name: input.portName)
            activeAudioConnection = audioConnection
            activeVideoConnection = videoConnection
            captureAudioFormat = nil
            captureVideoDimensions = nil
            inputStats = AudioInputStats()
            frameReadiness = CaptureReadinessGate(mode: previewMode)
            sampleFaultQueued = false
            sampleInputVerified = false
        }
        session.startRunning()
        AudioDiagnostics.shared.record("capture.started generation=\(attempt) running=\(session.isRunning)")
        guard session.isRunning else { throw CaptureError.message("采集没有启动，请重新准备。") }
    }

    private static func signature() -> String {
        let audio = AVAudioSession.sharedInstance()
        return (audio.currentRoute.inputs + audio.currentRoute.outputs).map(\.uid).joined(separator: "|")
    }

    private func startHealthTimer(generation attempt: Int) {
        healthTimer?.cancel()
        lastStatsPublication = 0
        lastStatsLog = 0
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.checkCaptureHealth(generation: attempt) }
        healthTimer = timer
        timer.resume()
    }

    private func checkCaptureHealth(generation attempt: Int) {
        guard generation == attempt, wantsPreview, let selectedInput else { return }
        let snapshot = sampleQueue.sync {
            if let time = meterAnalyzer.lastPublication, ProcessInfo.processInfo.systemUptime - time > 0.5 {
                resetUSBMeter()
            }
            return (frameReadiness, inputStats.description, captureAudioFormat, sampleFaultQueued)
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastStatsPublication >= 1 {
            lastStatsPublication = now
            DispatchQueue.main.async { [weak self] in self?.inputStatsDescription = snapshot.1 }
        }
        if now - lastStatsLog >= (controlPhase == .preparing ? 1 : 10) {
            lastStatsLog = now
            AudioDiagnostics.shared.record("capture.samples \(snapshot.1) videoFrames=\(snapshot.0.videoFrames)")
            if let stream = playbackEngine.monitor { logMonitorFrames(stream) }
        }
        guard !snapshot.3 else { return }
        let actual = AVAudioSession.sharedInstance().currentRoute.inputs.first
        let matchesInput = actual?.uid == selectedInput.uid && actual?.portType == selectedInput.portType
        if controlPhase == .preparing {
            if session.isRunning, matchesInput, snapshot.2 != nil, snapshot.0.isReady(at: now) {
                sampleQueue.sync { sampleInputVerified = true }
                frameDeadline = nil
                routeSignature = Self.signature()
                AudioDiagnostics.shared.record("capture.ready \(snapshot.1)")
                let usb = CaptureInputPolicy.isUSB(type: selectedInput.portType, name: selectedInput.portName)
                DispatchQueue.main.async { [weak self] in
                    self?.inputName = selectedInput.portName
                    self?.isUSBInput = usb
                }
                publish(.ready, "可以录制")
            } else if let frameDeadline, now >= frameDeadline {
                failPreparation(previewMode == .audioOnly ? "没有持续收到所选音源的有效采样，请检查连接后重新准备。" : "采集已启动，但没有持续收到所选音源和摄像头的有效数据。请检查连接后重新准备。", generation: attempt)
            }
            return
        }
        guard [.ready, .countingIn, .recording, .finishing].contains(controlPhase) else { return }
        if !session.isRunning || !matchesInput || Self.signature() != routeSignature {
            interruptOnQueue("摄像头或音频设备连接已改变，本次采集已停止。")
            requestPreviewRecovery()
        } else if let stream = snapshot.0.stalledStream(at: now) {
            AudioDiagnostics.shared.record("capture.stalled stream=\(stream) \(snapshot.1)")
            interruptOnQueue("\(stream)已停止提供数据，本次采集已停止。")
            requestPreviewRecovery()
        } else if (controlPhase == .countingIn || controlPhase == .recording) && !playbackEngine.isRunning {
            interruptOnQueue("伴奏或节拍器的播放引擎已停止，本次录制已停止。")
            requestPreviewRecovery()
        }
    }

    private func failPreparation(_ message: String, generation attempt: Int) {
        guard generation == attempt else { return }
        generation += 1
        AudioDiagnostics.shared.record("capture.prepareFailed \(message)")
        stopSession()
        publish(.failed, message)
    }

    private func requestPreviewRecovery(newEvent: Bool = false) {
        guard wantsPreview, previewRequest != nil, !audioInterrupted, !captureInterrupted else { return }
        if newEvent { automaticRecoveryUsed = false }
        guard !automaticRecoveryUsed else { return }
        if controlPhase == .finishing {
            recoveryPending = true
            return
        }
        guard controlPhase != .recording, controlPhase != .countingIn, controlPhase != .preparing,
              let request = previewRequest else { return }
        automaticRecoveryUsed = true
        recoveryPending = false
        let previous = generation
        controlQueue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.generation == previous, self.wantsPreview,
                  !self.audioInterrupted, !self.captureInterrupted else { return }
            AudioDiagnostics.shared.record("capture.recoverPreview")
            self.beginPreview(source: request.source, camera: request.camera)
        }
    }

    private func handleRouteChange(reason: AVAudioSession.RouteChangeReason? = nil) {
        if reason == .newDeviceAvailable, controlPhase == .failed, wantsPreview, previewRequest != nil {
            requestPreviewRecovery(newEvent: true)
            return
        }
        guard controlPhase == .ready || controlPhase == .countingIn || controlPhase == .recording,
              Self.signature() != routeSignature else { return }
        interruptOnQueue("音频设备或采样格式已改变，已停止；请重新选择并准备音源。")
        requestPreviewRecovery()
    }

    private func interruptOnQueue(_ message: String) {
        guard controlPhase != .idle, controlPhase != .failed else { return }
        generation += 1
        AudioDiagnostics.shared.record("capture.interrupted \(message)")
        if controlPhase == .recording || controlPhase == .countingIn { finishRecording(warning: message) }
        stopSession()
        if controlPhase != .finishing { publish(.failed, message) }
    }

    private func finishRecording(warning: String?) {
        guard controlPhase == .recording || controlPhase == .countingIn else { return }
        let id = runID
        let stoppedBeforeStart = recordingStartHostTime.map { RecordingSchedule.currentHostTime < $0 } ?? false
        let unusedSnapshots = takeSnapshots
        takeSnapshots.removeAll()
        finishingID = id
        // Close capture before stopping output: stopping the engine can block across T0.
        sampleQueue.sync {
            activeTake?.stopAcceptingSamples()
            finishStartupTrace(.stopped)
        }
        stopPlayback()
        publish(.finishing, previewMode == .video ? "正在整理音轨并生成 MP4…" : "正在整理音轨并生成 M4A…")
        AudioDiagnostics.shared.record("capture.finishRequested \(warning ?? "用户停止录制")")
        sampleQueue.async { [self] in
            guard let take = activeTake else { return }
            activeTake = nil
            let completed: (Result<CapturedTake, Error>) -> Void = { [weak self] result in
                self?.controlQueue.async { [weak self] in
                    guard let self, self.finishingID == id else { return }
                    self.finishingID = nil
                    let next: CapturePhase
                    let message: String
                    switch result {
                    case .success(let take):
                        AudioDiagnostics.shared.record("capture.filesFinished duration=\(take.duration) USB=\(take.isUSBInput)")
                        next = self.wantsPreview && self.session.isRunning ? .ready : .idle
                        message = warning ?? "录制已结束，等待保存"
                    case .failure(let error):
                        if let captureError = error as? CaptureError, case .cancelled = captureError {
                            AudioDiagnostics.shared.record("capture.recordCancelled")
                            next = self.wantsPreview && self.session.isRunning ? .ready : .idle
                        } else {
                            AudioDiagnostics.shared.record("capture.finishFailed", error: error)
                            next = .failed
                        }
                        message = warning ?? error.localizedDescription
                    }
                    self.controlPhase = next
                    if next == .failed { self.stopSession() }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        UIApplication.shared.isIdleTimerDisabled = false
                        self.endBackgroundTask()
                        self.onRecordingFinished?(result)
                        self.statusMessage = message
                        self.phase = next
                    }
                    if self.recoveryPending { self.requestPreviewRecovery() }
                }
            }
            if stoppedBeforeStart && !take.hasSamples {
                controlQueue.async {
                    do {
                        try take.discardUnusedFiles()
                        for snapshot in unusedSnapshots { try FileManager.default.removeItem(at: snapshot) }
                        completed(.failure(CaptureError.cancelled))
                    } catch {
                        completed(.failure(CaptureError.message("已取消，但准备文件清理失败：\(error.localizedDescription)")))
                    }
                }
            } else {
                take.finish(warning: warning, completion: completed)
            }
        }
    }

    private func startTransportTimer(id: UUID, schedule: RecordingSchedule) {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            guard let self, self.runID == id else { return }
            let now = RecordingSchedule.currentHostTime
            let elapsed = schedule.elapsed(at: now)
            let beat = schedule.countInBeat(at: now)
            if elapsed >= 0 && self.controlPhase == .countingIn {
                self.publish(.recording, "正在录制 · 伴奏与谱面使用同一时间轴")
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.transportID == id else { return }
                self.countInBeat = beat
                self.playbackSeconds = max(0, elapsed)
                self.elapsedSeconds = max(0, elapsed)
            }
        }
        transportTimer = timer
        timer.resume()
    }

    private func stopPlayback() {
        runID = nil
        recordingStartHostTime = nil
        transportTimer?.cancel()
        transportTimer = nil
        playbackEngine.stop()
        DispatchQueue.main.async { [weak self] in
            self?.transportID = nil
            self?.countInBeat = nil
        }
    }

    private func stopSession() {
        routeWait = nil
        frameDeadline = nil
        healthTimer?.cancel()
        healthTimer = nil
        videoOutput.setSampleBufferDelegate(nil, queue: nil)
        audioOutput.setSampleBufferDelegate(nil, queue: nil)
        sampleQueue.sync {
            finishStartupTrace(.stopped)
            captureGeneration = nil
            sampleInput = nil
            measuresUSBInput = false
            resetUSBMeter()
            activeAudioConnection = nil
            activeVideoConnection = nil
            sampleInputVerified = false
            captureAudioFormat = nil
            captureVideoDimensions = nil
            frameReadiness = CaptureReadinessGate()
            inputStats = AudioInputStats()
        }
        stopMonitor()
        playbackEngine.stop()
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        session.outputs.forEach(session.removeOutput)
        session.commitConfiguration()
        selectedInput = nil
        routeSignature = ""
        if let lease = captureLease {
            captureLease = nil
            do {
                try AudioSessionOwner.shared.releaseCapture(token: lease)
                AudioDiagnostics.shared.record("capture.released")
            }
            catch { AudioDiagnostics.shared.record("capture.releaseFailed", error: error) }
        }
        DispatchQueue.main.async { [weak self] in
            self?.inputName = "音频输入已释放"
            self?.isUSBInput = false
            self?.inputStatsDescription = "尚未收到音频采样"
        }
    }

    private func publish(_ next: CapturePhase, _ message: String) {
        if next == .failed { stopMonitor() }
        controlPhase = next
        DispatchQueue.main.async { [weak self] in
            self?.phase = next
            self?.statusMessage = message
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish recording") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // Reset on the sample queue so a late UI update cannot repopulate a released route.
    private func resetUSBMeter() {
        let hadReading = meterAnalyzer.lastPublication != nil
        meterAnalyzer = USBInputMeterAnalyzer()
        if hadReading { DispatchQueue.main.async { [weak self] in self?.usbInputMeter.display(nil) } }
    }

    // Called only on sampleQueue; the gate closes before the control queue tears down hardware.
    private func failSampleStream(_ message: String, generation attempt: Int) {
        guard !sampleFaultQueued else { return }
        sampleFaultQueued = true
        resetUSBMeter()
        let summary = inputStats.description
        activeTake?.stopAcceptingSamples()
        monitorStream?.node.volume = 0
        controlQueue.async { [weak self] in
            guard let self, self.generation == attempt else { return }
            AudioDiagnostics.shared.record("capture.sampleFailure \(message) \(summary)")
            self.interruptOnQueue(message)
            self.requestPreviewRecovery()
        }
    }
}

extension CaptureService: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let attempt = captureGeneration, !sampleFaultQueued else { return }
        let isAudio = output === audioOutput
        guard isAudio ? connection === activeAudioConnection : connection === activeVideoConnection else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if isAudio {
            guard let sampleInput, let actual = AVAudioSession.sharedInstance().currentRoute.inputs.first,
                  actual.uid == sampleInput.uid, actual.portType == sampleInput.portType else {
                if sampleInputVerified { failSampleStream("实际录音输入已经改变，已停止本次采集。", generation: attempt) }
                else if captureAudioFormat != nil {
                    captureAudioFormat = nil
                    frameReadiness = CaptureReadinessGate(mode: frameReadiness.mode)
                    resetUSBMeter()
                }
                return
            }
            inputStats.record(sampleBuffer)
        }
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer), pts.isNumeric else { return }
        if isAudio {
            let frames = CMSampleBufferGetNumSamples(sampleBuffer)
            guard frames > 0, let block = CMSampleBufferGetDataBuffer(sampleBuffer), CMBlockBufferGetDataLength(block) > 0,
                  let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
            if captureAudioFormat?.description !== description {
                guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                      asbd.pointee.mFormatID == kAudioFormatLinearPCM,
                      asbd.pointee.mSampleRate.isFinite, asbd.pointee.mSampleRate > 0,
                      asbd.pointee.mChannelsPerFrame > 0, let format = AVAudioFormat(streamDescription: asbd) else { return }
                if let previous = captureAudioFormat, previous.format != format {
                    if sampleInputVerified {
                        failSampleStream("输入 PCM 格式已改变，已停止本次采集。请重新准备。", generation: attempt)
                        return
                    }
                    frameReadiness = CaptureReadinessGate(mode: frameReadiness.mode)
                    resetUSBMeter()
                }
                captureAudioFormat = (description, format)
            }
            frameReadiness.recordAudio(frames: frames, pts: pts.seconds, hostTime: now)
            if let startupTrace, let format = captureAudioFormat?.format {
                startupTrace.audioArrived(at: now, pts: pts.seconds, frames: frames, rate: format.sampleRate)
            }
            if measuresUSBInput, let format = captureAudioFormat?.format,
               let reading = meterAnalyzer.measure(sampleBuffer, format: format, at: now) {
                DispatchQueue.main.async { [weak self] in self?.usbInputMeter.display(reading) }
            }
            if let stream = monitorStream {
                do {
                    guard stream.matches(AVAudioSession.sharedInstance().currentRoute) else {
                        throw CaptureError.message("声卡或监听输出已改变，软件返听已关闭。")
                    }
                    try stream.append(sampleBuffer)
                } catch {
                    muteMonitor(stream, message: error.localizedDescription)
                }
            }
        } else {
            guard let pixel = CMSampleBufferGetImageBuffer(sampleBuffer),
                  CVPixelBufferGetWidth(pixel) > 0, CVPixelBufferGetHeight(pixel) > 0 else { return }
            captureVideoDimensions = CMVideoDimensions(width: Int32(CVPixelBufferGetWidth(pixel)),
                                                       height: Int32(CVPixelBufferGetHeight(pixel)))
            frameReadiness.recordVideo(pts: pts.seconds, hostTime: now)
        }
        guard let activeTake else { return }
        do {
            if output === audioOutput,
               AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid != activeTake.inputUID {
                throw CaptureError.message("录音输入已改变，已停止并保留此前片段。")
            }
            try activeTake.append(sampleBuffer, isVideo: output === videoOutput)
        } catch {
            activeTake.stopAcceptingSamples()
            let id = activeTake.recordingID
            controlQueue.async { [weak self] in
                guard self?.runID == id else { return }
                self?.interruptOnQueue(error.localizedDescription)
            }
        }
    }
}
