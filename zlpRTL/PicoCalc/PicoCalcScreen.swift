//
//  PicoCalcScreen.swift
//  zlpRTL
//
//  把接收到的内容排成 PicoCalc 的一屏文字：38 行，每行最多 52 个字符，只用可显示的 ASCII。
//  这里只做排版，不碰网络和界面，全部是纯函数。
//
//  ADS-B 有两种画面：列表（一架一行）和详情（一架几行，带 adsbdb 查到的资料）。
//  列表下面有空地方时画一张方位图，上北下南左西右东。设置了自己的位置就以自己为正中，
//  没设置就以所有飞机的中心点为正中。
//
//  方位图有两种画法。客户端连上后发过字节 g 的，说明它会画图：文字后面跟一个 0x1E，再跟一串画图指令，
//  由客户端在 320×320 的屏幕上画同心圆、放射线和彩色圆点。没发过 g 的（比如 nc）只收纯文字，方位图用字符拼。
//  画图指令每行一条，坐标是像素，颜色是 VT100 的 16 色编号：
//      C x y r 颜色 填充(0/1)     圆
//      D x y r 颜色               虚线圆
//      L x0 y0 x1 y1 颜色         直线
//      M x0 y0 x1 y1 颜色         虚线
//      T x y 颜色 文字            6×8 像素的文字，x y 是左上角
//  PicoCalc 上已经在 ADS-B 时再按 a，就在"列表 → 详情第 1 页 → 第 2 页 … → 列表"之间轮换。
//

import Foundation

nonisolated enum PicoCalcScreen {
    static let columns = 52
    static let rows = 38
    /// 每屏末尾的结束字节
    static let terminator: UInt8 = 0x04
    /// 文字和画图指令之间的分隔字节
    static let graphicsSeparator: UInt8 = 0x1E
    /// PicoCalc 屏幕的边长（像素）和一行文字的高度
    private static let screenPixels = 320
    private static let rowPixels = 8
    /// 正文占第 4～37 行
    private static let bodyRows = rows - 4
    private static let defaultHint = "[a]ADS-B [p]APRS [q]quit"

    /// 从 adsbdb 查到的资料，已经整理成可以直接显示的文字。
    nonisolated struct AircraftInfo: Sendable {
        var registration: String?
        /// ICAO 机型代码，例如 B788
        var typeCode: String?
        /// 厂商和型号
        var typeName: String?
        var owner: String?
        var country: String?
        var airline: String?
        /// 出发机场：三字代码加城市
        var origin: String?
        var destination: String?
    }

    /// 排一屏需要的全部数据，由主线程从 Receiver 里取好。
    nonisolated struct Input: Sendable {
        var now: Date
        var band: Band
        var tunedHz: UInt32
        var isConnected: Bool
        var fault: ReceiverFault?
        var aircraft: [Aircraft]
        var messageRate: Double
        /// 最新的在最前
        var packets: [APRSPacket]
        /// 自己的位置，没设置时为 nil
        var home: Coordinate?
        var info: [UInt32: AircraftInfo]
        /// ADS-B 的页码：0 是列表，1 起是详情页
        var page: Int
    }

    /// - Returns: 纯文字客户端和会画图的客户端各自要收的字节（都含结束字节），
    ///   以及实际显示的页码（请求的页不存在时回到 0）
    static func render(_ input: Input) -> (data: Data, graphicData: Data, page: Int) {
        var title: String
        var status: String
        var body: [String]
        // 会画图的客户端：正文里不要字符拼的方位图，改发画图指令
        var graphicBody: [String]?
        var commands: [String] = []
        var hint = defaultHint
        var page = 0

        switch input.band {
        case .adsb:
            let planes = ordered(input)
            let pages = detailPages(planes, input: input)
            title = "ADS-B  \(planes.count) aircraft"
            status = String(format: "receiving 1090 MHz  %.0f msg/s", input.messageRate)
            if input.page >= 1, input.page <= pages.count {
                page = input.page
                title += "  page \(page)/\(pages.count)"
                body = pages[page - 1]
                hint = "[a]next [p]APRS [q]quit"
            } else {
                body = listRows(planes, input: input)
                if let radar = makeRadar(planes, home: input.home) {
                    // 标题、状态、空行占 3 行，列表下面再空 1 行
                    commands = radarCommands(radar, firstRow: 3 + body.count + 1)
                    if !commands.isEmpty {
                        graphicBody = body
                    }
                    body += radarRows(radar, available: bodyRows - body.count)
                }
                if !pages.isEmpty {
                    hint = "[a]detail [p]APRS [q]quit"
                }
            }

        case .aprs:
            title = "APRS  \(input.packets.count) " + (input.packets.count == 1 ? "packet" : "packets")
            status = String(format: "receiving %.3f MHz", Double(input.tunedHz) / 1e6)
            body = packetRows(input)

        case .broadcast, .amateur, .airband:
            title = "MAC IS LISTENING TO AUDIO"
            status = String(format: "listening %.3f MHz", Double(input.tunedHz) / 1e6)
            body = ["Press [a] for ADS-B or [p] for APRS."]
        }

        if let problem = faultStatus(input) {
            status = problem
        }

        /// 拼成正好 38 行的一屏文字。
        func screen(_ body: [String]) -> Data {
            var lines = [left(title, columns - 9) + " " + clock(input.now), status, ""]
            lines += body.prefix(bodyRows)
            while lines.count < rows - 1 {
                lines.append("")
            }
            lines.append(hint)
            // 最后统一过一遍：只留 ASCII，截到 52 列，去掉行尾空格
            let text = lines
                .map { trimmed(String(sanitize($0).prefix(columns))) }
                .joined(separator: "\n")
            return Data(text.utf8)
        }

        var data = screen(body)
        data.append(terminator)
        var graphicData = data
        if let graphicBody {
            graphicData = screen(graphicBody)
            graphicData.append(graphicsSeparator)
            graphicData.append(contentsOf: commands.joined(separator: "\n").utf8)
            graphicData.append(terminator)
        }
        return (data, graphicData, page)
    }

    /// 出问题时的状态行。app 里的错误信息是中文，PicoCalc 显示不了，所以这里另写英文。
    private static func faultStatus(_ input: Input) -> String? {
        if input.fault == .connectFailed {
            return "CONNECT FAILED - see the Mac"
        }
        if !input.isConnected {
            return "NOT CONNECTED - click Connect on the Mac"
        }
        switch input.fault {
        case .noData: return "NO DATA - is the RTL-SDR unplugged?"
        case .other: return "ERROR - see the Mac"
        case .connectFailed, nil: return nil
        }
    }

    // MARK: ADS-B

    /// 一架飞机加上它相对自己位置的距离和方位。
    nonisolated private struct Plane {
        var aircraft: Aircraft
        /// 四舍五入到整公里；没有设置自己的位置或飞机没有位置时为 nil
        var km: Int?
        var direction = ""
    }

    /// 近的在前，没有位置的排在最后；相同时按名字排。没有设置自己的位置时全部按名字排。
    private static func ordered(_ input: Input) -> [Plane] {
        let planes = input.aircraft.map { aircraft -> Plane in
            guard let home = input.home, let position = aircraft.position else {
                return Plane(aircraft: aircraft)
            }
            return Plane(aircraft: aircraft, km: Int(distanceKm(home, position).rounded()),
                         direction: compassName(bearing(from: home, to: position)))
        }
        return planes.sorted { first, second in
            switch (first.km, second.km) {
            case let (a?, b?) where a != b: return a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return first.aircraft.name < second.aircraft.name
            }
        }
    }

    /// 列表画面：表头加每架一行。前 7 列和约定的一致，后面多出升降率和应答机编码两列。
    private static func listRows(_ planes: [Plane], input: Input) -> [String] {
        let hasHome = input.home != nil
        var header = [left("FLIGHT", 8), right("ALT", 5), right("KT", 3), right("TRK", 3)]
        if hasHome {
            header += [right("KM", 5), left("DIR", 3)]
        } else {
            header += [right("LAT", 8), right("LON", 8)]
        }
        header += [right("AGE", 3), right("VS", 5)]
        if hasHome {
            // 显示经纬度时一行只剩 2 列，放不下应答机编码
            header.append(left("SQK", 4))
        }

        var rows = [header.joined(separator: " ")]
        for plane in planes.prefix(bodyRows - 1) {
            let aircraft = plane.aircraft
            var cells = [
                left(aircraft.name, 8),
                right(number(aircraft.altitudeFeet), 5),
                right(number(aircraft.speedKnots.map { Int($0.rounded()) }), 3),
                right(number(aircraft.track.map { Int($0.rounded()) % 360 }), 3),
            ]
            if hasHome {
                cells += [right(number(plane.km), 5), left(plane.direction, 3)]
            } else {
                cells += [
                    right(aircraft.position.map { coordinateText($0.latitude) } ?? "-", 8),
                    right(aircraft.position.map { coordinateText($0.longitude) } ?? "-", 8),
                ]
            }
            cells += [right("\(age(aircraft, input.now))", 3), right(signed(aircraft.verticalRate), 5)]
            if hasHome {
                cells.append(left(aircraft.squawk ?? "", 4))
            }
            rows.append(cells.joined(separator: " "))
        }
        return rows
    }

    // MARK: 方位图

    /// 方位图上的一架飞机：相对中心点的方位角（度）和离中心的比例（0～1）。
    nonisolated private struct RadarTarget {
        var name: String
        var angle: Double
        var fraction: Double
        /// 圆点的颜色（VT100 的 16 色编号）
        var color: Int
    }

    /// 方位图要画的内容，和画法无关。
    nonisolated private struct Radar {
        /// 最外圈代表的公里数
        var range: Double
        var targets: [RadarTarget]
        /// 自己的位置；没设置或者在图外时为 nil
        var home: (angle: Double, fraction: Double)?
    }

    /// 圆点用的颜色：黄、绿、青、品红、红、白、浅灰、暗黄、暗品红、暗绿。同一架飞机始终用同一种
    private static let targetColors = [11, 10, 14, 13, 9, 15, 7, 3, 5, 2]
    private static let gridColor = 6
    private static let scaleColor = 8
    private static let labelColor = 15

    /// 算出方位图。设置了自己的位置时以自己为正中。
    /// 没设置时以所有飞机的中心点为正中：一架飞机时它就在正中，两架时两架连线的中点在正中，
    /// 更多时取它们所占范围的中心。
    /// 没有带位置的飞机时返回 nil。
    private static func makeRadar(_ planes: [Plane], home: Coordinate?) -> Radar? {
        var located: [(aircraft: Aircraft, position: Coordinate)] = []
        for plane in planes {
            if let position = plane.aircraft.position {
                located.append((plane.aircraft, position))
            }
        }
        guard !located.isEmpty else { return nil }

        // 中心点：有自己的位置就用它，否则取最南最北、最西最东的正中间
        let latitudes = located.map { $0.position.latitude }
        let longitudes = located.map { $0.position.longitude }
        let center = home ?? Coordinate(
            latitude: ((latitudes.min() ?? 0) + (latitudes.max() ?? 0)) / 2,
            longitude: ((longitudes.min() ?? 0) + (longitudes.max() ?? 0)) / 2
        )
        // 量程取比离中心最远的飞机大一点的整数
        let farthest = located.map { distanceKm(center, $0.position) }.max() ?? 0
        let range = [5.0, 10, 20, 50, 100, 150, 200, 300, 400, 500].first { $0 >= farthest } ?? farthest

        var result = Radar(range: range, targets: [])
        for entry in located {
            result.targets.append(RadarTarget(
                name: String(sanitize(entry.aircraft.name).prefix(8)),
                angle: bearing(from: center, to: entry.position),
                fraction: min(1, distanceKm(center, entry.position) / range),
                color: targetColors[Int(entry.aircraft.id % UInt32(targetColors.count))]
            ))
        }
        if let home, distanceKm(center, home) <= range {
            result.home = (bearing(from: center, to: home), distanceKm(center, home) / range)
        }
        return result
    }

    /// 字符拼的方位图：一圈点是量程，每架飞机画一个 *，旁边写航班号；自己的位置用 +。
    /// 字符高比宽大（约 4:3），所以横向多用一些列，圆才是圆的。
    /// - Parameter available: 列表下面还剩几行。不够画就返回空
    private static func radarRows(_ radar: Radar, available: Int) -> [String] {
        // 上面空一行，再一行说明，图本身至少 9 行、最多 27 行，行数取奇数好让正中落在一行上
        var height = min(available - 2, 27)
        if height % 2 == 0 {
            height -= 1
        }
        guard height >= 9 else { return [] }

        // 图用满整行的宽度，圆在正中，两边留给航班号
        let width = columns
        let radiusRows = (height - 3) / 2
        let radiusColumns = Int((Double(radiusRows) * 4 / 3).rounded())
        let centerRow = radiusRows + 1
        let centerColumn = width / 2
        var grid = [[Character]](repeating: [Character](repeating: " ", count: width), count: height)
        /// 已经被记号或航班号占用的格子，后画的航班号要避开
        var taken = Set<Int>()

        /// 方位角和离中心的比例对应哪个格子。
        func cell(angle: Double, fraction: Double) -> (row: Int, column: Int)? {
            let radians = angle * .pi / 180
            let row = centerRow - Int((cos(radians) * fraction * Double(radiusRows)).rounded())
            let column = centerColumn + Int((sin(radians) * fraction * Double(radiusColumns)).rounded())
            guard row >= 0, row < height, column >= 0, column < width else { return nil }
            return (row, column)
        }

        for step in 0..<72 {
            if let spot = cell(angle: Double(step) * 5, fraction: 1) {
                grid[spot.row][spot.column] = "."
            }
        }
        grid[0][centerColumn] = "N"
        grid[height - 1][centerColumn] = "S"
        grid[centerRow][centerColumn - radiusColumns - 2] = "W"
        grid[centerRow][centerColumn + radiusColumns + 2] = "E"

        var caption = String(format: "ring = %.0f km   * = aircraft", radar.range)
        if let home = radar.home, let spot = cell(angle: home.angle, fraction: home.fraction) {
            grid[spot.row][spot.column] = "+"
            taken.insert(spot.row * width + spot.column)
            caption += "   + = me"
        }

        // 先把所有记号画上，再写航班号，这样航班号不会盖住别的飞机
        var spots: [(row: Int, column: Int)?] = []
        for target in radar.targets {
            let spot = cell(angle: target.angle, fraction: target.fraction)
            spots.append(spot)
            if let spot {
                grid[spot.row][spot.column] = "*"
                taken.insert(spot.row * width + spot.column)
            }
        }
        // 航班号写在记号右边；右边放不下或被占了就写左边；两边都不行还是写右边，能写几个字写几个字
        for (target, spot) in zip(radar.targets, spots) {
            guard let spot else { continue }
            let name = Array(target.name)
            func isFree(_ start: Int) -> Bool {
                start >= 0 && start + name.count <= width
                    && (start..<(start + name.count)).allSatisfy { !taken.contains(spot.row * width + $0) }
            }
            let right = spot.column + 1
            let left = spot.column - name.count
            let start = isFree(right) || !isFree(left) ? right : left
            for (offset, character) in name.enumerated() {
                let column = start + offset
                guard column >= 0, column < width, !taken.contains(spot.row * width + column) else { continue }
                grid[spot.row][column] = character
                taken.insert(spot.row * width + column)
            }
        }

        let indent = String(repeating: " ", count: max(0, centerColumn - radiusColumns - 2))
        return ["", indent + caption] + grid.map { String($0) }
    }

    /// 给会画图的客户端的指令：同心圆、八条放射线、每圈的公里数、彩色圆点和航班号。
    /// - Parameter firstRow: 图可以从第几行文字（从 0 数）开始用。地方不够画就返回空
    private static func radarCommands(_ radar: Radar, firstRow: Int) -> [String] {
        let top = firstRow * rowPixels
        // 最后一行是按键提示，图画到它上面为止
        let bottom = (rows - 1) * rowPixels - 2
        // 圆的上下各留 12 像素写 N 和 S
        let radius = min((bottom - top) / 2 - 12, 140)
        guard radius >= 40 else { return [] }
        let centerX = screenPixels / 2
        let centerY = top + 12 + radius

        func point(angle: Double, fraction: Double) -> (x: Int, y: Int) {
            let radians = angle * .pi / 180
            return (centerX + Int((sin(radians) * fraction * Double(radius)).rounded()),
                    centerY - Int((cos(radians) * fraction * Double(radius)).rounded()))
        }

        var commands: [String] = []

        // 同心圆：圈数按量程取，让每圈都是整数公里；图小的时候少画几圈
        let ringCounts: [Double: Int] = [5: 5, 10: 5, 20: 4, 50: 5, 100: 5, 150: 3, 200: 4, 300: 3, 400: 4, 500: 5]
        let rings = max(1, min(ringCounts[radar.range] ?? 4, radius / 18))
        for ring in 1...rings {
            let ringRadius = radius * ring / rings
            commands.append("D \(centerX) \(centerY) \(ringRadius) \(gridColor)")
        }
        // 八个方向的放射线
        for angle in [0.0, 45, 90, 135] {
            let from = point(angle: angle, fraction: 1)
            let to = point(angle: angle + 180, fraction: 1)
            commands.append("M \(from.x) \(from.y) \(to.x) \(to.y) \(gridColor)")
        }
        // 每圈的公里数写在正北那条线的右边，最外圈带单位
        for ring in 1...rings {
            let ringRadius = radius * ring / rings
            var text = String(format: "%.0f", radar.range * Double(ring) / Double(rings))
            if ring == rings {
                text += "km"
            }
            commands.append("T \(centerX + 3) \(centerY - ringRadius + 2) \(scaleColor) \(text)")
        }
        commands.append("T \(centerX - 3) \(centerY - radius - 10) \(labelColor) N")
        commands.append("T \(centerX - 3) \(centerY + radius + 3) \(labelColor) S")
        commands.append("T \(centerX - radius - 9) \(centerY - 4) \(labelColor) W")
        commands.append("T \(centerX + radius + 4) \(centerY - 4) \(labelColor) E")

        /// 已经被圆点或航班号占用的矩形，后写的航班号要避开
        var taken: [(x0: Int, y0: Int, x1: Int, y1: Int)] = []

        // 自己的位置画一个白色十字
        if let home = radar.home {
            let spot = point(angle: home.angle, fraction: home.fraction)
            commands.append("L \(spot.x - 4) \(spot.y) \(spot.x + 4) \(spot.y) \(labelColor)")
            commands.append("L \(spot.x) \(spot.y - 4) \(spot.x) \(spot.y + 4) \(labelColor)")
            taken.append((spot.x - 5, spot.y - 5, spot.x + 5, spot.y + 5))
        }

        // 先画所有圆点，再写航班号，这样航班号不会盖住别的飞机
        let spots = radar.targets.map { point(angle: $0.angle, fraction: $0.fraction) }
        for (target, spot) in zip(radar.targets, spots) {
            commands.append("C \(spot.x) \(spot.y) 3 \(target.color) 1")
            taken.append((spot.x - 4, spot.y - 4, spot.x + 4, spot.y + 4))
        }
        for (target, spot) in zip(radar.targets, spots) {
            let width = target.name.count * 6
            // 依次试右、左、上、下，取第一个不出界也不和别的重叠的位置
            let candidates = [
                (spot.x + 6, spot.y - 4),
                (spot.x - 6 - width, spot.y - 4),
                (spot.x - width / 2, spot.y - 13),
                (spot.x - width / 2, spot.y + 6),
            ]
            func isFree(_ x: Int, _ y: Int) -> Bool {
                guard x >= 0, x + width <= screenPixels, y >= top, y + 8 <= bottom else { return false }
                return !taken.contains { x < $0.x1 && x + width > $0.x0 && y < $0.y1 && y + 8 > $0.y0 }
            }
            // 都不行就还是写在右边，超出屏幕时往左收
            let place = candidates.first { isFree($0.0, $0.1) }
                ?? (max(0, min(spot.x + 6, screenPixels - width)), spot.y - 4)
            commands.append("T \(place.0) \(place.1) \(target.color) \(target.name)")
            taken.append((place.0, place.1, place.0 + width, place.1 + 8))
        }
        return commands
    }

    /// 详情画面：每架飞机一块（2～5 行），按页装满，一架飞机不会被拆到两页。
    private static func detailPages(_ planes: [Plane], input: Input) -> [[String]] {
        var pages: [[String]] = []
        for plane in planes {
            let block = detailBlock(plane, input: input)
            if let last = pages.last, last.count + block.count <= bodyRows {
                pages[pages.count - 1] = last + block
            } else {
                pages.append(block)
            }
        }
        return pages
    }

    /// 一架飞机的详情。第 1 行顶格，其余缩进 2 格，这样一眼能看出每架从哪里开始。
    private static func detailBlock(_ plane: Plane, input: Input) -> [String] {
        let aircraft = plane.aircraft
        let info = input.info[aircraft.id]

        // 第 1 行：航班号、ICAO 地址、注册号、机型代码、类别、应答机编码、距离方位、秒数
        var lines = [[
            left(aircraft.name, 8),
            aircraft.icaoHex,
            left(info?.registration ?? "-", 7),
            left(info?.typeCode ?? "-", 4),
            left(aircraft.category ?? "-", 2),
            left(aircraft.squawk ?? "-", 4),
            right(plane.km.map { "\($0)km" } ?? "-", 6),
            left(plane.direction, 2),
            right("\(age(aircraft, input.now))s", 4),
        ].joined(separator: " ")]

        // 第 2 行：高度、速度、航迹、升降率、经纬度，没有的不写
        var flight: [String] = []
        if let altitude = aircraft.altitudeFeet {
            flight.append("\(altitude)ft")
        }
        if let speed = aircraft.speedKnots {
            flight.append("\(Int(speed.rounded()))kt")
        }
        if let track = aircraft.track {
            flight.append(String(format: "%03ddeg", Int(track.rounded()) % 360))
        }
        if let rate = aircraft.verticalRate {
            flight.append(signed(rate) + "fpm")
        }
        if let position = aircraft.position {
            flight.append(coordinateText(position.latitude))
            flight.append(coordinateText(position.longitude))
        }
        if !flight.isEmpty {
            lines.append("  " + flight.joined(separator: " "))
        }

        if let emergency = aircraft.emergency, let name = ADSBMessage.emergencyName(emergency) {
            lines.append("  EMERGENCY: " + name)
        }

        // 以下来自 adsbdb：航线和航空公司一行，机型全名和所有者一行
        var route = [info?.origin, info?.destination].compactMap { $0 }.joined(separator: " > ")
        if let airline = info?.airline {
            route += route.isEmpty ? airline : "  " + airline
        }
        if !route.isEmpty {
            lines.append("  " + route)
        }
        let record = [info?.typeName, info?.owner, info?.country].compactMap { $0 }.joined(separator: " / ")
        if !record.isEmpty {
            lines.append("  " + record)
        }
        return lines
    }

    // MARK: APRS

    /// 新的在前。每条一行抬头加最多 3 行文字；一条放不下就整条不显示。
    private static func packetRows(_ input: Input) -> [String] {
        var rows: [String] = []
        for packet in input.packets {
            var place = ""
            if let latitude = packet.latitude, let longitude = packet.longitude {
                let position = Coordinate(latitude: latitude, longitude: longitude)
                if let home = input.home {
                    place = String(format: "%.1fkm ", distanceKm(home, position))
                        + compassName(bearing(from: home, to: position))
                } else {
                    place = String(format: "%.4f %.4f", latitude, longitude)
                }
            }
            var block = [clock(packet.time) + " " + left(sanitize(packet.source), 9) + " " + place]

            // 优先用人写的那部分文字；没有，而且也没有位置，才用报文原文
            var text = packet.comment ?? ""
            if text.isEmpty, packet.latitude == nil {
                text = packet.text
            }
            block += wrapped(sanitize(text).trimmingCharacters(in: .whitespaces), width: columns - 2, limit: 3)
                .map { "  " + $0 }

            guard rows.count + block.count <= bodyRows else { break }
            rows += block
        }
        return rows
    }

    /// 按固定宽度硬切成几行，最多 limit 行，多出的丢掉。
    private static func wrapped(_ text: String, width: Int, limit: Int) -> [String] {
        var lines: [String] = []
        var rest = Substring(text)
        while !rest.isEmpty, lines.count < limit {
            lines.append(String(rest.prefix(width)))
            rest = rest.dropFirst(width)
        }
        return lines
    }

    // MARK: 距离和方位

    /// 两点间的大圆距离。
    static func distanceKm(_ a: Coordinate, _ b: Coordinate) -> Double {
        let radians = Double.pi / 180
        let latitudeA = a.latitude * radians
        let latitudeB = b.latitude * radians
        let deltaLatitude = latitudeB - latitudeA
        let deltaLongitude = (b.longitude - a.longitude) * radians
        let h = sin(deltaLatitude / 2) * sin(deltaLatitude / 2)
            + cos(latitudeA) * cos(latitudeB) * sin(deltaLongitude / 2) * sin(deltaLongitude / 2)
        return 2 * 6371.0 * asin(min(1, h.squareRoot()))
    }

    /// 从 from 看 to 的方位角：正北为 0，顺时针，0～360 度。
    static func bearing(from: Coordinate, to: Coordinate) -> Double {
        let radians = Double.pi / 180
        let latitudeA = from.latitude * radians
        let latitudeB = to.latitude * radians
        let deltaLongitude = (to.longitude - from.longitude) * radians
        let y = sin(deltaLongitude) * cos(latitudeB)
        let x = cos(latitudeA) * sin(latitudeB) - sin(latitudeA) * cos(latitudeB) * cos(deltaLongitude)
        var bearing = atan2(y, x) / radians
        if bearing < 0 { bearing += 360 }
        return bearing
    }

    /// 方位角换成八个方位之一。
    static func compassName(_ bearing: Double) -> String {
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return names[Int((bearing + 22.5) / 45) % 8]
    }

    // MARK: 文字处理

    /// 只留可显示的 ASCII：带声调的拉丁字母先去掉声调，控制字符删掉，其余非 ASCII 字符每个换成一个问号。
    static func sanitize(_ text: String) -> String {
        var result = ""
        for character in text.folding(options: .diacriticInsensitive, locale: nil) {
            if let ascii = character.asciiValue {
                if ascii >= 0x20, ascii <= 0x7E {
                    result.append(character)
                }
                continue
            }
            let isInvisible = character.unicodeScalars.allSatisfy {
                $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
            }
            if !isInvisible {
                result.append("?")
            }
        }
        return result
    }

    /// 靠左，补空格或截断到正好 width 个字符。
    private static func left(_ text: String, _ width: Int) -> String {
        let cut = String(text.prefix(width))
        return cut + String(repeating: " ", count: width - cut.count)
    }

    /// 靠右，补空格或截断到正好 width 个字符。
    private static func right(_ text: String, _ width: Int) -> String {
        let cut = String(text.prefix(width))
        return String(repeating: " ", count: width - cut.count) + cut
    }

    private static func trimmed(_ line: String) -> String {
        var line = line
        while line.last == " " {
            line.removeLast()
        }
        return line
    }

    /// 没有的数值显示成 -
    private static func number(_ value: Int?) -> String {
        value.map { "\($0)" } ?? "-"
    }

    /// 带正负号的数，用于升降率
    private static func signed(_ value: Int?) -> String {
        guard let value else { return "-" }
        return value > 0 ? "+\(value)" : "\(value)"
    }

    /// 经纬度保留 4 位小数；超过 8 个字符（西经 100 度以西）时改成 3 位
    private static func coordinateText(_ value: Double) -> String {
        let text = String(format: "%.4f", value)
        return text.count <= 8 ? text : String(format: "%.3f", value)
    }

    /// 距最后一条报文的秒数
    private static func age(_ aircraft: Aircraft, _ now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(aircraft.lastSeen)))
    }

    /// 本地时间 HH:MM:SS
    private static func clock(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}
