import AppKit
import Combine
import CoreAudio
import Foundation

final class BridgeAppModel: ObservableObject, XiaomiBluetoothBridgeDelegate {
    let settings = AppSettings()

    @Published private(set) var connectionStatus = LocalizedMessage("正在初始化蓝牙")
    @Published private(set) var hidStatus = LocalizedMessage("按键映射未启用")
    @Published private(set) var audioStatus = LocalizedMessage("未选择语音输出设备")
    @Published private(set) var doubaoAudioStatus = LocalizedMessage("正在检查豆包兼容音频设备")
    @Published private(set) var isStreaming = false
    @Published private(set) var isConnected = false
    @Published private(set) var isVoiceTriggerEnabled = false
    @Published private(set) var activeRemoteButtons = Set<RemoteButton>()
    @Published private(set) var audioDevices: [AudioDeviceInfo] = []
    @Published private(set) var testToneStatus = LocalizedMessage("未选择语音输出设备")
    @Published private(set) var isPlayingTestTone = false
    @Published private(set) var isAudioOutputReady = false
    @Published private(set) var voiceShortcutStatus = LocalizedMessage("正在准备遥控器右侧 Control 映射")

    private let audioOutput = VirtualAudioOutput()
    private let voiceFunctionMapper = RemoteVoiceFunctionMapper()
    private var testToneGeneration = 0
    private var voiceFunctionKeyLatch = VoiceFunctionKeyLatch()
    private var handsFreeSessionActive = false
    private var voiceSessionStartedAt: Date?
    private lazy var bluetoothBridge = XiaomiBluetoothBridge(settings: settings, delegate: self)
    private lazy var hidMonitor: HIDRemoteMonitor = {
        let monitor = HIDRemoteMonitor(settings: settings)
        monitor.onStatus = { [weak self] value in
            self?.hidStatus = value
        }
        monitor.onActiveButtons = { [weak self] buttons in
            self?.activeRemoteButtons = buttons
        }
        monitor.onButtonPressed = { [weak self] button in
            guard let self else { return false }
            self.settings.recordButtonPress()
            return self.cancelHandsFreeSessionIfNeeded(button)
        }
        monitor.onButtonReleased = { [weak self] button in
            self?.restoreConfirmKeyAfterCancelIfNeeded(button)
        }
        monitor.onVoiceKeyPressed = { [weak self] in
            self?.startHandsFreeSession()
        }
        return monitor
    }()
    private var started = false
    private var terminationObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private let audioPreparationQueue = DispatchQueue(label: "RemoteMic.audioPreparation", qos: .userInitiated)
    private var audioStartupGeneration: UInt64 = 0
    private var audioDeviceRefreshGeneration: UInt64 = 0
    private var audioStartupPending = false
    private let audioHardwareListenerQueue = DispatchQueue(label: "RemoteMic.audioHardware")
    private var observedAudioHardwareAddresses: [AudioObjectPropertyAddress] = []
    private var audioRecoveryWorkItem: DispatchWorkItem?
    private var audioRecoveryGeneration: UInt64 = 0
    private lazy var audioHardwareListener: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
        let properties = Self.audioHardwarePropertyNames(count: count, addresses: addresses)
        self?.scheduleAudioRecovery(reason: "hardware_change", details: "properties=\(properties)")
    }

    init() {
        audioOutput.onConfigurationChange = { [weak self] in
            self?.scheduleAudioRecovery(reason: "engine_configuration_change")
        }
    }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        startAudioSubsystem()
        applyHIDSettings()
        applyVoiceFunctionMapping()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.stop()
        }
        // 睡眠唤醒后 macOS 常把音频引擎甩回系统默认设备，这时必须先重绑再让人开口说话，
        // 否则声音会外放、豆包也收不到（2026-11-04 的复发场景）。
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleAudioRecovery(reason: "system_wake")
        }
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "development"
        AppLogger.shared.write("APP START version=\(version)")
    }

    func stop() {
        guard started else { return }
        started = false
        audioStartupGeneration &+= 1
        audioDeviceRefreshGeneration &+= 1
        let shouldStopAudioOnPreparationQueue = audioStartupPending
        audioStartupPending = false
        audioRecoveryGeneration &+= 1
        audioRecoveryWorkItem?.cancel()
        audioRecoveryWorkItem = nil
        stopObservingAudioHardware()
        cancelTestToneIfNeeded(
            statusMessage: LocalizedMessage("应用已停止"),
            logReason: "app_stop"
        )
        if handsFreeSessionActive {
            finishHandsFreeSession(reason: "app_stop", blockReopenUntilNextPress: false)
        }
        bluetoothBridge.stop()
        updateVoiceFunctionKeyState(streaming: false)
        hidMonitor.stop()
        isAudioOutputReady = false
        if shouldStopAudioOnPreparationQueue {
            audioPreparationQueue.async { [weak self] in
                self?.audioOutput.stop()
            }
        } else {
            audioOutput.stop()
        }
        voiceFunctionMapper.restore()
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
            self.terminationObserver = nil
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        AppLogger.shared.write("APP STOP")
    }

    func reconnect() {
        bluetoothBridge.reconnectNow()
    }

    func refreshAudioDevices() {
        audioDeviceRefreshGeneration &+= 1
        let generation = audioDeviceRefreshGeneration
        AppLogger.shared.write("AUDIO DEVICES refresh_requested id=\(generation)")
        audioPreparationQueue.async { [weak self] in
            let devices = CoreAudioDeviceCatalog.outputDevices()
            let diagnostic = Self.audioDevicesDiagnostic(devices)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.started,
                      self.audioDeviceRefreshGeneration == generation
                else { return }
                self.publishAudioDevices(devices)
                AppLogger.shared.write("AUDIO DEVICES refreshed id=\(generation) \(diagnostic)")
            }
        }
    }

    private func startAudioSubsystem() {
        audioStartupGeneration &+= 1
        let generation = audioStartupGeneration
        let selectedDeviceUID = settings.selectedAudioDeviceUID
        audioStartupPending = true
        AppLogger.shared.write("AUDIO STARTUP scheduled id=\(generation)")
        audioPreparationQueue.async { [weak self] in
            guard let self else { return }
            let devices = CoreAudioDeviceCatalog.outputDevices()
            let devicesDiagnostic = Self.audioDevicesDiagnostic(devices)
            AppLogger.shared.write("AUDIO DEVICES startup id=\(generation) \(devicesDiagnostic)")
            AppLogger.shared.write(
                "AUDIO REBIND begin reason=startup state={\(self.audioOutput.diagnosticState())}"
            )
            let configured = self.audioOutput.configure(deviceUID: selectedDeviceUID)
            let audioStatus = self.audioOutput.status
            let isAudioOutputReady = self.audioOutput.isReadyForTestTone
            let testToneStatus = isAudioOutputReady
                ? LocalizedMessage("可发送测试音")
                : LocalizedMessage("未选择语音输出设备或设备不可用")
            let outputState = self.audioOutput.diagnosticState()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.started, self.audioStartupGeneration == generation else {
                    self.audioPreparationQueue.async { [weak self] in
                        self?.audioOutput.stop()
                    }
                    return
                }
                self.audioStartupPending = false
                self.publishAudioDevices(devices)
                self.audioStatus = audioStatus
                self.isAudioOutputReady = isAudioOutputReady
                self.testToneStatus = testToneStatus
                self.startObservingAudioHardware()
                self.bluetoothBridge.start()
                AppLogger.shared.write(
                    "AUDIO REBIND finished reason=startup success=\(configured) status=\(audioStatus.key) " +
                        "state={\(outputState)}"
                )
            }
        }
    }

    private func publishAudioDevices(_ devices: [AudioDeviceInfo]) {
        audioDevices = devices
        doubaoAudioStatus = DoubaoAudioDevicePolicy.status(in: devices)
    }

    private static func audioDevicesDiagnostic(_ devices: [AudioDeviceInfo]) -> String {
        "outputs={\(CoreAudioDeviceCatalog.outputDevicesDiagnostic(devices))} " +
            CoreAudioDeviceCatalog.routeDiagnostic()
    }

    var hasDoubaoAudioDevice: Bool {
        DoubaoAudioDevicePolicy.device(in: audioDevices) != nil
    }

    var doubaoAudioDeviceName: String {
        DoubaoAudioDevicePolicy.device(in: audioDevices)?.name ?? DoubaoAudioDevicePolicy.deviceName
    }

    func selectDoubaoAudioDevice() {
        guard let device = DoubaoAudioDevicePolicy.device(in: audioDevices) else {
            doubaoAudioStatus = LocalizedMessage(
                "未检测到 %@，请先安装兼容驱动",
                arguments: [DoubaoAudioDevicePolicy.deviceName]
            )
            return
        }
        settings.selectedAudioDeviceUID = device.uid
        applyAudioSettings(reason: "doubao_device_selected")
        doubaoAudioStatus = LocalizedMessage(
            "已选择 %@ 作为遥控器语音输出",
            arguments: [device.name]
        )
    }

    func openDoubaoDriverInstructions(using localization: LocalizationStore) {
        guard let instructions = localization.localizedURL(
            forResource: "DoubaoInputMethodCompatibility",
            withExtension: "md"
        ) else {
            return
        }
        NSWorkspace.shared.open(instructions)
    }

    func applyAudioSettings(reason: String = "settings_change") {
        AppLogger.shared.write("AUDIO REBIND begin reason=\(reason) state={\(audioOutput.diagnosticState())}")
        cancelTestToneIfNeeded(
            statusMessage: LocalizedMessage("设备已更新，测试音已取消"),
            logReason: "device_reconfigure"
        )
        let configured = audioOutput.configure(deviceUID: settings.selectedAudioDeviceUID)
        audioStatus = audioOutput.status
        isAudioOutputReady = audioOutput.isReadyForTestTone
        testToneStatus = isAudioOutputReady
            ? LocalizedMessage("可发送测试音")
            : LocalizedMessage("未选择语音输出设备或设备不可用")
        AppLogger.shared.write(
            "AUDIO REBIND finished reason=\(reason) success=\(configured) status=\(audioStatus.key) " +
                "state={\(audioOutput.diagnosticState())}"
        )
    }

    private func startObservingAudioHardware() {
        guard observedAudioHardwareAddresses.isEmpty else { return }
        for selector in [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultSystemOutputDevice,
        ] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let result = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                audioHardwareListenerQueue,
                audioHardwareListener
            )
            if result == noErr {
                observedAudioHardwareAddresses.append(address)
            } else {
                AppLogger.shared.write("AUDIO RECOVERY listener_failed selector=\(selector) error=\(result)")
            }
        }
        AppLogger.shared.write("AUDIO ROUTE_MONITOR started properties=\(Self.audioHardwarePropertyNames(for: observedAudioHardwareAddresses))")
    }

    private func stopObservingAudioHardware() {
        for var address in observedAudioHardwareAddresses {
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                audioHardwareListenerQueue,
                audioHardwareListener
            )
        }
        if !observedAudioHardwareAddresses.isEmpty {
            AppLogger.shared.write("AUDIO ROUTE_MONITOR stopped properties=\(Self.audioHardwarePropertyNames(for: observedAudioHardwareAddresses))")
        }
        observedAudioHardwareAddresses.removeAll()
    }

    private func scheduleAudioRecovery(reason: String, details: String = "") {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.started else { return }
            guard !self.settings.selectedAudioDeviceUID.isEmpty else {
                AppLogger.shared.write("AUDIO RECOVERY ignored reason=\(reason) detail=\(details) no_selected_device")
                return
            }
            self.audioRecoveryGeneration &+= 1
            let generation = self.audioRecoveryGeneration
            let replacedPendingRecovery = self.audioRecoveryWorkItem != nil
            self.audioRecoveryWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      self.started,
                      self.audioRecoveryGeneration == generation
                else { return }
                // 设备列表始终刷新：即使引擎仍绑定正确，插拔设备也要反映到界面上。
                self.refreshAudioDevices()
                // 2026-12-19：驱动宿主重启（如 BlackHole）会连续广播硬件变化，每次通知都
                // 重建 AVAudioEngine 会形成「重建→再通知」风暴（实测每 1.5 秒一次、持续数分钟），
                // 期间写进虚拟声卡的语音断流，豆包就收不到声音。绑定仍然正确时直接跳过重建；
                // system_wake 例外：唤醒后必须重绑，这是 2026-11-04 外放复发点的修复。
                if reason != "system_wake", self.audioOutput.isBoundToSelectedDevice {
                    AppLogger.shared.write(
                        "AUDIO RECOVERY skipped id=\(generation) reason=still_bound detail=\(details)"
                    )
                    self.audioRecoveryWorkItem = nil
                    return
                }
                AppLogger.shared.write(
                    "AUDIO RECOVERY begin id=\(generation) reason=\(reason) detail=\(details) " +
                        "state={\(self.audioOutput.diagnosticState())}"
                )
                self.applyAudioSettings(reason: "recovery_\(reason)")
                AppLogger.shared.write(
                    "AUDIO RECOVERY completed id=\(generation) reason=\(reason) " +
                        "state={\(self.audioOutput.diagnosticState())}"
                )
                self.audioRecoveryWorkItem = nil
            }
            self.audioRecoveryWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
            AppLogger.shared.write(
                "AUDIO RECOVERY scheduled id=\(generation) reason=\(reason) detail=\(details) " +
                    "replaced_pending=\(replacedPendingRecovery) state={\(self.audioOutput.diagnosticState())}"
            )
        }
    }

    private static func audioHardwarePropertyNames(
        count: UInt32,
        addresses: UnsafePointer<AudioObjectPropertyAddress>
    ) -> String {
        guard count > 0 else { return "none" }
        return (0..<Int(count))
            .map { audioHardwarePropertyName(addresses[$0].mSelector) }
            .joined(separator: ",")
    }

    private static func audioHardwarePropertyNames(
        for addresses: [AudioObjectPropertyAddress]
    ) -> String {
        addresses.map { audioHardwarePropertyName($0.mSelector) }.joined(separator: ",")
    }

    private static func audioHardwarePropertyName(
        _ selector: AudioObjectPropertySelector
    ) -> String {
        switch selector {
        case kAudioHardwarePropertyDevices:
            return "devices"
        case kAudioHardwarePropertyDefaultInputDevice:
            return "default_input"
        case kAudioHardwarePropertyDefaultOutputDevice:
            return "default_output"
        case kAudioHardwarePropertyDefaultSystemOutputDevice:
            return "default_system_output"
        default:
            return "selector_\(selector)"
        }
    }

    var canSendTestTone: Bool {
        TestToneGate.canPlay(
            hasSelectedDevice: isAudioOutputReady,
            isStreaming: isStreaming,
            isPlaying: isPlayingTestTone
        )
    }

    func sendTestTone() {
        guard TestToneGate.canPlay(
            hasSelectedDevice: isAudioOutputReady,
            isStreaming: isStreaming,
            isPlaying: isPlayingTestTone
        ) else {
            if isStreaming {
                testToneStatus = LocalizedMessage("RC003 语音进行中，已拒绝测试音")
                AppLogger.shared.write("AUDIO TEST_TONE rejected_streaming")
            } else if isPlayingTestTone {
                testToneStatus = LocalizedMessage("测试音正在播放中")
            } else {
                testToneStatus = LocalizedMessage("未选择语音输出设备或设备不可用")
            }
            return
        }

        testToneGeneration &+= 1
        let generation = testToneGeneration
        let started = audioOutput.playTestTone { [weak self] finished in
            DispatchQueue.main.async {
                self?.handleTestToneCompletion(generation: generation, finished: finished)
            }
        }
        guard started else {
            testToneStatus = LocalizedMessage("测试音发送失败：设备未就绪")
            return
        }
        isPlayingTestTone = true
        testToneStatus = LocalizedMessage("正在播放约 1 秒测试音")
        AppLogger.shared.write("AUDIO TEST_TONE played")
    }

    private func handleTestToneCompletion(generation: Int, finished: Bool) {
        guard generation == testToneGeneration, isPlayingTestTone else { return }
        isPlayingTestTone = false
        testToneStatus = LocalizedMessage(finished ? "测试音已完成" : "测试音已取消")
        AppLogger.shared.write("AUDIO TEST_TONE \(finished ? "finished" : "cut_short")")
    }

    private func cancelTestToneIfNeeded(statusMessage: LocalizedMessage, logReason: String) {
        guard isPlayingTestTone else { return }
        testToneGeneration &+= 1
        isPlayingTestTone = false
        audioOutput.cancelTestTone()
        testToneStatus = statusMessage
        AppLogger.shared.write("AUDIO TEST_TONE cancelled reason=\(logReason)")
    }

    func applyHIDSettings() {
        requestNextHIDPermissionIfNeeded()
        hidMonitor.start()
        hidStatus = hidMonitor.status
    }

    private func requestNextHIDPermissionIfNeeded() {
        let request = HIDPermissionGate.nextPermissionRequest(
            mappingEnabled: settings.customMappingEnabled,
            inputMonitoringGranted: HIDRemoteMonitor.isInputMonitoringGranted,
            accessibilityGranted: KeyboardInjector.isAccessibilityTrusted
        )
        switch request {
        case .none:
            break
        case .inputMonitoring:
            _ = HIDRemoteMonitor.requestInputMonitoringAccess()
        case .accessibility:
            _ = KeyboardInjector.requestAccessibilityAccess()
        }
    }

    func requestInputMonitoringPermission() {
        _ = HIDRemoteMonitor.requestInputMonitoringAccess()
        openPrivacyPane("Privacy_ListenEvent")
    }

    func requestAccessibilityPermission() {
        _ = KeyboardInjector.requestAccessibilityAccess()
        openPrivacyPane("Privacy_Accessibility")
    }

    func openLogFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([AppLogger.shared.logURL])
    }

    func openProjectFolder() {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        var candidate = executable.deletingLastPathComponent()
        if candidate.path.contains(".app/Contents/MacOS") {
            candidate.deleteLastPathComponent()
            candidate.deleteLastPathComponent()
            candidate.deleteLastPathComponent()
        }
        NSWorkspace.shared.open(candidate)
    }

    private func openPrivacyPane(_ pane: String) {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(pane)"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    func bluetoothBridge(
        _ bridge: XiaomiBluetoothBridge,
        didChange state: BluetoothBridgeState
    ) {
        connectionStatus = state.message
        isConnected = {
            if case .ready = state { return true }
            return false
        }()
        if case .ready = state {
            applyVoiceFunctionMapping()
        }
    }

    private var voiceOutputChunkCount = 0

    /// 免按模式的语音键只负责开始和继续说话，永远不会承担结束职责。
    /// 豆包已经开启时再次按语音键，只允许 RC003 建立新的真实音频流，不重复切换快捷键。
    private func startHandsFreeSession() {
        guard settings.voiceKeyMode == .handsFree else { return }
        settings.recordButtonPress()
        bluetoothBridge.prepareForVoiceStart()
        if handsFreeSessionActive {
            voiceShortcutStatus = LocalizedMessage("免按模式：正在说话；按确定键取消")
            AppLogger.shared.write("VOICE HANDSFREE CONTINUE source=voice_key")
            return
        }

        handsFreeSessionActive = true
        voiceSessionStartedAt = Date()
        isVoiceTriggerEnabled = false
        voiceShortcutStatus = LocalizedMessage("免按模式：豆包已启动；按确定键取消")
        let mappingApplied = voiceFunctionMapper.apply(cancelWithConfirmKey: true)
        AppLogger.shared.write(
            "VOICE HANDSFREE START source=voice_key hardware_mapping=\(mappingApplied) " +
                "confirm_to_right_control=\(voiceFunctionMapper.isCancelKeyApplied)"
        )
    }

    /// 免按语音开启时，确定键专门取消会话并吞掉原本配置的 Return；其他状态不拦截按键。
    private func cancelHandsFreeSessionIfNeeded(_ button: RemoteButton) -> Bool {
        guard button == .ok,
              settings.voiceKeyMode == .handsFree,
              handsFreeSessionActive
        else { return false }
        finishHandsFreeSession(
            reason: "ok_button_cancel",
            blockReopenUntilNextPress: true,
            keepConfirmMappedUntilRelease: true
        )
        return true
    }

    /// 结束免按模式会话，并让豆包和遥控器协议回到明确的关闭状态。
    private func finishHandsFreeSession(
        reason: String,
        blockReopenUntilNextPress: Bool,
        keepConfirmMappedUntilRelease: Bool = false
    ) {
        guard handsFreeSessionActive else { return }
        handsFreeSessionActive = false
        if let voiceSessionStartedAt {
            settings.recordVoiceDuration(Date().timeIntervalSince(voiceSessionStartedAt))
            self.voiceSessionStartedAt = nil
        }
        bluetoothBridge.closeMicrophoneIfNeeded(
            blockReopenUntilNextPress: blockReopenUntilNextPress
        )
        if !keepConfirmMappedUntilRelease {
            _ = voiceFunctionMapper.apply(cancelWithConfirmKey: false)
        }
        isVoiceTriggerEnabled = true
        voiceShortcutStatus = LocalizedMessage("免按模式：等待第一次按语音键")
        AppLogger.shared.write("VOICE HANDSFREE END reason=\(reason)")
    }

    /// 确定键松开并完成真实右侧 Control 事件后，再恢复它原有的 Return 语义。
    private func restoreConfirmKeyAfterCancelIfNeeded(_ button: RemoteButton) {
        guard button == .ok,
              settings.voiceKeyMode == .handsFree,
              !handsFreeSessionActive,
              voiceFunctionMapper.isCancelKeyApplied
        else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
            guard let self,
                  !self.handsFreeSessionActive,
                  self.voiceFunctionMapper.isCancelKeyApplied
            else { return }
            let applied = self.voiceFunctionMapper.apply(cancelWithConfirmKey: false)
            AppLogger.shared.write(
                "VOICE HANDSFREE CONFIRM_RESTORED applied=\(applied) action=return"
            )
        }
    }

    /// 接收 RC003 的真实音频会话；这里只管理音频，不切换免按模式的豆包状态。
    func bluetoothBridgeDidStartVoice(_ bridge: XiaomiBluetoothBridge) {
        cancelTestToneIfNeeded(
            statusMessage: LocalizedMessage("RC003 语音进行中，已拒绝测试音"),
            logReason: "voice_start"
        )
        // 开口前先校验音频绑定：引擎可能已被 macOS 甩回系统默认设备（外放 + 豆包收不到）。
        // 这一步失败就置为不可用，后续 enqueue 会被拒绝，不会把声音播到扬声器。
        let bound = audioOutput.ensureBoundToSelectedDevice()
        // 绑定确认之后再打统计基线，否则重绑会把计数清零，这一轮的 device_frames 就没意义了。
        if bound {
            audioOutput.beginSession()
        }
        AppLogger.shared.write(
            "AUDIO VOICE SESSION begin bound=\(bound) state={\(audioOutput.diagnosticState())}"
        )
        isAudioOutputReady = audioOutput.isReadyForTestTone
        audioStatus = audioOutput.status
        if settings.voiceKeyMode == .holdToTalk, voiceSessionStartedAt == nil {
            settings.recordButtonPress()
            voiceSessionStartedAt = Date()
        }
        if settings.voiceKeyMode == .holdToTalk {
            updateVoiceFunctionKeyState(streaming: true)
        }
        isStreaming = true
        voiceOutputChunkCount = 0
        AppLogger.shared.write(
            "VOICE AUDIO session_ready streaming=true hands_free_active=\(handsFreeSessionActive)"
        )
    }

    /// 处理 RC003 物理松手后的音频停止；免按开关状态保持不变，且绝不主动伪造续开会话。
    func bluetoothBridgeDidStopVoice(_ bridge: XiaomiBluetoothBridge) {
        if settings.voiceKeyMode == .holdToTalk {
            if let voiceSessionStartedAt {
                settings.recordVoiceDuration(Date().timeIntervalSince(voiceSessionStartedAt))
                self.voiceSessionStartedAt = nil
            }
            updateVoiceFunctionKeyState(streaming: false)
        } else {
            voiceShortcutStatus = LocalizedMessage(
                handsFreeSessionActive
                    ? "免按模式：豆包仍开启；按确定键取消"
                    : "免按模式：等待第一次按语音键"
            )
            AppLogger.shared.write(
                "VOICE HANDSFREE AUDIO_STOP session_active=\(handsFreeSessionActive) " +
                    "output_chunks=\(voiceOutputChunkCount) automatic_reopen=false"
            )
        }
        isStreaming = false
        audioOutput.endSession()
    }

    /// 把已解码 PCM 写入豆包所选虚拟音频设备，并限频记录真实输出结果。
    func bluetoothBridge(_ bridge: XiaomiBluetoothBridge, didDecode samples: [Int16]) {
        voiceOutputChunkCount += 1
        let accepted = audioOutput.enqueue(samples: samples)
        if !accepted || voiceOutputChunkCount == 1 || voiceOutputChunkCount.isMultiple(of: 20) {
            // 峰值统一走 AudioSampleMath：这里以前自己 `reduce(abs(Int))`，
            // 遇到 Int16.min 会得到 32768，和蓝牙侧日志的 32767 对不上，正是分叉的来源。
            let peak = AudioSampleMath.peakMagnitude(of: samples)
            AppLogger.shared.write(
                "VOICE AUDIO output chunk=\(voiceOutputChunkCount) samples=\(samples.count) " +
                    "peak=\(peak) accepted=\(accepted)"
            )
        }
    }

    /// 用户切换语音模式时调用，先结束当前免按会话，再更新唯一的触发路径。
    func updateVoiceKeyMode() {
        if handsFreeSessionActive {
            finishHandsFreeSession(reason: "voice_mode_changed", blockReopenUntilNextPress: false)
        }
        voiceFunctionKeyLatch = VoiceFunctionKeyLatch()
        applyVoiceFunctionMapping()
    }

    /// 两种模式都只使用 RC003 真实硬件右侧 Control，不再使用豆包会拒绝的软件合成键。
    private func applyVoiceFunctionMapping() {
        let cancelWithConfirmKey = settings.voiceKeyMode == .handsFree && handsFreeSessionActive
        let applied = voiceFunctionMapper.apply(cancelWithConfirmKey: cancelWithConfirmKey)
        guard !isStreaming else { return }
        isVoiceTriggerEnabled = applied
        voiceShortcutStatus = LocalizedMessage(
            settings.voiceKeyMode == .holdToTalk
                ? (applied ? "遥控器语音键已映射（触发豆包右侧 Control）" : "等待遥控器语音键映射")
                : (applied ? "免按模式：按语音键开始，按确定键取消" : "等待遥控器语音键映射")
        )
    }

    /// 长按模式由真实音频流同步右侧 Control；免按模式完全不经过这条路径。
    private func updateVoiceFunctionKeyState(streaming: Bool) {
        guard let transition = voiceFunctionKeyLatch.transition(streaming: streaming) else { return }
        let shouldHold = transition == .press

        switch settings.voiceKeyMode {
        case .holdToTalk:
            isVoiceTriggerEnabled = !shouldHold
            voiceShortcutStatus = LocalizedMessage(
                shouldHold ? "右侧 Control 已按下" : "右侧 Control 已释放"
            )
            AppLogger.shared.write(
                "VOICE RIGHT_CTRL HARDWARE \(shouldHold ? "DOWN" : "UP") " +
                    "mapping=\(voiceFunctionMapper.isApplied) mode=holdToTalk"
            )
        case .handsFree:
            AppLogger.shared.write("ERROR VOICE HANDSFREE unexpected_stream_latch_transition")
        }
    }
}
