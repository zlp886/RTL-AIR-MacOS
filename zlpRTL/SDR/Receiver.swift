//
//  Receiver.swift
//  zlpRTL
//
//  界面层的接收机状态：管理设备连接、接收种类、参数和实时统计。
//

import Foundation
import Observation

/// 读取线程写、主线程读的流统计。
nonisolated final class StreamStats: @unchecked Sendable {
    private let lock = NSLock()
    private var byteCount = 0
    private var powerSum = 0.0
    private var powerSamples = 0

    func ingest(_ buffer: UnsafeBufferPointer<UInt8>) {
        // 每个缓冲只抽前一小段估算功率，足够驱动电平表
        let probe = min(buffer.count, 4096)
        var sum = 0.0
        for i in 0..<probe {
            let value = (Double(buffer[i]) - 127.5) / 127.5
            sum += value * value
        }
        lock.lock()
        byteCount += buffer.count
        powerSum += sum
        powerSamples += probe
        lock.unlock()
    }

    /// 取出自上次调用以来的累计值并清零。
    func drain() -> (bytes: Int, meanPower: Double?) {
        lock.lock()
        defer {
            byteCount = 0
            powerSum = 0
            powerSamples = 0
            lock.unlock()
        }
        return (byteCount, powerSamples > 0 ? powerSum / Double(powerSamples) : nil)
    }
}

/// 读取线程按当前种类把 IQ 分给两条处理链之一：ADS-B 解调器或 DSPPipeline。
nonisolated final class StreamRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var adsb = false

    var isADSB: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return adsb
        }
        set {
            lock.lock()
            adsb = newValue
            lock.unlock()
        }
    }
}

/// 读取线程解出的 APRS 报文先放在这里，主线程定时取走。
nonisolated final class PacketInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [APRSPacket] = []

    func add(_ packet: APRSPacket) {
        lock.lock()
        packets.append(packet)
        lock.unlock()
    }

    func drain() -> [APRSPacket] {
        lock.lock()
        defer {
            packets = []
            lock.unlock()
        }
        return packets
    }
}

/// 出错的大类。errorMessage 是给人看的中文，这个给程序判断用（PicoCalc 那边只能显示英文）。
nonisolated enum ReceiverFault: Sendable {
    /// 打开或启动设备失败
    case connectFailed
    /// 已连接但收不到数据，多半是设备被拔掉了
    case noData
    case other
}

@Observable
final class Receiver {
    /// 列表里最多保留的 APRS 报文数
    private static let maxPackets = 500

    // 设备
    private(set) var devices: [RTLSDRDeviceInfo] = []
    var selectedDeviceIndex: UInt32?
    private(set) var isConnected = false
    private(set) var tunerName = ""
    private(set) var supportedGains: [Int32] = []
    private(set) var errorMessage: String?
    /// errorMessage 属于哪一类，没有错误时为 nil
    private(set) var fault: ReceiverFault?

    // 接收种类和频率
    private(set) var band: Band = .broadcast
    private(set) var segmentIndex = 0
    /// 正在收听的频率
    private(set) var tunedHz: UInt32 = 80_000_000

    // 参数
    private(set) var isAutoGain = true
    private(set) var gainIndex = 0
    private(set) var isAudioEnabled = true
    private(set) var volume: Float = 0.8
    private(set) var isSquelchEnabled = true
    private(set) var squelchDB: Float = -45

    // 实时数据
    private(set) var measuredSampleRate = 0.0
    private(set) var levelDBFS: Double?
    /// 收听信道内的电平，单位 dBFS
    private(set) var channelLevelDB: Float?
    /// 当前带宽内的频谱，单位 dBFS，硬件中心频率在正中
    private(set) var spectrum: [Float] = []
    /// 收到的 APRS 报文，最新的在最前
    private(set) var packets: [APRSPacket] = []
    /// ADS-B 收到的飞机
    private(set) var aircraft: [Aircraft] = []
    /// ADS-B 每秒收到的报文数
    private(set) var adsbMessageRate = 0.0

    private var device: RTLSDRDevice?
    private let stats = StreamStats()
    private let audio = AudioOutput()
    private let inbox = PacketInbox()
    private let adsb = ADSBReceiver()
    private let router = StreamRouter()
    /// 进入 ADS-B 之前的增益设置，离开时恢复
    private var savedGain: (auto: Bool, index: Int)?
    private var pipeline: DSPPipeline?
    private var refreshTimer: Timer?
    private var refreshTick = 0
    private var lastStatsTime = Date()
    /// 每个频段上次收听的频率，切回来时恢复
    private var lastTuned: [BandSegment: UInt32] = [:]

    var segment: BandSegment { band.segments[segmentIndex] }
    var sampleRate: UInt32 { band.sampleRate }
    /// 硬件中心频率，也是频谱正中对应的频率
    var centerHz: Double { Double(tunedHz) + band.offsetHz }

    var gainDB: Double {
        supportedGains.indices.contains(gainIndex) ? Double(supportedGains[gainIndex]) / 10 : 0
    }

    private var dspConfig: DSPConfig {
        // ADS-B 不经过 DSPPipeline，这时给它一份 FM 广播的配置占位
        let source = band == .adsb ? Band.broadcast : band
        return DSPConfig(sampleRate: source.sampleRate, offsetHz: source.offsetHz, mode: source.mode,
                         decodesAPRS: source.decodesAPRS)
    }

    private var squelchThreshold: Float? {
        band.usesSquelch && isSquelchEnabled ? squelchDB : nil
    }

    // MARK: 设备

    func refreshDevices() {
        devices = RTLSDRDevice.enumerate()
        if let selected = selectedDeviceIndex, !devices.contains(where: { $0.index == selected }) {
            selectedDeviceIndex = nil
        }
        if selectedDeviceIndex == nil {
            selectedDeviceIndex = devices.first?.index
        }
    }

    func connect() {
        guard !isConnected, let index = selectedDeviceIndex else { return }
        clearError()
        do {
            let device = try RTLSDRDevice(index: index)
            try device.setSampleRate(band.sampleRate)
            try device.setCenterFrequency(UInt32(centerHz.rounded()))
            try device.setAutomaticGain()

            tunerName = device.tunerName
            supportedGains = device.supportedGains
            gainIndex = supportedGains.count / 2
            isAutoGain = true

            let audio = self.audio
            let inbox = self.inbox
            let pipeline = DSPPipeline(config: dspConfig) { samples in
                audio.write(samples)
            } packetSink: { frame in
                if let packet = APRSPacket(frame: frame) {
                    inbox.add(packet)
                }
            }
            pipeline.setAudioEnabled(isAudioEnabled)
            pipeline.setSquelch(thresholdDB: squelchThreshold)
            audio.volume = volume
            if isAudioEnabled {
                try audio.start()
            }

            let stats = self.stats
            _ = stats.drain()
            let adsb = self.adsb
            let router = self.router
            adsb.store.reset()
            router.isADSB = band == .adsb
            try device.start { buffer in
                stats.ingest(buffer)
                if router.isADSB {
                    adsb.process(buffer)
                } else {
                    pipeline.process(buffer)
                }
            }

            self.device = device
            self.pipeline = pipeline
            savedGain = nil
            applyGainPolicy()
            isConnected = true
            startRefreshTimer()
        } catch {
            audio.stop()
            fail(error.localizedDescription, .connectFailed)
        }
    }

    func disconnect() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        device?.stop()
        device = nil
        pipeline = nil
        audio.stop()
        isConnected = false
        measuredSampleRate = 0
        levelDBFS = nil
        channelLevelDB = nil
        spectrum = []
        aircraft = []
        adsbMessageRate = 0
    }

    // MARK: 种类和频率

    func selectBand(_ newBand: Band) {
        guard newBand != band else { return }
        lastTuned[segment] = tunedHz
        band = newBand
        segmentIndex = 0
        tunedHz = lastTuned[segment] ?? segment.defaultHz
        applyBand()
    }

    func selectSegment(_ index: Int) {
        guard band.segments.indices.contains(index), index != segmentIndex else { return }
        lastTuned[segment] = tunedHz
        segmentIndex = index
        tunedHz = lastTuned[segment] ?? segment.defaultHz
        applyFrequency()
    }

    /// 调到指定频率，超出当前频段时收到边界上。
    func tune(to hz: Double) {
        let clamped = min(max(hz, Double(segment.lowerHz)), Double(segment.upperHz))
        tunedHz = UInt32(clamped.rounded())
        applyFrequency()
    }

    /// 调到指定频率，并对齐到当前种类的步进（点击频谱时用）。
    func tuneSnapped(to hz: Double) {
        let step = Double(band.stepHz)
        tune(to: (hz / step).rounded() * step)
    }

    func step(by steps: Int) {
        tune(to: Double(tunedHz) + Double(steps) * Double(band.stepHz))
    }

    private func applyBand() {
        // 切换种类后旧频谱和电平都不再对应新的频率范围
        spectrum = []
        channelLevelDB = nil
        aircraft = []
        adsbMessageRate = 0
        router.isADSB = band == .adsb
        if band == .adsb {
            adsb.store.reset()
        } else {
            pipeline?.configure(dspConfig)
            pipeline?.setSquelch(thresholdDB: squelchThreshold)
        }
        applyGainPolicy()
        let rate = band.sampleRate
        apply { try $0.setSampleRate(rate) }
        applyFrequency()
    }

    private func applyFrequency() {
        let hardwareHz = UInt32(centerHz.rounded())
        apply { try $0.setCenterFrequency(hardwareHz) }
    }

    // MARK: 参数

    func setAutoGain(_ auto: Bool) {
        isAutoGain = auto
        applyGain()
    }

    func setGainIndex(_ index: Int) {
        guard supportedGains.indices.contains(index) else { return }
        gainIndex = index
        applyGain()
    }

    func setAudioEnabled(_ enabled: Bool) {
        isAudioEnabled = enabled
        pipeline?.setAudioEnabled(enabled)
        guard isConnected else { return }
        if enabled {
            do {
                try audio.start()
            } catch {
                fail(error.localizedDescription, .other)
            }
        } else {
            audio.stop()
        }
    }

    func setVolume(_ value: Float) {
        volume = value
        audio.volume = value
    }

    func setSquelchEnabled(_ enabled: Bool) {
        isSquelchEnabled = enabled
        pipeline?.setSquelch(thresholdDB: squelchThreshold)
    }

    func setSquelchDB(_ value: Float) {
        squelchDB = value
        pipeline?.setSquelch(thresholdDB: squelchThreshold)
    }

    func clearPackets() {
        _ = inbox.drain()
        packets = []
    }

    /// ADS-B 的脉冲信号不适合自动增益，进入时改成手动最大，离开时恢复原来的设置。
    private func applyGainPolicy() {
        if band == .adsb {
            guard savedGain == nil, !supportedGains.isEmpty else { return }
            savedGain = (isAutoGain, gainIndex)
            isAutoGain = false
            gainIndex = supportedGains.count - 1
            applyGain()
        } else if let saved = savedGain {
            savedGain = nil
            isAutoGain = saved.auto
            gainIndex = saved.index
            applyGain()
        }
    }

    private func applyGain() {
        let auto = isAutoGain
        let gain = supportedGains.indices.contains(gainIndex) ? supportedGains[gainIndex] : nil
        apply { device in
            if auto {
                try device.setAutomaticGain()
            } else if let gain {
                try device.setManualGain(gain)
            }
        }
    }

    private func apply(_ body: (RTLSDRDevice) throws -> Void) {
        guard let device else { return }
        do {
            try body(device)
            clearError()
        } catch {
            fail(error.localizedDescription, .other)
        }
    }

    private func fail(_ message: String, _ kind: ReceiverFault) {
        errorMessage = message
        fault = kind
    }

    private func clearError() {
        errorMessage = nil
        fault = nil
    }

    // MARK: 刷新

    private func startRefreshTimer() {
        lastStatsTime = Date()
        refreshTick = 0
        refreshTimer?.invalidate()
        // 频谱每秒刷新 20 次，统计数字每 0.5 秒刷新一次
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    private func refresh() {
        if let snapshot = pipeline?.spectrumSnapshot(), !snapshot.isEmpty {
            spectrum = snapshot
        }
        refreshTick += 1
        if refreshTick % 4 == 0 {
            channelLevelDB = pipeline?.channelLevelSnapshot()
        }
        if refreshTick % 10 == 0 {
            updateStats()
            if band == .adsb {
                aircraft = adsb.store.snapshot(now: Date())
            }
            let received = inbox.drain()
            if !received.isEmpty {
                packets.insert(contentsOf: received.reversed(), at: 0)
                if packets.count > Receiver.maxPackets {
                    packets.removeLast(packets.count - Receiver.maxPackets)
                }
            }
        }
    }

    private func updateStats() {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastStatsTime)
        lastStatsTime = now
        guard elapsed > 0 else { return }

        let (bytes, meanPower) = stats.drain()
        // 每个采样点是 I、Q 两个字节
        measuredSampleRate = Double(bytes) / 2 / elapsed
        adsbMessageRate = Double(adsb.store.drainMessageCount()) / elapsed
        levelDBFS = meanPower.map { 10 * log10(max($0, 1e-10)) }

        if bytes == 0, device?.isStreaming == true {
            fail(localized("没有收到数据，设备可能已被拔出"), .noData)
        } else if bytes > 0, fault == .noData {
            // 数据又来了，把提示撤掉
            clearError()
        }
    }
}
