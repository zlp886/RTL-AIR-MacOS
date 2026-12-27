//
//  DSP.swift
//  zlpRTL
//
//  信号处理：IQ 转浮点、频谱 FFT、频率搬移、宽带 FM / 窄带 FM / AM 解调、静噪。
//  process 运行在读取线程上，其余方法由主线程调用。
//

import Accelerate
import Foundation

nonisolated enum DemodMode: Sendable {
    /// 宽带 FM（广播）
    case wfm
    /// 窄带 FM（业余无线电、对讲机）
    case nfm
    /// 调幅（航空）
    case am
}

nonisolated struct DSPConfig: Sendable, Equatable {
    /// 宽带 FM 时必须是 240 kHz 的整数倍，窄带模式时必须是 48 kHz 的整数倍
    var sampleRate: UInt32
    /// 硬件中心频率减去收听频率。非零时用软件把收听频率搬回零频，避开中心的直流尖峰
    var offsetHz: Double
    var mode: DemodMode
    /// 是否把窄带 FM 的鉴相输出送去解 APRS 数据包
    var decodesAPRS = false
}

/// 带抽取的 FIR 低通滤波器，跨缓冲保持连续。
nonisolated final class FIRDecimator {
    private let taps: [Float]
    private let factor: Int
    private var pending: [Float] = []

    /// - Parameters:
    ///   - factor: 抽取倍数
    ///   - cutoff: 截止频率，以输入采样率归一化（0…0.5）
    ///   - tapCount: 滤波器阶数（奇数）
    init(factor: Int, cutoff: Double, tapCount: Int) {
        self.factor = factor
        let middle = Double(tapCount - 1) / 2
        var taps = [Float](repeating: 0, count: tapCount)
        var sum: Float = 0
        for n in 0..<tapCount {
            let x = Double(n) - middle
            let sinc = x == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
            let window = 0.54 - 0.46 * cos(2 * .pi * Double(n) / Double(tapCount - 1))
            taps[n] = Float(sinc * window)
            sum += taps[n]
        }
        self.taps = taps.map { $0 / sum }
    }

    func process(_ input: [Float]) -> [Float] {
        pending.append(contentsOf: input)
        let tapCount = taps.count
        guard pending.count >= tapCount else { return [] }
        let outputCount = (pending.count - tapCount) / factor + 1
        var output = [Float](repeating: 0, count: outputCount)
        vDSP_desamp(pending, vDSP_Stride(factor), taps, &output,
                    vDSP_Length(outputCount), vDSP_Length(tapCount))
        pending.removeFirst(outputCount * factor)
        return output
    }
}

nonisolated final class DSPPipeline: @unchecked Sendable {
    static let fftSize = 2048
    static let audioRate = 48_000.0
    /// 宽带 FM 解调前的中频采样率
    private static let wideIFRate = 240_000.0
    /// 广播 FM 最大频偏
    private static let wideDeviation = 75_000.0
    /// 窄带 FM 最大频偏
    private static let narrowDeviation = 5_000.0
    /// 广播去加重时间常数（日本、中国、欧洲为 50 µs）
    private static let wideDeemphasis = 50e-6
    /// 窄带 FM 去加重，转折频率约 300 Hz
    private static let narrowDeemphasis = 530e-6
    /// 信号消失后静噪保持打开的缓冲个数，避免句子中间被切断
    private static let squelchHangBlocks = 25

    private let stateLock = NSLock()
    private let outputLock = NSLock()

    // 频谱（outputLock 保护）
    private let dft: vDSP_DFT_Setup
    private let window: [Float]
    private let windowGain: Float
    private var averagedPower = [Float](repeating: 0, count: DSPPipeline.fftSize)
    private var hasSpectrum = false
    private var channelLevel: Float?

    // 解调（stateLock 保护）
    private var config: DSPConfig
    private var stageI: FIRDecimator
    private var stageQ: FIRDecimator
    private var audioDecimator: FIRDecimator?
    private var oscillatorCos: [Float] = []
    private var oscillatorSin: [Float] = []
    private var oscillatorPeriod = 1
    private var oscillatorPhase = 0
    private var previousI: Float = 0
    private var previousQ: Float = 0
    private var deemphasisState: Float = 0
    private var highPassState: Float = 0
    private var carrierLevel: Float = 0
    private var squelchThreshold: Float?
    private var squelchOpen = false
    private var squelchHang = 0
    private var audioEnabled = true

    private let audioSink: @Sendable ([Float]) -> Void
    private let aprsDecoder: AFSKDecoder

    /// - Parameters:
    ///   - audioSink: 解调出的 48 kHz 音频
    ///   - packetSink: 校验通过的 APRS 帧（AX.25，不含校验字节），在读取线程上调用
    init(config: DSPConfig,
         audioSink: @escaping @Sendable ([Float]) -> Void,
         packetSink: @escaping @Sendable ([UInt8]) -> Void) {
        self.config = config
        self.audioSink = audioSink
        aprsDecoder = AFSKDecoder(onFrame: packetSink)

        let size = DSPPipeline.fftSize
        dft = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(size), .FORWARD)!
        var window = [Float](repeating: 0, count: size)
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
        self.window = window
        let windowSum = window.reduce(0, +)
        windowGain = windowSum * windowSum

        let stages = DSPPipeline.makeStages(config)
        stageI = stages.i
        stageQ = stages.q
        audioDecimator = stages.audio
        oscillatorPeriod = DSPPipeline.oscillatorPeriod(config)
    }

    deinit {
        vDSP_DFT_DestroySetup(dft)
    }

    private static func makeStages(_ config: DSPConfig) -> (i: FIRDecimator, q: FIRDecimator, audio: FIRDecimator?) {
        let sampleRate = Double(config.sampleRate)
        switch config.mode {
        case .wfm:
            let factor = max(Int((sampleRate / wideIFRate).rounded()), 1)
            let cutoff = 100_000.0 / sampleRate
            let tapCount = 8 * factor + 1
            let audioFactor = Int(wideIFRate / audioRate)
            return (
                FIRDecimator(factor: factor, cutoff: cutoff, tapCount: tapCount),
                FIRDecimator(factor: factor, cutoff: cutoff, tapCount: tapCount),
                FIRDecimator(factor: audioFactor, cutoff: 16_000.0 / wideIFRate, tapCount: 16 * audioFactor + 1)
            )
        case .nfm, .am:
            // 一级直接抽到 48 kHz，这个滤波器同时决定信道选择性
            let factor = max(Int((sampleRate / audioRate).rounded()), 1)
            let cutoff = (config.mode == .nfm ? 8_500.0 : 4_500.0) / sampleRate
            let tapCount = 48 * factor + 1
            return (
                FIRDecimator(factor: factor, cutoff: cutoff, tapCount: tapCount),
                FIRDecimator(factor: factor, cutoff: cutoff, tapCount: tapCount),
                nil
            )
        }
    }

    /// 本振表的周期（采样点数）。偏移是采样率的简单分数时周期很短。
    private static func oscillatorPeriod(_ config: DSPConfig) -> Int {
        let offset = Int(abs(config.offsetHz).rounded())
        guard offset > 0 else { return 1 }
        var a = Int(config.sampleRate)
        var b = offset
        while b != 0 {
            (a, b) = (b, a % b)
        }
        return Int(config.sampleRate) / a
    }

    // MARK: 配置（主线程调用）

    func configure(_ newConfig: DSPConfig) {
        stateLock.lock()
        let rateChanged = newConfig.sampleRate != config.sampleRate
        if newConfig != config {
            config = newConfig
            let stages = DSPPipeline.makeStages(newConfig)
            stageI = stages.i
            stageQ = stages.q
            audioDecimator = stages.audio
            oscillatorPeriod = DSPPipeline.oscillatorPeriod(newConfig)
            oscillatorPhase = 0
            oscillatorCos = []
            oscillatorSin = []
            previousI = 0
            previousQ = 0
            deemphasisState = 0
            highPassState = 0
            carrierLevel = 0
            squelchOpen = false
            squelchHang = 0
        }
        stateLock.unlock()

        if rateChanged {
            outputLock.lock()
            hasSpectrum = false
            channelLevel = nil
            outputLock.unlock()
        }
    }

    func setAudioEnabled(_ enabled: Bool) {
        stateLock.lock()
        audioEnabled = enabled
        stateLock.unlock()
    }

    /// 静噪门限，单位 dBFS；nil 表示关闭静噪。
    func setSquelch(thresholdDB: Float?) {
        stateLock.lock()
        squelchThreshold = thresholdDB
        stateLock.unlock()
    }

    /// 最新的平均频谱，单位 dBFS，低频在左、硬件中心频率在正中。
    func spectrumSnapshot() -> [Float] {
        outputLock.lock()
        defer { outputLock.unlock() }
        guard hasSpectrum else { return [] }
        return averagedPower.map { 10 * log10(max($0, 1e-12)) }
    }

    /// 收听信道内的信号电平，单位 dBFS。
    func channelLevelSnapshot() -> Float? {
        outputLock.lock()
        defer { outputLock.unlock() }
        return channelLevel
    }

    // MARK: 处理（读取线程调用）

    func process(_ buffer: UnsafeBufferPointer<UInt8>) {
        let count = buffer.count / 2
        guard count > 0, let base = buffer.baseAddress else { return }

        // 交错的无符号 8 位 IQ → 两路 -1…1 的浮点
        var i = [Float](repeating: 0, count: count)
        var q = [Float](repeating: 0, count: count)
        var scale: Float = 1 / 127.5
        var offset: Float = -1
        i.withUnsafeMutableBufferPointer { pointer in
            vDSP_vfltu8(base, 2, pointer.baseAddress!, 1, vDSP_Length(count))
            vDSP_vsmsa(pointer.baseAddress!, 1, &scale, &offset, pointer.baseAddress!, 1, vDSP_Length(count))
        }
        q.withUnsafeMutableBufferPointer { pointer in
            vDSP_vfltu8(base + 1, 2, pointer.baseAddress!, 1, vDSP_Length(count))
            vDSP_vsmsa(pointer.baseAddress!, 1, &scale, &offset, pointer.baseAddress!, 1, vDSP_Length(count))
        }

        updateSpectrum(i: i, q: q)

        stateLock.lock()
        let audio = demodulate(i: i, q: q)
        let shouldPlay = audioEnabled
        stateLock.unlock()

        if shouldPlay && !audio.isEmpty {
            audioSink(audio)
        }
    }

    private func updateSpectrum(i: [Float], q: [Float]) {
        let size = DSPPipeline.fftSize
        guard i.count >= size else { return }

        var windowedI = [Float](repeating: 0, count: size)
        var windowedQ = [Float](repeating: 0, count: size)
        vDSP_vmul(i, 1, window, 1, &windowedI, 1, vDSP_Length(size))
        vDSP_vmul(q, 1, window, 1, &windowedQ, 1, vDSP_Length(size))

        var real = [Float](repeating: 0, count: size)
        var imaginary = [Float](repeating: 0, count: size)
        vDSP_DFT_Execute(dft, windowedI, windowedQ, &real, &imaginary)

        outputLock.lock()
        let smoothing: Float = hasSpectrum ? 0.2 : 1
        let half = size / 2
        for bin in 0..<size {
            let power = (real[bin] * real[bin] + imaginary[bin] * imaginary[bin]) / windowGain
            // FFT 输出的后半段是负频率，挪到左边
            let shifted = (bin + half) % size
            averagedPower[shifted] += smoothing * (power - averagedPower[shifted])
        }
        hasSpectrum = true
        outputLock.unlock()
    }

    private func demodulate(i: [Float], q: [Float]) -> [Float] {
        // 1. 把收听频率搬到零频
        let mixed = config.offsetHz == 0 ? (i, q) : shift(i: i, q: q)

        // 2. 低通抽取，只留下收听的信道
        let channelI = stageI.process(mixed.0)
        let channelQ = stageQ.process(mixed.1)
        let count = min(channelI.count, channelQ.count)
        guard count > 0 else { return [] }

        // 3. 信道电平，用于显示和静噪
        var powerI: Float = 0
        var powerQ: Float = 0
        vDSP_measqv(channelI, 1, &powerI, vDSP_Length(count))
        vDSP_measqv(channelQ, 1, &powerQ, vDSP_Length(count))
        let level = 10 * log10(max(powerI + powerQ, 1e-12))
        outputLock.lock()
        channelLevel = channelLevel.map { $0 + 0.3 * (level - $0) } ?? level
        outputLock.unlock()

        // 4. 解调
        var audio: [Float]
        switch config.mode {
        case .wfm:
            let phase = discriminate(i: channelI, q: channelQ, count: count,
                                     gain: DSPPipeline.wideIFRate / (2 * .pi * DSPPipeline.wideDeviation))
            audio = audioDecimator?.process(phase) ?? phase
            lowPass(&audio, timeConstant: DSPPipeline.wideDeemphasis)
        case .nfm:
            audio = discriminate(i: channelI, q: channelQ, count: count,
                                 gain: DSPPipeline.audioRate / (2 * .pi * DSPPipeline.narrowDeviation))
            // 数据包要用没经过去加重和静噪的原始鉴相输出来解
            if config.decodesAPRS {
                aprsDecoder.process(audio)
            }
            lowPass(&audio, timeConstant: DSPPipeline.narrowDeemphasis)
            // 去掉直流和亚音频，再补回去加重损失的音量
            highPass(&audio, gain: 3)
        case .am:
            audio = envelope(i: channelI, q: channelQ, count: count)
        }
        guard !audio.isEmpty else { return [] }

        // 5. 静噪：关闭时输出静音而不是停止输出，保持音频流连续
        if config.mode != .wfm, let threshold = squelchThreshold {
            if level >= threshold {
                squelchOpen = true
                squelchHang = DSPPipeline.squelchHangBlocks
            } else if squelchHang > 0 {
                squelchHang -= 1
            } else {
                squelchOpen = false
            }
            if !squelchOpen {
                return [Float](repeating: 0, count: audio.count)
            }
        }

        var low: Float = -1
        var high: Float = 1
        var clipped = [Float](repeating: 0, count: audio.count)
        vDSP_vclip(audio, 1, &low, &high, &clipped, 1, vDSP_Length(audio.count))
        return clipped
    }

    /// 乘以 e^(j·2π·offset·n/fs)，把位于 -offset 的收听频率搬到零频。
    private func shift(i: [Float], q: [Float]) -> ([Float], [Float]) {
        let count = i.count
        let needed = count + oscillatorPeriod
        if oscillatorCos.count < needed {
            let step = 2 * Double.pi * config.offsetHz / Double(config.sampleRate)
            oscillatorCos = [Float](repeating: 0, count: needed)
            oscillatorSin = [Float](repeating: 0, count: needed)
            for n in 0..<needed {
                // 按周期取模后再算，保证长表首尾相位一致
                let angle = step * Double(n % oscillatorPeriod)
                oscillatorCos[n] = Float(cos(angle))
                oscillatorSin[n] = Float(sin(angle))
            }
        }

        var outputI = [Float](repeating: 0, count: count)
        var outputQ = [Float](repeating: 0, count: count)
        let phase = oscillatorPhase
        let length = vDSP_Length(count)
        oscillatorCos.withUnsafeBufferPointer { cosPointer in
            oscillatorSin.withUnsafeBufferPointer { sinPointer in
                let cosine = cosPointer.baseAddress! + phase
                let sine = sinPointer.baseAddress! + phase
                // (I + jQ)(cos + j·sin) = (I·cos − Q·sin) + j(I·sin + Q·cos)
                vDSP_vmmsb(i, 1, cosine, 1, q, 1, sine, 1, &outputI, 1, length)
                vDSP_vmma(i, 1, sine, 1, q, 1, cosine, 1, &outputQ, 1, length)
            }
        }
        oscillatorPhase = (phase + count) % oscillatorPeriod
        return (outputI, outputQ)
    }

    /// 鉴相：相邻采样点的相位差 arg(z[n] · conj(z[n-1]))，乘以 gain 归一化。
    private func discriminate(i: [Float], q: [Float], count: Int, gain: Double) -> [Float] {
        let historyI = [previousI] + i.prefix(count)
        let historyQ = [previousQ] + q.prefix(count)
        previousI = i[count - 1]
        previousQ = q[count - 1]

        var real = [Float](repeating: 0, count: count)
        var imaginary = [Float](repeating: 0, count: count)
        historyI.withUnsafeBufferPointer { iPointer in
            historyQ.withUnsafeBufferPointer { qPointer in
                let lastI = iPointer.baseAddress!
                let lastQ = qPointer.baseAddress!
                let currentI = lastI + 1
                let currentQ = lastQ + 1
                let length = vDSP_Length(count)
                vDSP_vmma(currentI, 1, lastI, 1, currentQ, 1, lastQ, 1, &real, 1, length)
                vDSP_vmmsb(currentQ, 1, lastI, 1, currentI, 1, lastQ, 1, &imaginary, 1, length)
            }
        }
        var phase = [Float](repeating: 0, count: count)
        var phaseCount = Int32(count)
        vvatan2f(&phase, imaginary, real, &phaseCount)

        var factor = Float(gain)
        var scaled = [Float](repeating: 0, count: count)
        vDSP_vsmul(phase, 1, &factor, &scaled, 1, vDSP_Length(count))
        return scaled
    }

    /// AM：取包络，再除以载波电平。这样无论信号强弱，音量都只取决于调制深度。
    private func envelope(i: [Float], q: [Float], count: Int) -> [Float] {
        var magnitude = [Float](repeating: 0, count: count)
        vDSP_vdist(i, 1, q, 1, &magnitude, 1, vDSP_Length(count))

        // 载波电平用约 50 ms 的时间常数跟踪
        let alpha = Float(1 / (DSPPipeline.audioRate * 0.05))
        var carrier = carrierLevel
        if carrier == 0 {
            carrier = magnitude[0]
        }
        for index in magnitude.indices {
            let value = magnitude[index]
            carrier += alpha * (value - carrier)
            magnitude[index] = (value - carrier) / max(carrier, 1e-6)
        }
        carrierLevel = carrier
        return magnitude
    }

    /// 一阶低通（去加重）。
    private func lowPass(_ samples: inout [Float], timeConstant: Double) {
        let alpha = Float(1 - exp(-1 / (DSPPipeline.audioRate * timeConstant)))
        var state = deemphasisState
        for index in samples.indices {
            state += alpha * (samples[index] - state)
            samples[index] = state
        }
        deemphasisState = state
    }

    /// 一阶高通，转折频率约 200 Hz。
    private func highPass(_ samples: inout [Float], gain: Float) {
        let alpha = Float(1 - exp(-2 * Double.pi * 200 / DSPPipeline.audioRate))
        var state = highPassState
        for index in samples.indices {
            state += alpha * (samples[index] - state)
            samples[index] = (samples[index] - state) * gain
        }
        highPassState = state
    }
}
