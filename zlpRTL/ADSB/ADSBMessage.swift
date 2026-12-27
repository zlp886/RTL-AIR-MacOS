//
//  ADSBMessage.swift
//  zlpRTL
//
//  解析 112 位的 ADS-B 报文：航班号和飞机类别、空中位置（CPR 编码）、速度和航向、应答机编码和紧急状态。
//  位编号按规范从 1 数起，ME 字段是报文的第 33–88 位，这里单独取出来按 1–56 编号。
//

import Foundation

nonisolated enum ADSBMessage: Sendable, Equatable {
    /// 航班号（最多 8 个字符）和飞机类别（例如 A3、A5，没有报的为 nil）
    case identification(callsign: String, category: String?)
    /// 空中位置。经纬度是 17 位的 CPR 编码，要奇偶两帧配对才能解出来
    case position(altitudeFeet: Int?, isOdd: Bool, latitudeCPR: Int, longitudeCPR: Int)
    /// 地速（节）、航迹角（度，正北为 0，顺时针）、升降率（英尺/分）
    case velocity(speedKnots: Double, track: Double, verticalRate: Int?)
    /// 应答机编码（四位八进制数，没有报的为 nil）和紧急状态（0 表示正常，含义见 emergencyName）
    case status(squawk: String?, emergency: Int)
    /// 其他类型，只用来刷新"最后收到"的时间
    case other

    private static let characters = Array("#ABCDEFGHIJKLMNOPQRSTUVWXYZ##### ###############0123456789######")

    /// - Parameter frame: 14 字节、校验通过的 DF17 / DF18 报文
    /// - Returns: 24 位的 ICAO 地址和报文内容
    static func parse(_ frame: [UInt8]) -> (icao: UInt32, message: ADSBMessage)? {
        guard frame.count == 14 else { return nil }
        let icao = UInt32(frame[1]) << 16 | UInt32(frame[2]) << 8 | UInt32(frame[3])

        var me: UInt64 = 0
        for index in 4..<11 {
            me = me << 8 | UInt64(frame[index])
        }
        /// 取 ME 字段里从 start 位开始的 length 位（start 从 1 数）。
        func field(_ start: Int, _ length: Int) -> Int {
            Int((me >> UInt64(56 - start - length + 1)) & ((UInt64(1) << UInt64(length)) - 1))
        }

        let typeCode = field(1, 5)
        switch typeCode {
        case 1...4:
            var name = ""
            for index in 0..<8 {
                name.append(characters[field(9 + 6 * index, 6)])
            }
            name = name.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return (icao, .other) }
            // 类别 = 组别字母 + 编号。类型码 4、3、2、1 对应 A、B、C、D 组，编号 0 表示没有报
            let number = field(6, 3)
            let category = number == 0 ? nil : "\(["D", "C", "B", "A"][typeCode - 1])\(number)"
            return (icao, .identification(callsign: name, category: category))

        case 9...18:
            // 12 位高度，其中第 8 位（Q）为 1 时是 25 英尺一档的直接编码
            let raw = field(9, 12)
            var altitude: Int?
            if raw != 0, raw & 0x10 != 0 {
                altitude = ((raw & 0xFE0) >> 1 | (raw & 0x0F)) * 25 - 1000
            }
            return (icao, .position(altitudeFeet: altitude, isOdd: field(22, 1) == 1,
                                    latitudeCPR: field(23, 17), longitudeCPR: field(40, 17)))

        case 19:
            // 子类型 1 是亚音速地速，2 是超音速（单位 ×4）；3、4 是空速，不处理
            let subtype = field(6, 3)
            guard subtype == 1 || subtype == 2 else { return (icao, .other) }
            let eastRaw = field(15, 10)
            let northRaw = field(26, 10)
            guard eastRaw != 0, northRaw != 0 else { return (icao, .other) }
            let unit = subtype == 2 ? 4.0 : 1.0
            // 方向位为 1 表示向西 / 向南
            let east = Double(eastRaw - 1) * unit * (field(14, 1) == 1 ? -1 : 1)
            let north = Double(northRaw - 1) * unit * (field(25, 1) == 1 ? -1 : 1)
            var track = atan2(east, north) * 180 / .pi
            if track < 0 { track += 360 }

            let rateRaw = field(38, 9)
            let verticalRate = rateRaw == 0 ? nil : (rateRaw - 1) * 64 * (field(37, 1) == 1 ? -1 : 1)
            return (icao, .velocity(speedKnots: (east * east + north * north).squareRoot(),
                                    track: track, verticalRate: verticalRate))

        case 28:
            // 子类型 1 是紧急状态和应答机编码，其他子类型不处理
            guard field(6, 3) == 1 else { return (icao, .other) }
            return (icao, .status(squawk: squawk(field(12, 13)), emergency: field(9, 3)))

        default:
            return (icao, .other)
        }
    }

    /// 把 13 位的识别码换成四位八进制的应答机编码。
    /// 13 位从高到低依次是 C1 A1 C2 A2 C4 A4 X B1 D1 B2 D2 B4 D4，要重新排成 A、B、C、D 四个数字。
    private static func squawk(_ code: Int) -> String? {
        guard code != 0 else { return nil }
        func digit(_ four: Int, _ two: Int, _ one: Int) -> Int {
            (code & four != 0 ? 4 : 0) + (code & two != 0 ? 2 : 0) + (code & one != 0 ? 1 : 0)
        }
        let a = digit(0x0080, 0x0200, 0x0800)
        let b = digit(0x0002, 0x0008, 0x0020)
        let c = digit(0x0100, 0x0400, 0x1000)
        let d = digit(0x0001, 0x0004, 0x0010)
        return "\(a)\(b)\(c)\(d)"
    }

    /// 紧急状态的英文名（要送到只能显示 ASCII 的设备上，所以不用中文）。0 和不认识的值返回 nil。
    static func emergencyName(_ state: Int) -> String? {
        switch state {
        case 1: return "GENERAL EMERGENCY"
        case 2: return "MEDICAL EMERGENCY"
        case 3: return "MINIMUM FUEL"
        case 4: return "NO COMMUNICATIONS"
        case 5: return "UNLAWFUL INTERFERENCE"
        case 6: return "DOWNED AIRCRAFT"
        default: return nil
        }
    }

    // MARK: CPR 位置解码

    /// 某个纬度上经度方向分成多少个区。
    private static func longitudeZones(_ latitude: Double) -> Int {
        let absolute = abs(latitude)
        if absolute < 1e-9 { return 59 }
        if absolute == 87 { return 2 }
        if absolute > 87 { return 1 }
        let cosine = cos(.pi / 180 * absolute)
        let value = 1 - (1 - cos(.pi / 30)) / (cosine * cosine)
        return Int((2 * .pi / acos(value)).rounded(.down))
    }

    /// 数学意义上的取模，结果不为负。
    private static func modulo(_ value: Double, _ divisor: Double) -> Double {
        let remainder = value.truncatingRemainder(dividingBy: divisor)
        return remainder < 0 ? remainder + divisor : remainder
    }

    /// 用一奇一偶两帧算出全球唯一的位置，不需要知道接收点在哪。
    /// - Parameter latestIsOdd: 两帧里较新的是不是奇帧，位置以较新的那帧为准
    static func globalPosition(evenLatitude: Int, evenLongitude: Int,
                               oddLatitude: Int, oddLongitude: Int,
                               latestIsOdd: Bool) -> (latitude: Double, longitude: Double)? {
        let scale = 131_072.0
        let latEven = Double(evenLatitude) / scale
        let lonEven = Double(evenLongitude) / scale
        let latOdd = Double(oddLatitude) / scale
        let lonOdd = Double(oddLongitude) / scale

        let index = (59 * latEven - 60 * latOdd + 0.5).rounded(.down)
        var resultEven = 360.0 / 60 * (modulo(index, 60) + latEven)
        var resultOdd = 360.0 / 59 * (modulo(index, 59) + latOdd)
        if resultEven >= 270 { resultEven -= 360 }
        if resultOdd >= 270 { resultOdd -= 360 }
        guard abs(resultEven) <= 90, abs(resultOdd) <= 90 else { return nil }

        // 两帧之间飞机跨过了纬度分区的边界，这一对不能用
        guard longitudeZones(resultEven) == longitudeZones(resultOdd) else { return nil }

        let latitude = latestIsOdd ? resultOdd : resultEven
        let zones = Double(longitudeZones(latitude))
        let m = (lonEven * (zones - 1) - lonOdd * zones + 0.5).rounded(.down)
        let count = max(latestIsOdd ? zones - 1 : zones, 1)
        var longitude = 360.0 / count * (modulo(m, count) + (latestIsOdd ? lonOdd : lonEven))
        if longitude >= 180 { longitude -= 360 }
        return (latitude, longitude)
    }
}
