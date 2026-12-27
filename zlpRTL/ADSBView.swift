//
//  ADSBView.swift
//  zlpRTL
//
//  ADS-B 界面：左边是 Apple 地图上的飞机和航迹，右边是飞机列表。
//

import MapKit
import SwiftUI

struct ADSBView: View {
    let receiver: Receiver
    /// adsbdb 的查询结果。由外面传进来，和 PicoCalc 共用，切换种类后也不用重查
    let directory: AircraftDirectory

    /// 默认以羽田机场为中心，南北大约 180 km
    private static let defaultRegion = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 35.5494, longitude: 139.7798),
        span: MKCoordinateSpan(latitudeDelta: 1.6, longitudeDelta: 1.6)
    )

    @State private var camera: MapCameraPosition = .region(ADSBView.defaultRegion)
    @State private var selectedID: UInt32?

    var body: some View {
        let aircraft = receiver.aircraft
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                mapView(aircraft)
                Divider()
                gainBar
                Divider()
                statusBar(aircraft)
            }

            Divider()
            VStack(spacing: 0) {
                AircraftList(aircraft: aircraft, selectedID: selectedID) { plane in
                    selectedID = plane.id
                    if let position = plane.position {
                        // 点列表时把地图移到这架飞机上
                        camera = .region(MKCoordinateRegion(
                            center: CLLocationCoordinate2D(latitude: position.latitude, longitude: position.longitude),
                            span: MKCoordinateSpan(latitudeDelta: 0.6, longitudeDelta: 0.6)
                        ))
                    }
                }

                // 点了某架飞机后，下面显示从 adsbdb 查到的详情
                if let plane = aircraft.first(where: { $0.id == selectedID }) {
                    Divider()
                    AircraftDetail(plane: plane, directory: directory) {
                        selectedID = nil
                    }
                }
            }
            .frame(width: 340)
        }
    }

    // MARK: 地图

    private func mapView(_ aircraft: [Aircraft]) -> some View {
        Map(position: $camera) {
            ForEach(aircraft) { plane in
                if let position = plane.position {
                    let isSelected = plane.id == selectedID
                    if plane.trail.count > 1 {
                        MapPolyline(coordinates: plane.trail.map {
                            CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                        })
                        .stroke(isSelected ? Color.orange : Color.blue.opacity(0.45),
                                lineWidth: isSelected ? 3 : 1.5)
                    }
                    Annotation(
                        mapLabel(plane),
                        coordinate: CLLocationCoordinate2D(latitude: position.latitude, longitude: position.longitude),
                        anchor: .center
                    ) {
                        // "airplane" 图标机头朝右（东），所以要先减 90 度
                        Image(systemName: "airplane")
                            .font(.system(size: isSelected ? 22 : 17, weight: .bold))
                            .foregroundStyle(isSelected ? Color.orange : Color.blue)
                            .shadow(color: .white, radius: 1.5)
                            .rotationEffect(.degrees((plane.track ?? 90) - 90))
                            .contentShape(Rectangle())
                            .onTapGesture { selectedID = plane.id }
                    }
                }
            }
        }
        .mapStyle(.standard(elevation: .flat))
        .mapControls {
            // 右下角的放大缩小按钮，外加比例尺和指北针
            MapZoomStepper()
            MapScaleView()
            MapCompass()
        }
        .overlay(alignment: .top) {
            if !receiver.isConnected {
                Text("未连接")
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .padding(8)
            }
        }
    }

    /// 地图上飞机旁边的文字：名字加高度。
    private func mapLabel(_ plane: Aircraft) -> String {
        guard let altitude = plane.altitudeFeet else { return plane.name }
        return "\(plane.name) \(altitude) ft"
    }

    // MARK: 增益和状态

    private var gainBar: some View {
        HStack(spacing: 12) {
            Toggle("自动增益", isOn: Binding(
                get: { receiver.isAutoGain },
                set: { receiver.setAutoGain($0) }
            ))
            .toggleStyle(.checkbox)

            if !receiver.isAutoGain, receiver.supportedGains.count > 1 {
                Slider(
                    value: Binding(
                        get: { Double(receiver.gainIndex) },
                        set: { receiver.setGainIndex(Int($0.rounded())) }
                    ),
                    in: 0...Double(receiver.supportedGains.count - 1),
                    step: 1
                )
                Text(String(format: "%.1f dB", receiver.gainDB))
                    .monospacedDigit()
                    .frame(width: 70, alignment: .trailing)
            } else {
                Spacer()
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func statusBar(_ aircraft: [Aircraft]) -> some View {
        HStack(spacing: 12) {
            if let message = receiver.errorMessage {
                Text(message)
                    .foregroundStyle(.red)
            } else if receiver.isConnected {
                Text(String(format: localized("报文 %.0f 条/秒"), receiver.adsbMessageRate))
                Text(String(format: localized("飞机 %ld 架，其中 %ld 架有位置"),
                            aircraft.count, aircraft.filter { $0.position != nil }.count))
                Text(String(format: "%.3f MS/s", receiver.measuredSampleRate / 1e6))
                Text(receiver.levelDBFS.map { String(format: localized("输入 %.1f dBFS"), $0) } ?? "")
            } else {
                Text("未连接")
            }
            Spacer()
            // 用标准报文和合成信号做的自检：没有飞机时用来判断解码器本身有没有问题
            Label(
                localized(ADSBSelfTest.passed ? "解码器自检通过" : "解码器自检失败"),
                systemImage: ADSBSelfTest.passed ? "checkmark.circle" : "xmark.octagon"
            )
            .foregroundStyle(ADSBSelfTest.passed ? Color.secondary : Color.red)
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal)
        .padding(.vertical, 6)
    }
}

/// 飞机列表：有位置的排在前面。
private struct AircraftList: View {
    let aircraft: [Aircraft]
    let selectedID: UInt32?
    let onSelect: (Aircraft) -> Void

    private var sorted: [Aircraft] {
        aircraft.filter { $0.position != nil } + aircraft.filter { $0.position == nil }
    }

    var body: some View {
        if aircraft.isEmpty {
            ContentUnavailableView(
                "还没有收到飞机",
                systemImage: "airplane",
                description: Text("天线要能看到天空，放在窗边或室外")
            )
        } else {
            List(sorted) { plane in
                Button {
                    onSelect(plane)
                } label: {
                    AircraftRow(plane: plane)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowBackground(plane.id == selectedID ? Color.accentColor.opacity(0.25) : Color.clear)
            }
        }
    }
}

private struct AircraftRow: View {
    let plane: Aircraft

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(plane.name)
                    .font(.headline)
                    .monospaced()
                if plane.callsign != nil {
                    Text(plane.icaoHex)
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if plane.position == nil {
                    Text("无位置")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                Text(plane.altitudeFeet.map { "\($0) ft" } ?? "— ft")
                Text(plane.speedKnots.map { String(format: "%.0f kt", $0) } ?? "— kt")
                Text(plane.track.map { String(format: "%03.0f°", $0) } ?? "—°")
                if let rate = plane.verticalRate, abs(rate) >= 128 {
                    Image(systemName: rate > 0 ? "arrow.up.right" : "arrow.down.right")
                }
                Spacer()
                // 距离最后一条报文过了多久
                Text(plane.lastSeen, style: .relative)
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .monospacedDigit()
        }
        .padding(.vertical, 2)
    }
}

/// 选中飞机的详情：登记资料、照片和航线，来自 adsbdb。
private struct AircraftDetail: View {
    let plane: Aircraft
    let directory: AircraftDirectory
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(plane.name)
                    .font(.headline)
                    .monospaced()
                Text(plane.icaoHex)
                    .font(.caption)
                    .monospaced()
                    .foregroundStyle(.secondary)
                Spacer()
                Button("关闭", systemImage: "xmark.circle.fill", action: onClose)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }

            row("应答机", plane.squawk)
            row("类别", plane.category)
            if let emergency = plane.emergency, let name = ADSBMessage.emergencyName(emergency) {
                row("紧急状态", name)
                    .foregroundStyle(.red)
            }

            recordSection
            routeSection

            Text("资料来自 adsbdb.com")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // 换了一架飞机，或者这架飞机的航班号刚收到时，重新查
        .task(id: "\(plane.id)-\(plane.callsign ?? "")") {
            await directory.load(icao: plane.id, callsign: plane.callsign)
        }
    }

    // MARK: 飞机资料

    @ViewBuilder
    private var recordSection: some View {
        switch directory.records[plane.id] {
        case nil, .loading:
            note("正在查询飞机资料…")
        case .missing:
            note("数据库里没有这架飞机")
        case .failed(let message):
            note("飞机资料查询失败：\(message)")
        case .found(let record):
            if let address = record.thumbnailURL ?? record.photoURL, let url = URL(string: address) {
                AsyncImage(url: url) { image in
                    image
                        .resizable()
                        .scaledToFill()
                } placeholder: {
                    Color.secondary.opacity(0.15)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            row("注册号", record.registration)
            row("机型", typeDescription(record))
            row("所有者", record.owner)
            row("注册国", record.ownerCountry)
        }
    }

    /// 厂商、型号，括号里是 ICAO 机型代码。
    private func typeDescription(_ record: AircraftRecord) -> String? {
        let name = [record.manufacturer, record.type].compactMap { $0 }.joined(separator: " ")
        guard !name.isEmpty else { return record.icaoType }
        return record.icaoType.map { "\(name) (\($0))" } ?? name
    }

    // MARK: 航线

    @ViewBuilder
    private var routeSection: some View {
        if let callsign = plane.callsign {
            switch directory.routes[callsign] {
            case nil, .loading:
                note("正在查询航线…")
            case .missing:
                note("数据库里没有 \(callsign) 的航线")
            case .failed(let message):
                note("航线查询失败：\(message)")
            case .found(let route):
                Divider()
                row("航空公司", route.airline?.name)
                row("航班", route.callsignIATA)
                row("出发", airportDescription(route.origin))
                row("到达", airportDescription(route.destination))
                // 航线是按航班号登记的固定资料，不是这一班的实时信息
                note("航线按航班号查得，可能和当天实际不符")
            }
        } else {
            note("还没收到航班号，暂时查不了航线")
        }
    }

    /// 三字代码加城市和机场名，例如"HND 东京 · Tokyo Haneda International Airport"。
    private func airportDescription(_ airport: RouteAirport?) -> String? {
        guard let airport else { return nil }
        let code = airport.iataCode ?? airport.icaoCode
        let parts = [code, airport.municipality].compactMap { $0 }.joined(separator: " ")
        guard let name = airport.name else { return parts.isEmpty ? nil : parts }
        return parts.isEmpty ? name : "\(parts) · \(name)"
    }

    // MARK: 小部件

    @ViewBuilder
    private func row(_ title: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .leading)
                Text(value)
                    .textSelection(.enabled)
            }
            .font(.callout)
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
