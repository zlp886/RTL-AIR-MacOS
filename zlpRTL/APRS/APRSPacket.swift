//
//  APRSPacket.swift
//  zlpRTL
//
//  把 AX.25 帧解析成 APRS 报文：呼号、路径、正文，并把位置报文翻译成看得懂的内容。
//  支持普通格式、压缩格式和 Mic-E 格式（手持台、车载台常用，位置藏在目的地址和几个不可读的字节里）。
//

import Foundation

nonisolated struct APRSPacket: Identifiable, Sendable {
    let id = UUID()
    let time: Date
    /// 发送者呼号，带 SSID，例如 JA1ABC-9
    let source: String
    let destination: String
    /// 中继路径，已经转发过的带 * 号
    let path: [String]
    /// 报文类型的中文名
    let kind: String
    /// 报文原文
    let text: String

    // 以下是翻译出来的内容，报文里没有的为 nil
    let latitude: Double?
    let longitude: Double?
    /// 台站图标代表的东西，例如"人""汽车"
    let symbol: String?
    let speedKmh: Double?
    /// 航向，正北为 0，顺时针
    let course: Int?
    let altitudeMeters: Int?
    /// Mic-E 的状态，例如"在途"
    let status: String?
    /// 发报的电台型号
    let device: String?
    /// 去掉各种编码之后，人写的那部分文字
    let comment: String?

    /// 翻译结果的中间形式。
    private struct Decoded {
        var latitude: Double?
        var longitude: Double?
        var symbol: String?
        var speedKmh: Double?
        var course: Int?
        var altitudeMeters: Int?
        var status: String?
        var device: String?
        var comment: String?
    }

    /// - Parameter frame: 校验通过、已去掉校验字节的 AX.25 帧
    init?(frame: [UInt8], time: Date = Date()) {
        // 地址区：目的、源、最多 8 个中继，每个 7 字节，最后一个的最低位是 1
        var addresses: [String] = []
        var offset = 0
        var isLast = false
        while !isLast {
            guard addresses.count < 10, offset + 7 <= frame.count else { return nil }
            var call = ""
            for index in 0..<6 {
                let byte = frame[offset + index]
                // 地址字符左移了一位存放
                guard byte & 1 == 0 else { return nil }
                let character = byte >> 1
                let isLetter = character >= 0x41 && character <= 0x5A
                let isDigit = character >= 0x30 && character <= 0x39
                guard isLetter || isDigit || character == 0x20 else { return nil }
                call.append(Character(UnicodeScalar(character)))
            }
            call = call.trimmingCharacters(in: .whitespaces)
            guard !call.isEmpty else { return nil }

            let last = frame[offset + 6]
            let ssid = Int(last >> 1) & 0x0F
            if ssid != 0 {
                call += "-\(ssid)"
            }
            // 中继地址的最高位表示"已经由它转发过"
            if addresses.count >= 2, last & 0x80 != 0 {
                call += "*"
            }
            addresses.append(call)
            isLast = last & 1 != 0
            offset += 7
        }
        guard addresses.count >= 2 else { return nil }

        // APRS 只用无编号信息帧：控制字节 0x03，协议字节 0xF0
        guard offset + 2 <= frame.count, frame[offset] == 0x03, frame[offset + 1] == 0xF0 else { return nil }
        let info = Array(frame[(offset + 2)...])
        // Mic-E 把纬度编在目的地址的 6 个字符里
        let destinationCharacters = frame[0..<6].map { $0 >> 1 }

        self.time = time
        destination = addresses[0]
        source = addresses[1]
        path = Array(addresses.dropFirst(2))
        kind = APRSPacket.kindName(info.first)
        text = APRSPacket.decodeText(info)

        let decoded = APRSPacket.translate(info, destination: destinationCharacters)
        latitude = decoded.latitude
        longitude = decoded.longitude
        symbol = decoded.symbol
        speedKmh = decoded.speedKmh
        course = decoded.course
        altitudeMeters = decoded.altitudeMeters
        status = decoded.status
        device = decoded.device
        comment = decoded.comment
    }

    private static func kindName(_ type: UInt8?) -> String {
        guard let type else { return localized("空") }
        switch Character(UnicodeScalar(type)) {
        case "!", "=", "/", "@": return localized("位置")
        case "`", "'": return localized("位置 (Mic-E)")
        case ":": return localized("消息")
        case ";": return localized("物体")
        case ")": return localized("项目")
        case ">": return localized("状态")
        case "T": return localized("遥测")
        case "_": return localized("气象")
        case "}": return localized("第三方")
        case "?": return localized("查询")
        default: return localized("其他")
        }
    }

    /// 日本的台站注释可能是 UTF-8 也可能是 Shift_JIS，依次尝试。
    private static func decodeText(_ info: [UInt8]) -> String {
        let data = Data(info)
        let decoded = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .shiftJIS)
            ?? String(decoding: info.map { $0 < 0x80 ? $0 : 0x3F }, as: UTF8.self)
        // 控制字符（Mic-E 里很多）换成点，避免打乱列表排版
        let cleaned = decoded.unicodeScalars.map { scalar -> Character in
            scalar.value < 0x20 || scalar.value == 0x7F ? "·" : Character(scalar)
        }
        return String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "· "))
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    /// 字符的 ASCII 码，写起来比十六进制好认。
    private static func ascii(_ character: Character) -> UInt8 {
        character.asciiValue ?? 0
    }

    // MARK: 翻译

    private static func translate(_ info: [UInt8], destination: [UInt8]) -> Decoded {
        guard let type = info.first else { return Decoded() }
        switch Character(UnicodeScalar(type)) {
        case "`", "'":
            return micE(info, destination: destination) ?? Decoded()
        case "!", "=":
            return position(info, start: 1)
        case "/", "@":
            // 带 7 个字符的时间戳
            return position(info, start: 8)
        case ";":
            // 物体：9 个字符的名字、1 个状态字符、7 个字符的时间戳
            return position(info, start: 18)
        case ":":
            // 消息：9 个字符的收件人，冒号，正文，可能带 {编号
            guard info.count > 11, info[10] == ascii(":") else { return Decoded() }
            let addressee = decodeText(Array(info[1..<10]))
            var body = decodeText(Array(info[11...]))
            if let brace = body.lastIndex(of: "{") {
                body = String(body[..<brace])
            }
            return Decoded(comment: String(format: localized("发给 %@：%@"), addressee, body))
        case ">":
            return Decoded(comment: decodeText(Array(info.dropFirst())))
        default:
            return Decoded()
        }
    }

    private static func position(_ info: [UInt8], start: Int) -> Decoded {
        guard info.count > start else { return Decoded() }
        return (isDigit(info[start]) ? plainPosition(info, start) : compressedPosition(info, start)) ?? Decoded()
    }

    /// 普通格式：DDMM.mmN 加符号表字符，再加 DDDMM.mmE 和符号字符，后面是注释。
    private static func plainPosition(_ info: [UInt8], _ start: Int) -> Decoded? {
        guard info.count >= start + 19 else { return nil }

        /// 读一段数字；为了模糊位置而留的空格当作 0。
        func number(_ from: Int, _ length: Int) -> Double? {
            var characters = ""
            for index in from..<(from + length) {
                let byte = info[index]
                if byte == 0x20 {
                    characters.append("0")
                } else if isDigit(byte) || byte == 0x2E {
                    characters.append(Character(UnicodeScalar(byte)))
                } else {
                    return nil
                }
            }
            return Double(characters)
        }

        guard let latDegrees = number(start, 2), let latMinutes = number(start + 2, 5),
              let lonDegrees = number(start + 9, 3), let lonMinutes = number(start + 12, 5) else { return nil }
        let north = info[start + 7]
        let east = info[start + 17]
        guard north == ascii("N") || north == ascii("S"), east == ascii("E") || east == ascii("W") else { return nil }

        var latitude = latDegrees + latMinutes / 60
        var longitude = lonDegrees + lonMinutes / 60
        guard latitude <= 90, longitude <= 180 else { return nil }
        if north == ascii("S") { latitude = -latitude }
        if east == ascii("W") { longitude = -longitude }

        var decoded = Decoded(latitude: latitude, longitude: longitude,
                              symbol: symbolName(table: info[start + 8], code: info[start + 18]))
        var tail = Array(info[(start + 19)...])
        // 注释开头的 CCC/SSS 是航向（度）和速度（节）
        if tail.count >= 7, tail[3] == ascii("/"),
           tail[0..<3].allSatisfy(isDigit), tail[4..<7].allSatisfy(isDigit) {
            let courseValue = Int(String(decoding: tail[0..<3], as: UTF8.self)) ?? 0
            let knots = Double(String(decoding: tail[4..<7], as: UTF8.self)) ?? 0
            decoded.course = courseValue % 360
            decoded.speedKmh = knots * 1.852
            tail.removeFirst(7)
        }
        finishComment(&decoded, tail)
        return decoded
    }

    /// 压缩格式：符号表字符后面是各 4 个字符的 91 进制纬度和经度，再是符号字符和 3 个附加字节。
    private static func compressedPosition(_ info: [UInt8], _ start: Int) -> Decoded? {
        guard info.count >= start + 13 else { return nil }

        func base91(_ from: Int) -> Double? {
            var value = 0.0
            for index in from..<(from + 4) {
                let byte = info[index]
                guard byte >= 33, byte <= 124 else { return nil }
                value = value * 91 + Double(byte - 33)
            }
            return value
        }

        guard let y = base91(start + 1), let x = base91(start + 5) else { return nil }
        let latitude = 90 - y / 380_926
        let longitude = -180 + x / 190_463
        guard abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }

        var decoded = Decoded(latitude: latitude, longitude: longitude,
                              symbol: symbolName(table: info[start], code: info[start + 9]))
        finishComment(&decoded, Array(info[(start + 13)...]))
        return decoded
    }

    /// 从注释里取出 /A=xxxxxx 形式的高度（英尺），剩下的就是人写的文字。
    private static func finishComment(_ decoded: inout Decoded, _ bytes: [UInt8]) {
        var tail = bytes
        let marker = Array("/A=".utf8)
        if tail.count >= 9 {
            for index in 0...(tail.count - 9) where Array(tail[index..<(index + 3)]) == marker {
                let digits = String(decoding: tail[(index + 3)..<(index + 9)], as: UTF8.self)
                if let feet = Int(digits) {
                    decoded.altitudeMeters = Int((Double(feet) * 0.3048).rounded())
                    tail.removeSubrange(index..<(index + 9))
                }
                break
            }
        }
        let comment = decodeText(tail)
        decoded.comment = comment.isEmpty ? nil : comment
    }

    // MARK: Mic-E

    /// Mic-E：纬度、南北、东西和状态编在目的地址的 6 个字符里；
    /// 正文第 2–4 字节是经度，第 5–7 字节是速度和航向，第 8、9 字节是符号，后面是可选的高度、注释和机型标记。
    private static func micE(_ info: [UInt8], destination: [UInt8]) -> Decoded? {
        guard info.count >= 9, destination.count == 6 else { return nil }
        guard info[1...6].allSatisfy({ $0 >= 28 && $0 <= 127 }) else { return nil }

        // 目的地址的每个字符：0–9、A–J、P–Y 是数字，K、L、Z 是空格（模糊位置，当作 0）。
        // P–Z 另外表示"标准状态位为 1 / 北纬 / 经度加 100 / 西经"，A–K 表示"自定义状态位为 1"
        var digits: [Int] = []
        var isHigh: [Bool] = []
        var isCustom: [Bool] = []
        for (index, character) in destination.enumerated() {
            switch character {
            case ascii("0")...ascii("9"):
                digits.append(Int(character - ascii("0")))
                isHigh.append(false)
                isCustom.append(false)
            case ascii("A")...ascii("J"):
                // 自定义状态位只能出现在前三个字符
                guard index < 3 else { return nil }
                digits.append(Int(character - ascii("A")))
                isHigh.append(false)
                isCustom.append(true)
            case ascii("K"):
                guard index < 3 else { return nil }
                digits.append(0)
                isHigh.append(false)
                isCustom.append(true)
            case ascii("L"):
                digits.append(0)
                isHigh.append(false)
                isCustom.append(false)
            case ascii("P")...ascii("Y"):
                digits.append(Int(character - ascii("P")))
                isHigh.append(true)
                isCustom.append(false)
            case ascii("Z"):
                digits.append(0)
                isHigh.append(true)
                isCustom.append(false)
            default:
                return nil
            }
        }

        var latitude = Double(digits[0] * 10 + digits[1])
            + (Double(digits[2] * 10 + digits[3]) + Double(digits[4] * 10 + digits[5]) / 100) / 60
        guard latitude <= 90 else { return nil }
        if !isHigh[3] { latitude = -latitude }

        // 经度：度、分、百分之一分，各加了 28
        var degrees = Int(info[1]) - 28
        if isHigh[4] { degrees += 100 }
        if degrees >= 180 && degrees <= 189 {
            degrees -= 80
        } else if degrees >= 190 && degrees <= 199 {
            degrees -= 190
        }
        var minutes = Int(info[2]) - 28
        if minutes >= 60 { minutes -= 60 }
        let hundredths = Int(info[3]) - 28
        var longitude = Double(degrees) + (Double(minutes) + Double(hundredths) / 100) / 60
        guard longitude <= 180 else { return nil }
        if isHigh[5] { longitude = -longitude }

        // 速度（节）和航向（度）
        let speedByte = Int(info[4]) - 28
        let middleByte = Int(info[5]) - 28
        let courseByte = Int(info[6]) - 28
        var knots = speedByte * 10 + middleByte / 10
        if knots >= 800 { knots -= 800 }
        var courseValue = (middleByte % 10) * 100 + courseByte
        if courseValue >= 400 { courseValue -= 400 }

        var decoded = Decoded(latitude: latitude, longitude: longitude,
                              symbol: symbolName(table: info[8], code: info[7]))
        decoded.speedKmh = Double(knots) * 1.852
        if knots > 0, courseValue >= 0, courseValue <= 360 {
            decoded.course = courseValue % 360
        }
        decoded.status = micEStatus(isHigh: Array(isHigh[0..<3]), isCustom: Array(isCustom[0..<3]))

        // 符号后面：可选的机型前缀，可选的"3 个 91 进制字符加 }"的高度，注释，可选的机型后缀
        var tail = Array(info[9...])
        decoded.device = micEDevice(&tail)
        if tail.count >= 4, tail[3] == ascii("}"), tail[0..<3].allSatisfy({ $0 >= 33 && $0 <= 124 }) {
            let value = tail[0..<3].reduce(0) { $0 * 91 + Int($1) - 33 }
            // 以海平面下 10000 米为零点
            decoded.altitudeMeters = value - 10_000
            tail.removeFirst(4)
        }
        let comment = decodeText(tail)
        decoded.comment = comment.isEmpty ? nil : comment
        return decoded
    }

    private static func micEStatus(isHigh: [Bool], isCustom: [Bool]) -> String? {
        let bits = (0..<3).reduce(0) { $0 << 1 | (isHigh[$1] || isCustom[$1] ? 1 : 0) }
        if isCustom.contains(true) {
            // 标准位和自定义位混用是无效的
            guard !isHigh.contains(true) else { return nil }
            return String(format: localized("自定义 %ld"), 7 - bits)
        }
        switch bits {
        case 7: return localized("休息")
        case 6: return localized("在途")
        case 5: return localized("执勤")
        case 4: return localized("返回")
        case 3: return localized("任务中")
        case 2: return localized("特殊")
        case 1: return localized("优先")
        default: return localized("紧急")
        }
    }

    /// 认出机型标记并把它从注释里去掉。
    private static func micEDevice(_ tail: inout [UInt8]) -> String? {
        guard let first = tail.first else { return nil }
        switch first {
        case ascii(">"):
            // 建伍手持台，结尾的 = 或 ^ 区分新型号
            tail.removeFirst()
            if tail.last == ascii("=") {
                tail.removeLast()
                return "Kenwood TH-D72"
            }
            if tail.last == ascii("^") {
                tail.removeLast()
                return "Kenwood TH-D74"
            }
            return "Kenwood TH-D7"
        case ascii("]"):
            tail.removeFirst()
            if tail.last == ascii("=") {
                tail.removeLast()
                return "Kenwood TM-D710"
            }
            return "Kenwood TM-D700"
        case ascii("`"), ascii("'"):
            // 新式标记：结尾两个字符是厂家和型号
            tail.removeFirst()
            guard tail.count >= 2 else { return nil }
            let suffix = String(decoding: tail.suffix(2), as: UTF8.self)
            let models: [String: String] = [
                "_ ": "Yaesu VX-8", "_\"": "Yaesu FTM-350", "_#": "Yaesu VX-8G", "_$": "Yaesu FT1D",
                "_%": "Yaesu FTM-400D", "_)": "Yaesu FTM-100D", "_(": "Yaesu FT2D", "_0": "Yaesu FT3D",
                "_3": "Yaesu FT5D", "_1": "Yaesu FTM-300D", "_5": "Yaesu FTM-500D",
            ]
            if let model = models[suffix] {
                tail.removeLast(2)
                return model
            }
            if suffix.hasPrefix("_") {
                tail.removeLast(2)
                return "Yaesu"
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: 符号

    /// 常见台站图标的含义。只收了主符号表（/）里常用的，其他返回 nil。
    private static func symbolName(table: UInt8, code: UInt8) -> String? {
        guard table == ascii("/") else { return nil }
        let names: [Character: String] = [
            "[": "人", ">": "汽车", "-": "住宅", "b": "自行车", "<": "摩托车", "k": "卡车", "u": "大货车",
            "v": "面包车", "j": "吉普车", "U": "巴士", "R": "房车", "=": "火车", "Y": "帆船", "s": "船",
            "'": "小型飞机", "^": "大型飞机", "X": "直升机", "O": "气球", "#": "数字中继", "r": "中继台",
            "_": "气象站", ";": "露营地", "y": "带八木天线的住宅", "$": "电话", "&": "网关",
        ]
        return names[Character(UnicodeScalar(code))].map { localized($0) }
    }
}

// MARK: 自检

/// 合成一段已知内容的 APRS 信号送进解码器，确认整条解码链是通的。
/// 列表空着的时候，可以靠它区分"没人发"和"解码器坏了"。
nonisolated enum APRSSelfTest {
    static let passed: Bool = run()

    private static func address(_ call: String, ssid: UInt8, last: Bool) -> [UInt8] {
        var bytes = Array(call.utf8).map { $0 << 1 }
        while bytes.count < 6 {
            bytes.append(0x20 << 1)
        }
        bytes.append(0x60 | ssid << 1 | (last ? 1 : 0))
        return bytes
    }

    private static func run() -> Bool {
        // 羽田机场附近的一个位置报文
        let info = "!3533.20N/13946.80E>zlpRTL self test"
        var frame = address("APRS", ssid: 0, last: false)
        frame += address("JA1ZLP", ssid: 9, last: false)
        frame += address("WIDE1", ssid: 1, last: true)
        frame += [0x03, 0xF0]
        frame += Array(info.utf8)
        let checksum = AFSKDecoder.checksum(frame)
        let sent = frame + [UInt8(checksum & 0xFF), UInt8(checksum >> 8)]

        // 成帧：前后加标志，数据每 5 个 1 后插一个 0
        var bits: [Bool] = []
        let flag: [Bool] = [false, true, true, true, true, true, true, false]
        for _ in 0..<30 {
            bits += flag
        }
        var ones = 0
        for byte in sent {
            for shift in 0..<8 {
                let bit = (byte >> UInt8(shift)) & 1 == 1
                bits.append(bit)
                ones = bit ? ones + 1 : 0
                if ones == 5 {
                    bits.append(false)
                    ones = 0
                }
            }
        }
        bits += flag
        bits += flag

        // 调制：NRZI（0 翻转音调），相位连续
        var samples = [Float](repeating: 0, count: 2000)
        var phase = 0.0
        var isMark = true
        for bit in bits {
            if !bit { isMark.toggle() }
            let frequency = isMark ? 1200.0 : 2200.0
            for _ in 0..<40 {
                phase += 2 * .pi * frequency / AFSKDecoder.sampleRate
                samples.append(Float(0.3 * sin(phase)))
            }
        }
        samples += [Float](repeating: 0, count: 2000)

        var received: [[UInt8]] = []
        let decoder = AFSKDecoder { received.append($0) }
        decoder.process(samples)

        guard received.count == 1, received[0] == frame,
              let packet = APRSPacket(frame: received[0]),
              packet.source == "JA1ZLP-9", packet.destination == "APRS", packet.path == ["WIDE1-1"],
              let latitude = packet.latitude, let longitude = packet.longitude,
              abs(latitude - 35.5533) < 0.001, abs(longitude - 139.78) < 0.001 else {
            print("APRS 自检失败：收到 \(received.count) 帧")
            return false
        }
        print("APRS 自检通过")
        return true
    }
}
