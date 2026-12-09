import Foundation

private var passed = 0
private var failed = 0

private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() {
        passed += 1
        print("PASS \(name)")
    } else {
        failed += 1
        print("FAIL \(name)")
    }
}

let versionOne = ATVVCapabilities.parse(Data([0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0x78]))
check(
    versionOne?.version == 0x0100 &&
        versionOne?.selectedCodec == 0x02 &&
        versionOne?.sampleRate == 16_000 &&
        versionOne?.frameSize == 120,
    "ATVV v1 capabilities"
)

let legacyLayout = ATVVCapabilities.parse(
    Data([0x0B, 0x01, 0x00, 0x00, 0x02, 0x00, 0x78, 0x00, 0x00])
)
check(
    legacyLayout?.selectedCodec == 0x02 && legacyLayout?.interaction == 0x03,
    "ATVV legacy codec layout"
)
check(
    ATVVCapabilities.parse(Data()) == nil &&
        ATVVCapabilities.parse(Data([0x0B, 0x01])) == nil &&
        ATVVCapabilities.parse(Data([0x00, 1, 0, 2, 3, 0, 120])) == nil,
    "ATVV malformed capabilities"
)
check(
    ATVVProtocol.microphoneOpen(version: 0x0100, codec: 2) == Data([0x0C, 0x00]) &&
        ATVVProtocol.microphoneOpen(version: 1, codec: 2) == Data([0x0C, 0x00, 0x02]) &&
        ATVVProtocol.microphoneClose(version: 0x0100, sessionID: 7) == Data([0x0D, 0x07]) &&
        ATVVProtocol.microphoneClose(version: 1, sessionID: 7) == Data([0x0D]),
    "ATVV microphone commands"
)
check(
    ATVVProtocol.supportsAudio(sampleRate: 16_000) &&
        !ATVVProtocol.supportsAudio(sampleRate: 8_000),
    "ATVV audio rate gate"
)

check(
    RC003NameMatcher.matches("MI RC") &&
        RC003NameMatcher.matches("mi rc") &&
        RC003NameMatcher.matches("  MI RC  ") &&
        RC003NameMatcher.matches("Xiaomi Bluetooth Remote 2 Pro") &&
        RC003NameMatcher.matches("xiaomi bluetooth remote 2 pro") &&
        RC003NameMatcher.matches("小米蓝牙语音遥控器") &&
        RC003NameMatcher.matches(" 小米蓝牙语音遥控器 "),
    "RC003 name matcher accepts approved candidate names"
)
check(
    !RC003NameMatcher.matches(nil) &&
        !RC003NameMatcher.matches("") &&
        !RC003NameMatcher.matches("   ") &&
        !RC003NameMatcher.matches("Mi Mouse") &&
        !RC003NameMatcher.matches("小米蓝牙遥控器") &&
        !RC003NameMatcher.matches("Xiaomi Bluetooth Remote 2") &&
        !RC003NameMatcher.matches("MI RC2") &&
        !RC003NameMatcher.matches("小米"),
    "RC003 name matcher rejects blank, nil, and similar non-target names"
)

let generationOne: UInt64 = 1
let generationTwo: UInt64 = 2
let connecting = BluetoothLifecyclePhase.connecting(generationOne)
let discovering = BluetoothLifecyclePhase.discovering(generationOne)
let awaiting = BluetoothLifecyclePhase.awaitingCapabilities(generationOne)
let ready = BluetoothLifecyclePhase.ready(generationOne)
let disconnecting = BluetoothLifecyclePhase.disconnecting(generationOne)
check(
    connecting.acceptsDidConnect(generation: generationOne) &&
        connecting.acceptsDidFailToConnect(generation: generationOne) &&
        connecting.acceptsDisconnect(generation: generationOne) &&
        !connecting.acceptsDisconnect(generation: generationTwo) &&
        !connecting.acceptsDidConnect(generation: generationTwo) &&
        disconnecting.acceptsDidFailToConnect(generation: generationOne),
    "Bluetooth generation and connect phase"
)
check(
    discovering.acceptsInitializationCallback(generation: generationOne) &&
        !discovering.acceptsCapabilities(generation: generationOne) &&
        awaiting.acceptsCapabilities(generation: generationOne) &&
        !awaiting.acceptsProtocolData(generation: generationOne) &&
        ready.acceptsProtocolData(generation: generationOne) &&
        !ready.acceptsProtocolData(generation: generationTwo) &&
        disconnecting.acceptsDisconnect(generation: generationOne),
    "Bluetooth lifecycle callback gates"
)
check(
    !ATVVSessionGate.canOpenMicrophone(
        phase: awaiting,
        generation: generationOne,
        capabilitiesConfirmed: true,
        sampleRate: 16_000
    ) &&
        !ATVVSessionGate.canOpenMicrophone(
            phase: ready,
            generation: generationOne,
            capabilitiesConfirmed: false,
            sampleRate: 16_000
        ) &&
        !ATVVSessionGate.canOpenMicrophone(
            phase: ready,
            generation: generationOne,
            capabilitiesConfirmed: true,
            sampleRate: 8_000
        ) &&
        ATVVSessionGate.canOpenMicrophone(
            phase: ready,
            generation: generationOne,
            capabilitiesConfirmed: true,
            sampleRate: 16_000
        ),
    "ATVV READY microphone hard gate"
)

let decoder = IMAADPCMDecoder()
check(decoder.decode(Data([0x11])) == [1, 2], "ADPCM nibble order")
decoder.reset()
check(decoder.decode(Data([0x7F])) == [11, -19], "ADPCM signed decode")
decoder.reset(predictor: 100_000, stepIndex: 1_000)
check(decoder.predictor == 32_767 && decoder.stepIndex == 88, "ADPCM state clamping")

check(
    PCMPostprocessor.process([0, 1000, 0], gainDB: 0) == [0, 500, 0] &&
        PCMPostprocessor.process([20_000], gainDB: .infinity) == [20_000],
    "PCM smoothing keeps unity gain when the setting is not finite"
)
check(
    {
        // +24 dB 会把 20_000 推到 316_000，旧实现直接钳成 32767（方波）；
        // 软限幅后必须压在满幅以下，作为“不再削顶”的回归锚点。
        let limited = PCMPostprocessor.process([20_000], gainDB: 24)
        return limited.count == 1 && limited[0] > 32_000 && limited[0] < Int16.max
    }(),
    "PCM gain is soft-limited below full scale instead of hard clipping"
)

var accumulator = FrameAccumulator()
let partial = accumulator.append(Data([1, 2]), frameSize: 3)
let frames = accumulator.append(Data([3, 4, 5, 6, 7]), frameSize: 3)
check(
    partial.isEmpty &&
        frames == [Data([1, 2, 3]), Data([4, 5, 6])] &&
        accumulator.pending == Data([7]),
    "frame accumulation"
)

check(
    RemoteHIDReportParser.usages(
        reportID: 1,
        data: Data([0xF1, 0x00, 0x80, 0x00, 0x00, 0x00])
    ) == Set([UInt16(0xF1), UInt16(0x80)]),
    "RC003 raw HID report"
)
check(
    RemoteHIDReportParser.usages(
        reportID: 1,
        data: Data([0x01, 0x35, 0x00, 0x00, 0x00, 0x00, 0x00])
    ) == Set([UInt16(0x35)]),
    "RC003 included report ID"
)
check(
    RemoteHIDReportParser.usages(reportID: 2, data: Data([0, 0])) == nil &&
        RemoteHIDReportParser.usages(reportID: 1, data: Data()) == nil &&
        RemoteHIDReportParser.usages(reportID: 1, data: Data([1])) == nil,
    "RC003 malformed report rejection"
)
check(
    Set(RemoteButton.usageMap.values).allSatisfy {
        AppSettings.defaultBindings[$0] != nil
    },
    "all known buttons have defaults"
)
check(
    RemoteButton.usageMap == [
        0x28: .ok,
        0x35: .tv,
        0x4A: .home,
        0x4F: .right,
        0x50: .left,
        0x51: .down,
        0x52: .up,
        0x65: .menu,
        0x66: .power,
        0x80: .volumeUp,
        0x81: .volumeDown,
        0xF1: .back,
    ],
    "verified RC003 usage table"
)
check(
    RemoteButton.up.nativeEvent == .keyboard(keyCode: 126) &&
        RemoteButton.ok.nativeEvent == .keyboard(keyCode: 36) &&
        RemoteButton.volumeUp.nativeEvent == .systemKey(type: 0) &&
        RemoteButton.back.nativeEvent == nil,
    "native duplicate-event descriptors"
)
check(
    !HIDPermissionGate.canMonitor(
        mappingEnabled: true,
        inputMonitoringGranted: false,
        accessibilityGranted: true
    ) &&
        !HIDPermissionGate.canMonitor(
            mappingEnabled: true,
            inputMonitoringGranted: true,
            accessibilityGranted: false
        ) &&
        HIDPermissionGate.canMonitor(
            mappingEnabled: true,
            inputMonitoringGranted: true,
            accessibilityGranted: true
        ),
    "HID permission gate fails closed"
)

check(
    HIDPermissionGate.nextPermissionRequest(
        mappingEnabled: false,
        inputMonitoringGranted: false,
        accessibilityGranted: false
    ) == .none &&
        HIDPermissionGate.nextPermissionRequest(
            mappingEnabled: true,
            inputMonitoringGranted: false,
            accessibilityGranted: false
        ) == .inputMonitoring &&
        HIDPermissionGate.nextPermissionRequest(
            mappingEnabled: true,
            inputMonitoringGranted: true,
            accessibilityGranted: false
        ) == .accessibility &&
        HIDPermissionGate.nextPermissionRequest(
            mappingEnabled: true,
            inputMonitoringGranted: true,
            accessibilityGranted: true
        ) == .none,
    "HID permission requests are sequential and opt-in"
)

var voiceFunctionKeyLatch = VoiceFunctionKeyLatch()
let firstVoicePress = voiceFunctionKeyLatch.transition(streaming: true)
let duplicateVoicePress = voiceFunctionKeyLatch.transition(streaming: true)
let firstVoiceRelease = voiceFunctionKeyLatch.transition(streaming: false)
let duplicateVoiceRelease = voiceFunctionKeyLatch.transition(streaming: false)
check(
    firstVoicePress == .press &&
        duplicateVoicePress == nil &&
        firstVoiceRelease == .release &&
        duplicateVoiceRelease == nil &&
        !voiceFunctionKeyLatch.isHeld,
    "voice Fn latch emits one press and one release"
)

let failedVoicePress = voiceFunctionKeyLatch.transition(streaming: true)
if let failedVoicePress {
    voiceFunctionKeyLatch.rollback(failedVoicePress)
}
let voicePressForFailedRelease = voiceFunctionKeyLatch.transition(streaming: true)
let failedVoiceRelease = voiceFunctionKeyLatch.transition(streaming: false)
if let failedVoiceRelease {
    voiceFunctionKeyLatch.rollback(failedVoiceRelease)
}
check(
    failedVoicePress == .press &&
        voicePressForFailedRelease == .press &&
        failedVoiceRelease == .release &&
        voiceFunctionKeyLatch.isHeld,
    "voice Fn latch rolls back failed injection"
)
_ = voiceFunctionKeyLatch.transition(streaming: false)

let unrelatedMapping = HIDUsageMapping(source: 0x0000_0007_0000_0004, destination: 0x0000_0007_0000_0005)
let staleVoiceMapping = HIDUsageMapping(
    source: RemoteVoiceFunctionMappingPolicy.remoteVoiceKey.source,
    destination: 0x0000_0007_0000_00E1
)
let originalConfirmMapping = HIDUsageMapping(
    source: RemoteVoiceFunctionMappingPolicy.handsFreeCancelKey.source,
    destination: 0x0000_0007_0000_0029
)
let hardwareVoiceMappings = RemoteVoiceFunctionMappingPolicy.applying(
    to: [unrelatedMapping, staleVoiceMapping, originalConfirmMapping],
    originalConfirmMapping: originalConfirmMapping,
    cancelWithConfirmKey: false
)
check(
    hardwareVoiceMappings == [
        unrelatedMapping,
        RemoteVoiceFunctionMappingPolicy.remoteVoiceKey,
        originalConfirmMapping,
    ],
    "RC003 hardware voice mapping preserves confirm and unrelated mappings"
)
check(
    RemoteVoiceFunctionMappingPolicy.applying(
        to: hardwareVoiceMappings,
        originalConfirmMapping: originalConfirmMapping,
        cancelWithConfirmKey: false
    ) == hardwareVoiceMappings,
    "RC003 hardware voice mapping is idempotent"
)
let handsFreeMappings = RemoteVoiceFunctionMappingPolicy.applying(
    to: hardwareVoiceMappings,
    originalConfirmMapping: originalConfirmMapping,
    cancelWithConfirmKey: true
)
check(
    handsFreeMappings == [
        unrelatedMapping,
        RemoteVoiceFunctionMappingPolicy.remoteVoiceKey,
        RemoteVoiceFunctionMappingPolicy.handsFreeCancelKey,
    ],
    "RC003 hands-free mapping uses hardware Right Control for confirm cancel"
)
let changedUnrelatedMapping = HIDUsageMapping(
    source: unrelatedMapping.source,
    destination: 0x0000_0007_0000_0006
)
check(
    RemoteVoiceFunctionMappingPolicy.restoring(
        originalVoiceMapping: staleVoiceMapping,
        originalConfirmMapping: originalConfirmMapping,
        in: [
            changedUnrelatedMapping,
            RemoteVoiceFunctionMappingPolicy.remoteVoiceKey,
            RemoteVoiceFunctionMappingPolicy.handsFreeCancelKey,
        ]
    ) == [changedUnrelatedMapping, staleVoiceMapping, originalConfirmMapping] &&
        RemoteVoiceFunctionMappingPolicy.restoring(
            originalVoiceMapping: nil,
            originalConfirmMapping: nil,
            in: [
                changedUnrelatedMapping,
                RemoteVoiceFunctionMappingPolicy.remoteVoiceKey,
                RemoteVoiceFunctionMappingPolicy.handsFreeCancelKey,
            ]
        ) == [changedUnrelatedMapping],
    "RC003 hardware mappings restore both keys and preserve unrelated runtime changes"
)
check(
    HIDUsageMapping(property: RemoteVoiceFunctionMappingPolicy.remoteVoiceKey.property) ==
        RemoteVoiceFunctionMappingPolicy.remoteVoiceKey,
    "RC003 hardware voice mapping property round-trips"
)

check(
    TestToneGenerator.samples(sampleRate: 16_000).count == 16_000 &&
        TestToneGenerator.samples(sampleRate: 8_000).count == 8_000 &&
        TestToneGenerator.samples(sampleRate: 0).isEmpty &&
        TestToneGenerator.samples(sampleRate: -1).isEmpty,
    "test tone sample count follows duration and sample rate"
)
check(
    TestToneGenerator.duration >= 0.8 && TestToneGenerator.duration <= 1.2,
    "test tone duration stays close to 1 second"
)
check(
    TestToneGenerator.frequency >= 200 && TestToneGenerator.frequency <= 2_000,
    "test tone frequency stays in an audible mid-range"
)
check(
    TestToneGenerator.amplitude > 0 && TestToneGenerator.amplitude <= 0.2,
    "test tone amplitude stays low volume"
)
let toneSamples = TestToneGenerator.samples(sampleRate: 16_000)
let toneLimit = Int((Double(Int16.max) * TestToneGenerator.amplitude).rounded()) + 1
check(
    toneSamples.allSatisfy { abs(Int($0)) <= toneLimit },
    "test tone samples never exceed the low-volume safety limit"
)
check(
    !TestToneGate.canPlay(hasSelectedDevice: false, isStreaming: false, isPlaying: false) &&
        !TestToneGate.canPlay(hasSelectedDevice: true, isStreaming: true, isPlaying: false) &&
        !TestToneGate.canPlay(hasSelectedDevice: false, isStreaming: true, isPlaying: false) &&
        !TestToneGate.canPlay(hasSelectedDevice: true, isStreaming: false, isPlaying: true) &&
        !TestToneGate.canPlay(hasSelectedDevice: true, isStreaming: true, isPlaying: true) &&
        !TestToneGate.canPlay(hasSelectedDevice: false, isStreaming: false, isPlaying: true) &&
        !TestToneGate.canPlay(hasSelectedDevice: false, isStreaming: true, isPlaying: true) &&
        TestToneGate.canPlay(hasSelectedDevice: true, isStreaming: false, isPlaying: false),
    "test tone safety gate rejects missing device, active RC003 voice stream, or in-flight playback"
)

// 音频数学与会话统计。SPM 的 swift-testing 在本机跑不了（xcrun 取不到 PlatformPath），
// 所以同一批断言在这里再走一遍，保证真跑得到。
check(
    AudioSampleMath.magnitude(of: Int16.min) == Int(Int16.max) &&
        AudioSampleMath.magnitude(of: Int16.max) == Int(Int16.max) &&
        AudioSampleMath.magnitude(of: -1_234) == 1_234,
    "audio magnitude treats Int16.min as full scale"
)
check(
    AudioSampleMath.peakMagnitude(of: []) == 0 &&
        AudioSampleMath.peakMagnitude(of: [0, 0]) == 0 &&
        AudioSampleMath.peakMagnitude(of: [100, -9_000, 42]) == 9_000 &&
        AudioSampleMath.peakMagnitude(of: [Int16.min]) == Int(Int16.max),
    "audio peak handles empty, silent, and full-scale input"
)
check(
    AudioSampleMath.clampToInt16(32_768) == Int16.max &&
        AudioSampleMath.clampToInt16(-99_999) == Int16.min &&
        AudioSampleMath.clampToInt16(-32_768) == Int16.min &&
        AudioSampleMath.clampToInt16(0) == 0,
    "audio clamp saturates both ends"
)
check(
    AudioSampleMath.clampGainDB(.nan) == 0 &&
        AudioSampleMath.clampGainDB(.infinity) == 0 &&
        AudioSampleMath.clampGainDB(30) == 24 &&
        AudioSampleMath.clampGainDB(-30) == -24 &&
        AudioSampleMath.clampGainDB(6) == 6,
    "audio gain clamp rejects non-finite and caps at 24 dB"
)
check(
    AudioSampleMath.gainFactor(fromDB: 0) == 1 &&
        abs(AudioSampleMath.gainFactor(fromDB: 20) - 10) < 0.000_1 &&
        abs(AudioSampleMath.gainFactor(fromDB: 24) - pow(10.0, 24.0 / 20.0)) < 0.000_1 &&
        AudioSampleMath.gainFactor(fromDB: 999) == AudioSampleMath.gainFactor(fromDB: 24),
    "audio gain factor converts dB to linear and clamps like clampGainDB"
)
check(
    // knee 以下必须原样通过，否则语音主体会被压。
    AudioSampleMath.softLimit(0.5) == 0.5 &&
        AudioSampleMath.softLimit(-0.5) == -0.5 &&
        AudioSampleMath.softLimit(0) == 0 &&
        // 超过 knee 只压峰值，绝不反向、绝不越过 ceiling。
        AudioSampleMath.softLimit(1.0) > 0.75 &&
        AudioSampleMath.softLimit(1.0) < 0.98 &&
        AudioSampleMath.softLimit(20.0) <= 0.98 + 1e-9 &&
        AudioSampleMath.softLimit(-20.0) >= -0.98 - 1e-9 &&
        // 单调：输入越大输出不会变小。
        AudioSampleMath.softLimit(2.0) > AudioSampleMath.softLimit(1.0) &&
        // 参数传反时退化为饱和，不能翻相或除零。
        AudioSampleMath.softLimit(5.0, knee: 0.9, ceiling: 0.8) == 0.8 &&
        AudioSampleMath.softLimit(5.0, knee: 0.5, ceiling: -1) == 0 &&
        !AudioSampleMath.softLimit(.nan).isNaN,
    "audio soft limit is linear below knee, monotonic above, and survives bad parameters"
)
check(
    AudioSampleMath.clamp(5, to: 0...88) == 5 &&
        AudioSampleMath.clamp(-3, to: 0...88) == 0 &&
        AudioSampleMath.clamp(200, to: 0...88) == 88,
    "audio clamp keeps value inside range"
)

var audioStats = AudioSessionStats()
check(audioStats.isEmpty, "audio session stats start empty")
audioStats.recordChunk(byteCount: 120)
audioStats.recordFrame()
audioStats.recordSamples([0, 100, -200])
check(
    audioStats.chunks == 1 && audioStats.bytes == 120 && audioStats.frames == 1 &&
        audioStats.samples == 3 && audioStats.peak == 200 && !audioStats.isEmpty,
    "audio session stats accumulate chunks, frames, samples, and peak"
)
audioStats.recordSamples([10])
check(audioStats.peak == 200, "audio session peak never decreases")
audioStats.recordRejection()
check(audioStats.rejected == 1, "audio session counts rejections separately")
let packetsSummary = audioStats.summary(chunkLabel: "packets")
let buffersSummary = audioStats.summary(chunkLabel: "buffers")
check(
    packetsSummary.contains("packets=1") && packetsSummary.contains("bytes=120") &&
        buffersSummary.contains("buffers=1") && buffersSummary.contains("bytes=120"),
    "audio session summary swaps only the chunk label"
)
audioStats.reset()
check(audioStats.isEmpty && audioStats == AudioSessionStats(), "audio session reset clears every field")

let suiteName = "RemoteMicSelfTest.\(UUID().uuidString)"
if let defaults = UserDefaults(suiteName: suiteName) {
    let saved = try JSONEncoder().encode([
        RemoteButton.back.rawValue: ButtonAction.disabled,
    ])
    defaults.set(saved, forKey: "buttonBindings")
    defaults.set(true, forKey: "exclusiveHID")
    let settings = AppSettings(defaults: defaults)
    check(
        settings.action(for: .back) == .disabled &&
            settings.action(for: .up) == .arrowUp &&
            settings.customMappingEnabled,
        "saved bindings and legacy mapping toggle migrate"
    )
    defaults.removePersistentDomain(forName: suiteName)
} else {
    check(false, "saved bindings merge with defaults")
}

print("RESULT passed=\(passed) failed=\(failed)")
if failed > 0 {
    exit(1)
}
