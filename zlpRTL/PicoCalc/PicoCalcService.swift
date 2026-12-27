//
//  PicoCalcService.swift
//  zlpRTL
//
//  PicoCalc 功能在主线程上的部分：记住开关和自己的位置，每 2 秒从 Receiver 取数据排成一屏交给服务器，
//  处理 PicoCalc 发来的按键，并在 ADS-B 时自动向 adsbdb 查每架飞机的资料。
//
//  自己的位置只存在这台 Mac 的 UserDefaults 里，不写进源码。
//

import Foundation
import Observation

@Observable
final class PicoCalcService {
    private static let enabledKey = "picoCalcEnabled"
    private static let latitudeKey = "picoCalcLatitude"
    private static let longitudeKey = "picoCalcLongitude"
    /// 每隔这么久发一屏。客户端 15 秒收不到数据就会断开重连，所以没有新内容也要发
    private static let interval: TimeInterval = 2
    /// 同一架飞机查 adsbdb 失败后，隔这么久才再查
    private static let lookupRetry: TimeInterval = 120

    private(set) var isEnabled: Bool
    private(set) var status: PicoCalcServer.Status = .stopped
    private(set) var clientCount = 0
    /// 这台 Mac 当前的局域网 IPv4 地址，用来填进 radio.py
    private(set) var addresses: [String] = []
    /// 自己的位置，界面上输入的原样文字
    private(set) var latitudeText: String
    private(set) var longitudeText: String

    private let receiver: Receiver
    private let directory: AircraftDirectory
    private var server: PicoCalcServer?
    private var timer: Timer?
    /// 向系统声明"正在干活"，窗口被挡住或最小化时不被 App Nap 降频
    private var activity: NSObjectProtocol?
    private var isRunning = false
    /// ADS-B 画面的页码：0 是列表，1 起是详情页
    private var page = 0
    private var isLookingUp = false
    /// 每架飞机上次查 adsbdb 的时间，键是 ICAO 地址加航班号
    private var lookupAttempts: [String: Date] = [:]

    /// 这里不能有副作用：SwiftUI 可能多次创建又丢弃。真正开始在 appear() 里。
    init(receiver: Receiver, directory: AircraftDirectory) {
        self.receiver = receiver
        self.directory = directory
        let defaults = UserDefaults.standard
        isEnabled = defaults.bool(forKey: PicoCalcService.enabledKey)
        latitudeText = defaults.string(forKey: PicoCalcService.latitudeKey) ?? ""
        longitudeText = defaults.string(forKey: PicoCalcService.longitudeKey) ?? ""
    }

    // MARK: 界面用

    var statusText: String {
        switch status {
        case .stopped: return localized("已关闭")
        case .opening: return localized("正在打开端口…")
        case .listening:
            return clientCount == 0 ? localized("等待连接") : String(format: localized("已连接 %ld 台"), clientCount)
        case .portUnavailable:
            return String(format: localized("端口 %ld 打不开（可能被别的程序占用），正在自动重试"), Int(PicoCalcServer.port))
        }
    }

    /// 自己的位置。两项都填了而且在合理范围内才算数。
    var home: Coordinate? {
        guard let latitude = PicoCalcService.parse(latitudeText), abs(latitude) <= 90,
              let longitude = PicoCalcService.parse(longitudeText), abs(longitude) <= 180 else { return nil }
        return Coordinate(latitude: latitude, longitude: longitude)
    }

    /// 位置填了但用不了时的提示
    var locationProblem: String? {
        let isEmpty = latitudeText.trimmingCharacters(in: .whitespaces).isEmpty
            && longitudeText.trimmingCharacters(in: .whitespaces).isEmpty
        guard !isEmpty, home == nil else { return nil }
        return localized("两项都要填：纬度 -90 到 90，经度 -180 到 180，用小数表示")
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: PicoCalcService.enabledKey)
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func setLatitude(_ text: String) {
        latitudeText = text
        UserDefaults.standard.set(text, forKey: PicoCalcService.latitudeKey)
        send()
    }

    func setLongitude(_ text: String) {
        longitudeText = text
        UserDefaults.standard.set(text, forKey: PicoCalcService.longitudeKey)
        send()
    }

    func refreshAddresses() {
        let found = PicoCalcService.localAddresses()
        if found != addresses {
            addresses = found
        }
    }

    // MARK: 窗口和种类的变化

    /// 窗口出现时调用：上次开着的话接着开。
    func appear() {
        refreshAddresses()
        if isEnabled {
            start()
        }
    }

    /// 窗口关闭时调用：释放端口，断开客户端。开关的选择不变。
    func disappear() {
        stop()
    }

    /// 在 Mac 上切换了接收种类。
    func bandChanged() {
        if receiver.band != .adsb {
            page = 0
        }
        send()
    }

    // MARK: 启停

    private func start() {
        guard !isRunning else { return }
        isRunning = true
        if server == nil {
            server = PicoCalcServer { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handle(event)
                }
            }
        }
        server?.start()
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "向 PicoCalc 发送画面")

        // 加进 common 模式，拖动滑块或打开菜单时也照常发送
        let timer = Timer(timeInterval: PicoCalcService.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        guard isRunning else { return }
        isRunning = false
        timer?.invalidate()
        timer = nil
        server?.stop()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        activity = nil
        status = .stopped
        clientCount = 0
    }

    private func handle(_ event: PicoCalcServer.Event) {
        // 关掉之后才到的事件不管
        guard isRunning else { return }
        switch event {
        case .status(let status):
            self.status = status
        case .clients(let count):
            clientCount = count
        case .connected:
            send()
        case .key(let key):
            if key == UInt8(ascii: "a") {
                if receiver.band == .adsb {
                    // 已经在 ADS-B 了，再按就翻页：列表 → 详情各页 → 列表
                    page += 1
                } else {
                    page = 0
                    receiver.selectBand(.adsb)
                }
            } else {
                page = 0
                receiver.selectBand(.aprs)
            }
            // 切换后马上发新画面，不等下一个 2 秒
            send()
        }
    }

    private func tick() {
        send()
        refreshAddresses()
        lookUpNextAircraft()
    }

    // MARK: 排版和发送

    private func send() {
        guard isRunning, let server else { return }
        let input = PicoCalcScreen.Input(
            now: Date(),
            band: receiver.band,
            tunedHz: receiver.tunedHz,
            isConnected: receiver.isConnected,
            fault: receiver.fault,
            aircraft: receiver.aircraft,
            messageRate: receiver.adsbMessageRate,
            packets: receiver.band == .aprs ? receiver.packets : [],
            home: home,
            info: receiver.band == .adsb ? aircraftInfo() : [:],
            page: page
        )
        let result = PicoCalcScreen.render(input)
        // 请求的页不存在（飞机变少了，或翻过了最后一页）时排版会回到列表
        page = result.page
        server.broadcast(plain: result.data, graphic: result.graphicData)
    }

    /// 把 adsbdb 已经查到的资料整理成排版用的文字。
    private func aircraftInfo() -> [UInt32: PicoCalcScreen.AircraftInfo] {
        var result: [UInt32: PicoCalcScreen.AircraftInfo] = [:]
        for plane in receiver.aircraft {
            var info = PicoCalcScreen.AircraftInfo()
            var hasContent = false
            if case .found(let record) = directory.records[plane.id] {
                info.registration = PicoCalcService.clean(record.registration)
                info.typeCode = PicoCalcService.clean(record.icaoType)
                info.typeName = PicoCalcService.clean(
                    [record.manufacturer, record.type].compactMap { $0 }.joined(separator: " "))
                info.owner = PicoCalcService.clean(record.owner)
                info.country = PicoCalcService.clean(record.ownerCountry)
                hasContent = true
            }
            if let callsign = plane.callsign, case .found(let route) = directory.routes[callsign] {
                info.airline = PicoCalcService.clean(route.airline?.name)
                info.origin = PicoCalcService.airportText(route.origin)
                info.destination = PicoCalcService.airportText(route.destination)
                hasContent = true
            }
            if hasContent {
                result[plane.id] = info
            }
        }
        return result
    }

    /// 三字代码加城市，例如 "HND Tokyo"。
    private static func airportText(_ airport: RouteAirport?) -> String? {
        guard let airport else { return nil }
        return clean([airport.iataCode ?? airport.icaoCode, airport.municipality]
            .compactMap { $0 }.joined(separator: " "))
    }

    /// 换成 PicoCalc 能显示的字符；空的当作没有。
    private static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let cleaned = PicoCalcScreen.sanitize(text).trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : cleaned
    }

    // MARK: 自动查 adsbdb

    /// 每次只查一架，查完才查下一架，免得一下子发出一大批请求。
    private func lookUpNextAircraft() {
        guard !isLookingUp, receiver.band == .adsb else { return }
        let now = Date()
        if lookupAttempts.count > 2000 {
            lookupAttempts = [:]
        }
        for plane in receiver.aircraft where directory.needsLoad(icao: plane.id, callsign: plane.callsign) {
            let key = "\(plane.icaoHex)-\(plane.callsign ?? "")"
            if let last = lookupAttempts[key], now.timeIntervalSince(last) < PicoCalcService.lookupRetry {
                continue
            }
            lookupAttempts[key] = now
            isLookingUp = true
            let icao = plane.id
            let callsign = plane.callsign
            Task {
                await directory.load(icao: icao, callsign: callsign)
                isLookingUp = false
            }
            return
        }
    }

    // MARK: 小工具

    private static func parse(_ text: String) -> Double? {
        Double(text.trimmingCharacters(in: .whitespaces))
    }

    /// 这台 Mac 上已启用的网卡的 IPv4 地址，不含回环地址和自动分配的 169.254 地址。
    nonisolated private static func localAddresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }

        var result: [String] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
            let flags = Int32(bitPattern: interface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            if !text.hasPrefix("169.254."), !result.contains(text) {
                result.append(text)
            }
        }
        return result
    }
}
