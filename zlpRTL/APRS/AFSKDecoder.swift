//
//  AFSKDecoder.swift
//  zlpRTL
//
//  APRS 的物理层和链路层：1200 bps AFSK（Bell 202，1200 Hz / 2200 Hz）解调，
//  位同步、NRZI、HDLC 解帧、CRC 校验。输入是 48 kHz 的窄带 FM 鉴相输出。
//  运行在读取线程上。
//

import Foundation

/// 一路判决器：自己的位同步和 HDLC 状态。
/// 几路并行只是 2200 Hz 的权重不同，用来应付对方电台有无预加重造成的两个音强弱不一。
nonisolated private struct HDLCSlicer {
    /// 判决时 2200 Hz 能量乘的权重
    let spaceWeight: Double

    // 位同步
    var lastLevel = false
    var sampledLevel = false
    var pll: Int32 = 0

    // 解帧
    var pattern: UInt8 = 0
    var accumulator: UInt8 = 0
    var bitCount = 0
    var inFrame = false
    var frame: [UInt8] = []

    init(spaceWeight: Double) {
        self.spaceWeight = spaceWeight
    }

    /// 送入一个解出的数据位。遇到结束标志且帧长合理时返回整帧（含末尾 2 字节校验）。
    mutating func push(_ bit: Bool) -> [UInt8]? {
        // 最新的位在最高位
        pattern >>= 1
        if bit { pattern |= 0x80 }

        if pattern == 0x7E {
            // 标志 01111110：一帧结束，也是下一帧开始。
            // 标志的前 7 位已经被当作数据收进来了，所以对齐的帧此时正好多出 7 位
            var result: [UInt8]?
            if bitCount == 7, frame.count >= AFSKDecoder.minFrameLength {
                result = frame
            }
            frame.removeAll(keepingCapacity: true)
            accumulator = 0
            bitCount = 0
            inFrame = true
            return result
        }
        if pattern & 0xFE == 0xFE {
            // 连续 7 个 1：不是合法数据，放弃当前帧
            inFrame = false
            frame.removeAll(keepingCapacity: true)
            return nil
        }
        guard inFrame else { return nil }
        if pattern & 0xFC == 0x7C {
            // 5 个 1 后面的 0 是发送端插入的填充位，丢掉
            return nil
        }

        accumulator >>= 1
        if bit { accumulator |= 0x80 }
        bitCount += 1
        if bitCount == 8 {
            frame.append(accumulator)
            bitCount = 0
            if frame.count > AFSKDecoder.maxFrameLength {
                inFrame = false
                frame.removeAll(keepingCapacity: true)
            }
        }
        return nil
    }
}

nonisolated final class AFSKDecoder {
    static let sampleRate = 48_000.0
    /// 地址 14 字节 + 控制 1 + PID 1 + 校验 2，再少就不可能是 APRS
    static let minFrameLength = 18
    static let maxFrameLength = 330

    /// 一个码元的采样点数：48000 / 1200
    private static let samplesPerBit = 40
    /// 1200 Hz 和 2200 Hz 在 48 kHz 下的公共周期
    private static let tablePeriod = 240
    /// 每个采样点锁相环前进的量，溢出一次就是一个码元：2³² × 1200 / 48000
    private static let pllStep: Int32 = 107_374_182
    /// 同一帧被几路判决器重复解出时，在这么多采样点内只报一次
    private static let duplicateWindow = 48_000

    private let markCos: [Float]
    private let markSin: [Float]
    private let spaceCos: [Float]
    private let spaceSin: [Float]
    private var tableIndex = 0

    // 一个码元长的滑动窗口，分别存四路乘积
    private var ringMarkI = [Float](repeating: 0, count: AFSKDecoder.samplesPerBit)
    private var ringMarkQ = [Float](repeating: 0, count: AFSKDecoder.samplesPerBit)
    private var ringSpaceI = [Float](repeating: 0, count: AFSKDecoder.samplesPerBit)
    private var ringSpaceQ = [Float](repeating: 0, count: AFSKDecoder.samplesPerBit)
    private var ringIndex = 0
    // 窗口内的和用双精度累加，长时间运行也不会漂
    private var sumMarkI = 0.0
    private var sumMarkQ = 0.0
    private var sumSpaceI = 0.0
    private var sumSpaceQ = 0.0

    private var dcState: Float = 0
    private let dcAlpha = Float(1 - exp(-2 * Double.pi * 100 / AFSKDecoder.sampleRate))

    private var slicers = [
        HDLCSlicer(spaceWeight: 1.0),
        HDLCSlicer(spaceWeight: 0.55),
        HDLCSlicer(spaceWeight: 0.3),
    ]

    private var sampleCounter = 0
    private var lastFrame: [UInt8] = []
    private var lastFrameSample = -AFSKDecoder.duplicateWindow

    /// 校验通过的帧（已去掉末尾的校验字节）。
    private let onFrame: ([UInt8]) -> Void

    init(onFrame: @escaping ([UInt8]) -> Void) {
        self.onFrame = onFrame
        let period = AFSKDecoder.tablePeriod
        func table(_ frequency: Double, _ function: (Double) -> Double) -> [Float] {
            (0..<period).map { Float(function(2 * .pi * frequency * Double($0) / AFSKDecoder.sampleRate)) }
        }
        markCos = table(1200, cos)
        markSin = table(1200, sin)
        spaceCos = table(2200, cos)
        spaceSin = table(2200, sin)
    }

    /// 处理一段 48 kHz 的鉴相输出。这里已经是音频速率，可以逐点循环。
    func process(_ samples: [Float]) {
        let window = AFSKDecoder.samplesPerBit
        let period = AFSKDecoder.tablePeriod

        for raw in samples {
            // 去直流：频率有偏差时鉴相输出带直流，会漏进 2200 Hz 的相关结果
            var x = raw.isFinite ? raw : 0
            dcState += dcAlpha * (x - dcState)
            x -= dcState

            // 和两个音各自的正交本振相乘，在一个码元长的窗口内求和，得到两个音的能量
            let markI = x * markCos[tableIndex]
            let markQ = x * markSin[tableIndex]
            let spaceI = x * spaceCos[tableIndex]
            let spaceQ = x * spaceSin[tableIndex]
            tableIndex += 1
            if tableIndex == period { tableIndex = 0 }

            sumMarkI += Double(markI) - Double(ringMarkI[ringIndex])
            sumMarkQ += Double(markQ) - Double(ringMarkQ[ringIndex])
            sumSpaceI += Double(spaceI) - Double(ringSpaceI[ringIndex])
            sumSpaceQ += Double(spaceQ) - Double(ringSpaceQ[ringIndex])
            ringMarkI[ringIndex] = markI
            ringMarkQ[ringIndex] = markQ
            ringSpaceI[ringIndex] = spaceI
            ringSpaceQ[ringIndex] = spaceQ
            ringIndex += 1
            if ringIndex == window { ringIndex = 0 }

            let markEnergy = sumMarkI * sumMarkI + sumMarkQ * sumMarkQ
            let spaceEnergy = sumSpaceI * sumSpaceI + sumSpaceQ * sumSpaceQ
            sampleCounter += 1

            for index in slicers.indices {
                let level = markEnergy > spaceEnergy * slicers[index].spaceWeight

                // 锁相环溢出（正数加到变负）的时刻是码元正中，在这里取样
                let previous = slicers[index].pll
                slicers[index].pll = previous &+ AFSKDecoder.pllStep
                if previous > 0 && slicers[index].pll < 0 {
                    // NRZI：电平不变是 1，翻转是 0
                    let bit = level == slicers[index].sampledLevel
                    slicers[index].sampledLevel = level
                    if let frame = slicers[index].push(bit) {
                        accept(frame)
                    }
                }

                // 电平翻转应该发生在相位 0 附近，每次翻转把相位往 0 拉一点
                if level != slicers[index].lastLevel {
                    slicers[index].lastLevel = level
                    slicers[index].pll = Int32(Double(slicers[index].pll) * 0.74)
                }
            }
        }
    }

    private func accept(_ frame: [UInt8]) {
        let count = frame.count
        guard count >= AFSKDecoder.minFrameLength else { return }
        let body = Array(frame[0..<(count - 2)])
        // 校验字节低位在前
        let received = UInt16(frame[count - 2]) | UInt16(frame[count - 1]) << 8
        guard AFSKDecoder.checksum(body) == received else { return }

        if body == lastFrame, sampleCounter - lastFrameSample < AFSKDecoder.duplicateWindow {
            return
        }
        lastFrame = body
        lastFrameSample = sampleCounter
        onFrame(body)
    }

    /// AX.25 的帧校验：CRC-16/X.25。
    static func checksum(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = crc & 1 != 0 ? (crc >> 1) ^ 0x8408 : crc >> 1
            }
        }
        return ~crc
    }
}
