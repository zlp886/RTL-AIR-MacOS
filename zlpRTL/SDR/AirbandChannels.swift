//
//  AirbandChannels.swift
//  zlpRTL
//
//  航空无线的频率表。增加机场或修正频率只需要改这个文件。
//
//  羽田的数据来自 SkyVector（https://skyvector.com/airport/RJTT），该页面只显示两位小数，
//  这里按 25 kHz 信道间隔补全了第三位。不是官方数据，也没有标注数据日期，
//  个别频率可能已变更；官方数据见国土交通省 AIS Japan 的 AIP。
//

import Foundation

nonisolated struct AirbandChannel: Identifiable, Hashable, Sendable {
    let name: String
    let frequencyHz: UInt32

    var id: UInt32 { frequencyHz }
}

nonisolated struct AirbandGroup: Identifiable, Hashable, Sendable {
    let title: String
    let channels: [AirbandChannel]

    var id: String { title }
}

nonisolated struct Airport: Identifiable, Hashable, Sendable {
    let code: String
    let name: String
    let groups: [AirbandGroup]

    var id: String { code }
}

nonisolated enum AirbandDirectory {
    static let airports: [Airport] = [haneda]

    static let haneda = Airport(
        code: "RJTT",
        name: localized("羽田机场"),
        groups: [
            group("ATIS 机场情报", "Tokyo Intl Airport ATIS", [128.800]),
            group("放行", "Tokyo Delivery", [121.825, 121.875]),
            group("地面", "Tokyo Ground", [118.225, 121.625, 121.700, 121.975, 122.075]),
            group("塔台", "Tokyo Tower", [118.100, 118.575, 118.725, 118.800, 124.350, 126.200]),
            group("离场", "Tokyo Departure", [119.600, 120.600, 120.800, 124.200, 125.525, 126.000, 127.500, 127.600]),
            group("进近", "Tokyo Approach", [119.100, 119.400, 119.650, 119.700, 121.275, 124.400, 125.200, 125.400, 125.800, 127.700]),
            group("雷达", "Tokyo Radar", [119.025, 120.200, 120.900, 123.600, 124.000, 125.100, 126.500]),
            group("紧急", "Emergency", [121.500]),
        ]
    )

    private static func group(_ title: String, _ callsign: String, _ frequenciesMHz: [Double]) -> AirbandGroup {
        AirbandGroup(
            title: localized(title),
            channels: frequenciesMHz.map {
                AirbandChannel(name: callsign, frequencyHz: UInt32(($0 * 1e6).rounded()))
            }
        )
    }
}
