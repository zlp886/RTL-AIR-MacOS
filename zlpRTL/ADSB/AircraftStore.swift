//
//  AircraftStore.swift
//  zlpRTL
//
//  ADS-B 的接收端：调用 C 解调器，把报文按 ICAO 地址汇总成飞机表。
//  process / ingest 运行在读取线程上，snapshot 等由主线程调用。
//

import Foundation

nonisolated struct Coordinate: Sendable, Equatable {
    var latitude: Double
    var longitude: Double
}

nonisolated struct Aircraft: Identifiable, Sendable, Equatable {
    /// 24 位 ICAO 地址
    let id: UInt32
    var callsign: String?
    var position: Coordinate?
    var altitudeFeet: Int?
    var speedKnots: Double?
    /// 航迹角，正北为 0，顺时针
    var track: Double?
    /// 升降率，英尺/分
    var verticalRate: Int?
    /// 飞机类别，例如 A3（大型）、A5（重型）、A7（旋翼机）
    var category: String?
    /// 应答机编码，四位八进制数
    var squawk: String?
    /// 紧急状态，0 或 nil 表示正常
    var emergency: Int?
    var lastSeen: Date
    var messageCount = 0
    /// 走过的位置，最旧的在前
    var trail: [Coordinate] = []

    var icaoHex: String { String(format: "%06X", id) }
    /// 有航班号用航班号，没有就用 ICAO 地址
    var name: String { callsign ?? icaoHex }
}

nonisolated final class AircraftStore: @unchecked Sendable {
    /// 这么久没收到报文就从表里删掉
    static let timeout: TimeInterval = 60
    /// 奇偶两帧的间隔超过这么久就不能配对
    private static let pairWindow: TimeInterval = 10
    private static let maxTrail = 300

    private struct PositionFrame {
        var latitude: Int
        var longitude: Int
        var time: Date
    }

    private struct Entry {
        var aircraft: Aircraft
        var even: PositionFrame?
        var odd: PositionFrame?
        var positionTime: Date?
    }

    private let lock = NSLock()
    private var entries: [UInt32: Entry] = [:]
    private var messageCount = 0

    /// - Parameter corrected: 这一帧是否被纠过一位错。纠过的帧可信度低，只用来更新已知的飞机
    func ingest(_ frame: [UInt8], corrected: Bool, now: Date) {
        guard let (icao, message) = ADSBMessage.parse(frame) else { return }

        lock.lock()
        defer { lock.unlock() }

        var entry: Entry
        if let existing = entries[icao] {
            entry = existing
        } else {
            guard !corrected else { return }
            entry = Entry(aircraft: Aircraft(id: icao, lastSeen: now))
        }
        messageCount += 1
        entry.aircraft.lastSeen = now
        entry.aircraft.messageCount += 1

        switch message {
        case .identification(let name, let category):
            entry.aircraft.callsign = name
            if let category {
                entry.aircraft.category = category
            }

        case .status(let squawk, let emergency):
            if let squawk {
                entry.aircraft.squawk = squawk
            }
            entry.aircraft.emergency = emergency

        case .velocity(let speed, let track, let verticalRate):
            entry.aircraft.speedKnots = speed
            entry.aircraft.track = track
            entry.aircraft.verticalRate = verticalRate

        case .position(let altitude, let isOdd, let latitude, let longitude):
            if let altitude {
                entry.aircraft.altitudeFeet = altitude
            }
            let received = PositionFrame(latitude: latitude, longitude: longitude, time: now)
            if isOdd {
                entry.odd = received
            } else {
                entry.even = received
            }
            updatePosition(&entry, latestIsOdd: isOdd, now: now)

        case .other:
            break
        }
        entries[icao] = entry
    }

    private func updatePosition(_ entry: inout Entry, latestIsOdd: Bool, now: Date) {
        guard let even = entry.even, let odd = entry.odd,
              abs(even.time.timeIntervalSince(odd.time)) <= AircraftStore.pairWindow,
              let decoded = ADSBMessage.globalPosition(
                  evenLatitude: even.latitude, evenLongitude: even.longitude,
                  oddLatitude: odd.latitude, oddLongitude: odd.longitude,
                  latestIsOdd: latestIsOdd) else { return }
        let position = Coordinate(latitude: decoded.latitude, longitude: decoded.longitude)

        // 短时间内跳出很远的位置多半是解错了，丢掉并重新配对
        if let previous = entry.aircraft.position, let previousTime = entry.positionTime,
           now.timeIntervalSince(previousTime) < 30,
           AircraftStore.roughDistanceKm(previous, position) > 50 {
            entry.even = nil
            entry.odd = nil
            return
        }

        entry.aircraft.position = position
        entry.positionTime = now
        // 挪动了一点才记进航迹，停着不动时不会越积越多
        if let last = entry.aircraft.trail.last,
           abs(last.latitude - position.latitude) < 0.0005,
           abs(last.longitude - position.longitude) < 0.0005 {
            return
        }
        entry.aircraft.trail.append(position)
        if entry.aircraft.trail.count > AircraftStore.maxTrail {
            entry.aircraft.trail.removeFirst(entry.aircraft.trail.count - AircraftStore.maxTrail)
        }
    }

    /// 两点间的大致距离，只用来判断位置是否离谱。
    private static func roughDistanceKm(_ a: Coordinate, _ b: Coordinate) -> Double {
        let north = (a.latitude - b.latitude) * 111
        let east = (a.longitude - b.longitude) * 111 * cos(a.latitude * .pi / 180)
        return (north * north + east * east).squareRoot()
    }

    /// 当前的飞机表，顺便清掉超时的。只收到过一条报文的先不显示，避免偶然的误码变成幽灵飞机。
    func snapshot(now: Date) -> [Aircraft] {
        lock.lock()
        defer { lock.unlock() }
        entries = entries.filter { now.timeIntervalSince($0.value.aircraft.lastSeen) <= AircraftStore.timeout }
        return entries.values
            .map(\.aircraft)
            .filter { $0.messageCount >= 2 }
            .sorted { $0.id < $1.id }
    }

    /// 取出自上次调用以来收到的报文数并清零。
    func drainMessageCount() -> Int {
        lock.lock()
        defer {
            messageCount = 0
            lock.unlock()
        }
        return messageCount
    }

    func reset() {
        lock.lock()
        entries = [:]
        messageCount = 0
        lock.unlock()
    }
}

/// 把 C 解调器和飞机表接在一起。process 只能在读取线程上调用。
nonisolated final class ADSBReceiver: @unchecked Sendable {
    private static let recordBytes = 16
    private static let frameBytes = 14
    /// 一次回调最多取的帧数。一帧占 120 µs，65536 字节的缓冲里放不下这么多
    private static let maxRecords = 1024

    let store = AircraftStore()
    private let demod: OpaquePointer?
    private var records = [UInt8](repeating: 0, count: ADSBReceiver.maxRecords * ADSBReceiver.recordBytes)

    init() {
        demod = adsb_demod_create()
    }

    deinit {
        adsb_demod_destroy(demod)
    }

    func process(_ buffer: UnsafeBufferPointer<UInt8>) {
        for frame in demodulate(buffer) {
            store.ingest(frame.bytes, corrected: frame.corrected, now: Date())
        }
    }

    /// 从一段 2 MS/s 的 IQ 里解出校验通过的报文。
    func demodulate(_ buffer: UnsafeBufferPointer<UInt8>) -> [(bytes: [UInt8], corrected: Bool)] {
        guard let demod, let base = buffer.baseAddress, buffer.count >= 2 else { return [] }
        let count = records.withUnsafeMutableBufferPointer { pointer in
            adsb_demod_process(demod, base, buffer.count, pointer.baseAddress, ADSBReceiver.maxRecords)
        }
        var frames: [(bytes: [UInt8], corrected: Bool)] = []
        for index in 0..<count {
            let start = index * ADSBReceiver.recordBytes
            frames.append((Array(records[start..<(start + ADSBReceiver.frameBytes)]),
                           records[start + ADSBReceiver.frameBytes] != 0))
        }
        return frames
    }
}

// MARK: 自检

/// 用公开资料里的标准报文（答案已知）检查报文解析，再合成一段 IQ 检查 C 解调器。
/// 地图上没有飞机时，可以靠它区分"收不到"和"解码器坏了"。
nonisolated enum ADSBSelfTest {
    static let passed: Bool = run()

    private static let identification = "8D4840D6202CC371C32CE0576098"
    private static let evenPosition = "8D40621D58C382D690C8AC2863A7"
    private static let oddPosition = "8D40621D58C386435CC412692AD6"
    private static let velocity = "8D485020994409940838175B284F"
    private static let status = "8DA2C1B6E112B600000000760759"

    private static func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex)
        return stride(from: 0, to: digits.count - 1, by: 2).map {
            UInt8(String(digits[$0...($0 + 1)]), radix: 16) ?? 0
        }
    }

    /// 把一帧调制成 2 MS/s 的 8 位 IQ：有脉冲的半位幅度高，没有的在中点。
    private static func modulate(_ frame: [UInt8]) -> [UInt8] {
        var chips: [Bool] = [true, false, true, false, false, false, false, true,
                             false, true, false, false, false, false, false, false]
        for byte in frame {
            for shift in stride(from: 7, through: 0, by: -1) {
                let bit = (byte >> UInt8(shift)) & 1 == 1
                chips += bit ? [true, false] : [false, true]
            }
        }
        var iq: [UInt8] = []
        for chip in chips {
            // 相位取 37°，让 I、Q 两路都有分量
            iq.append(chip ? 176 : 127)
            iq.append(chip ? 164 : 128)
        }
        return iq
    }

    private static func run() -> Bool {
        let failure = check()
        if let failure {
            print("ADS-B 自检失败：\(failure)")
        } else {
            print("ADS-B 自检通过")
        }
        return failure == nil
    }

    /// 返回 nil 表示全部通过，否则返回出错的环节。
    private static func check() -> String? {
        // 1. 报文解析
        guard let (icao, name) = ADSBMessage.parse(bytes(identification)),
              icao == 0x4840D6,
              name == .identification(callsign: "KLM1023", category: nil) else { return "航班号" }

        guard let (_, statusMessage) = ADSBMessage.parse(bytes(status)),
              statusMessage == .status(squawk: "6513", emergency: 0) else { return "应答机编码" }

        guard let (_, velocityMessage) = ADSBMessage.parse(bytes(velocity)),
              case .velocity(let speed, let track, let rate) = velocityMessage,
              abs(speed - 159.20) < 0.01, abs(track - 182.88) < 0.01, rate == -832 else { return "速度" }

        // 2. 飞机表和位置配对
        let store = AircraftStore()
        let now = Date()
        store.ingest(bytes(evenPosition), corrected: false, now: now)
        store.ingest(bytes(oddPosition), corrected: false, now: now)
        // 偶帧较新时的标准答案
        store.ingest(bytes(evenPosition), corrected: false, now: now)
        guard let plane = store.snapshot(now: now).first, plane.id == 0x40621D,
              plane.altitudeFeet == 38000, let position = plane.position,
              abs(position.latitude - 52.2572) < 0.0001,
              abs(position.longitude - 3.91937) < 0.0001 else { return "位置" }

        // 3. C 解调器：四帧之间留空，前后也留空
        let frames = [identification, evenPosition, oddPosition, velocity].map(bytes)
        let gap = [UInt8](repeating: 127, count: 600)
        var iq = gap
        for frame in frames {
            iq += modulate(frame) + gap
        }
        // 再加一帧故意弄错一位的，应该被纠回来
        var damaged = frames[0]
        damaged[6] ^= 0x04
        iq += modulate(damaged) + gap

        let receiver = ADSBReceiver()
        let decoded = iq.withUnsafeBufferPointer { receiver.demodulate($0) }
        guard decoded.count == 5 else { return "解调（解出 \(decoded.count) 帧，应为 5 帧）" }
        for index in 0..<4 {
            guard decoded[index].bytes == frames[index], !decoded[index].corrected else { return "解调内容" }
        }
        guard decoded[4].bytes == frames[0], decoded[4].corrected else { return "单比特纠错" }
        return nil
    }
}
