//
//  Band.swift
//  zlpRTL
//
//  接收种类的预设表（日本规格）。要增加新种类，在这里加一个 case 并填好预设即可。
//

import Foundation

/// 一个种类内的连续频段。
nonisolated struct BandSegment: Sendable, Hashable {
    let name: String
    let lowerHz: UInt32
    let upperHz: UInt32
    let defaultHz: UInt32
}

nonisolated enum Band: String, CaseIterable, Identifiable, Sendable {
    case broadcast
    case amateur
    case airband
    case aprs
    case adsb

    var id: String { rawValue }

    var title: String {
        switch self {
        case .broadcast: return localized("FM 广播")
        case .amateur: return localized("V/U 业余")
        case .airband: return localized("航空无线")
        case .aprs: return "APRS"
        case .adsb: return "ADS-B"
        }
    }

    var systemImage: String {
        switch self {
        case .broadcast: return "radio"
        case .amateur: return "antenna.radiowaves.left.and.right"
        case .airband: return "airplane"
        case .aprs: return "mappin.and.ellipse"
        case .adsb: return "airplane.circle"
        }
    }

    var modeName: String {
        switch self {
        case .broadcast: return localized("宽带 FM")
        case .amateur: return localized("窄带 FM")
        case .airband: return "AM"
        case .aprs: return localized("窄带 FM · AFSK 1200 bps")
        case .adsb: return localized("脉冲位置调制")
        }
    }

    var mode: DemodMode {
        switch self {
        case .broadcast: return .wfm
        case .amateur: return .nfm
        case .airband: return .am
        case .aprs: return .nfm
        // ADS-B 不经过 DSPPipeline，这个值用不到
        case .adsb: return .nfm
        }
    }

    var segments: [BandSegment] {
        switch self {
        case .broadcast:
            return [BandSegment(name: "FM", lowerHz: 76_000_000, upperHz: 95_000_000, defaultHz: 80_000_000)]
        case .amateur:
            // 默认停在日本的 FM 呼叫频率上
            return [
                BandSegment(name: "144 MHz", lowerHz: 144_000_000, upperHz: 146_000_000, defaultHz: 145_000_000),
                BandSegment(name: "430 MHz", lowerHz: 430_000_000, upperHz: 440_000_000, defaultHz: 433_000_000),
            ]
        case .airband:
            return [BandSegment(name: "VHF", lowerHz: 118_000_000, upperHz: 137_000_000, defaultHz: 128_800_000)]
        case .aprs:
            // 频率固定。144.66 是日本的 1200 bps 频率（144.64 是 9600 bps，解不了）；145.825 是国际空间站的数字中继
            return [
                BandSegment(name: localized("地面 144.66"), lowerHz: 144_660_000, upperHz: 144_660_000, defaultHz: 144_660_000),
                BandSegment(name: localized("空间站 145.825"), lowerHz: 145_825_000, upperHz: 145_825_000, defaultHz: 145_825_000),
            ]
        case .adsb:
            return [BandSegment(name: "1090 MHz", lowerHz: 1_090_000_000, upperHz: 1_090_000_000, defaultHz: 1_090_000_000)]
        }
    }

    /// 调谐步进
    var stepHz: UInt32 {
        switch self {
        case .broadcast: return 100_000
        case .amateur, .aprs: return 20_000
        case .airband: return 25_000
        // 频率固定，步进用不到，只是不能为 0
        case .adsb: return 1_000_000
        }
    }

    /// 窄带模式用较低的采样率，让十几 kHz 宽的信号在频谱上看得清
    var sampleRate: UInt32 {
        switch self {
        case .broadcast: return 2_400_000
        case .amateur, .airband, .aprs: return 960_000
        // 每位 1 µs，2 MS/s 时每位正好 2 个采样点
        case .adsb: return 2_000_000
        }
    }

    /// 硬件中心频率相对收听频率的偏移。窄带信号要避开频谱正中的直流尖峰，取采样率的 1/4
    var offsetHz: Double {
        switch self {
        case .broadcast, .adsb: return 0
        case .amateur, .airband, .aprs: return 240_000
        }
    }

    /// 信号是否断续，断续的种类需要静噪
    var usesSquelch: Bool {
        self != .broadcast && self != .adsb
    }

    /// 是否解 APRS 数据包
    var decodesAPRS: Bool {
        self == .aprs
    }
}
