//
//  ContentView.swift
//  zlpRTL
//

import SwiftUI

struct ContentView: View {
    @State private var receiver: Receiver
    /// adsbdb 的查询结果，ADS-B 界面和 PicoCalc 共用
    @State private var directory: AircraftDirectory
    @State private var picoCalc: PicoCalcService
    @State private var showsPicoCalc = false

    init() {
        let receiver = Receiver()
        let directory = AircraftDirectory()
        _receiver = State(initialValue: receiver)
        _directory = State(initialValue: directory)
        _picoCalc = State(initialValue: PicoCalcService(receiver: receiver, directory: directory))
    }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding<Band?>(
                get: { receiver.band },
                set: { if let band = $0 { receiver.selectBand(band) } }
            )) {
                ForEach(Band.allCases) { band in
                    Label(band.title, systemImage: band.systemImage)
                        .tag(band)
                }
            }
            .navigationSplitViewColumnWidth(min: 140, ideal: 160, max: 220)
        } detail: {
            Group {
                if receiver.band == .adsb {
                    ADSBView(receiver: receiver, directory: directory)
                } else {
                    receiverPane
                }
            }
            .navigationTitle(receiver.band.title)
            .toolbar { deviceToolbar }
        }
        .frame(minWidth: 860, minHeight: 560)
        .onAppear {
            receiver.refreshDevices()
            picoCalc.appear()
        }
        .onDisappear {
            receiver.disconnect()
            picoCalc.disappear()
        }
        // 在 Mac 上切换种类时，PicoCalc 的画面马上跟着变
        .onChange(of: receiver.band) {
            picoCalc.bandChanged()
        }
    }

    /// 收听类种类的界面：频谱、控件，以及右侧的列表。
    private var receiverPane: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                SpectrumView(receiver: receiver)
                    .frame(height: 130)
                    .padding([.horizontal, .top])

                Form {
                    tuningSection
                    gainSection
                    audioSection
                }
                .formStyle(.grouped)

                Divider()
                statusBar
            }

            if receiver.band == .airband {
                Divider()
                AirbandChannelList(receiver: receiver)
                    .frame(width: 250)
            } else if receiver.band == .aprs {
                Divider()
                APRSPacketList(receiver: receiver)
                    .frame(width: 340)
            }
        }
    }

    // MARK: 设备

    @ToolbarContentBuilder
    private var deviceToolbar: some ToolbarContent {
        ToolbarItemGroup {
            if receiver.devices.isEmpty {
                Text("未检测到 RTL-SDR")
                    .foregroundStyle(.secondary)
            } else {
                Picker("设备", selection: $receiver.selectedDeviceIndex) {
                    ForEach(receiver.devices) { device in
                        Text(device.displayName).tag(Optional(device.index))
                    }
                }
                .disabled(receiver.isConnected)
            }

            Button("刷新", systemImage: "arrow.clockwise") {
                receiver.refreshDevices()
            }
            .disabled(receiver.isConnected)

            if receiver.isConnected {
                Button("断开") { receiver.disconnect() }
            } else {
                Button("连接") { receiver.connect() }
                    .disabled(receiver.selectedDeviceIndex == nil)
            }
        }

        ToolbarItem {
            Button("PicoCalc", systemImage: picoCalc.isEnabled ? "display.and.arrow.down" : "display") {
                showsPicoCalc.toggle()
            }
            .help("把 ADS-B 和 APRS 送到 PicoCalc 显示")
            .popover(isPresented: $showsPicoCalc, arrowEdge: .bottom) {
                PicoCalcPanel(service: picoCalc)
            }
        }
    }

    // MARK: 调谐

    private var tuningSection: some View {
        Section(String(format: localized("调谐（%@）"), receiver.band.modeName)) {
            if receiver.band.segments.count > 1 {
                Picker("频段", selection: Binding(
                    get: { receiver.segmentIndex },
                    set: { receiver.selectSegment($0) }
                )) {
                    ForEach(Array(receiver.band.segments.enumerated()), id: \.offset) { index, segment in
                        Text(segment.name).tag(index)
                    }
                }
                .pickerStyle(.segmented)
            }

            LabeledContent("频率") {
                HStack {
                    TextField(
                        "频率",
                        value: Binding(
                            get: { Double(receiver.tunedHz) / 1e6 },
                            set: { receiver.tune(to: $0 * 1e6) }
                        ),
                        format: .number.precision(.fractionLength(3))
                    )
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 110)
                    Text("MHz")
                    Stepper("频率") {
                        receiver.step(by: 1)
                    } onDecrement: {
                        receiver.step(by: -1)
                    }
                    .labelsHidden()
                }
                // 频率固定的频段（APRS）不让改
                .disabled(receiver.segment.lowerHz == receiver.segment.upperHz)
            }
        }
    }

    // MARK: 增益

    private var gainSection: some View {
        Section("增益") {
            Toggle("自动增益", isOn: Binding(
                get: { receiver.isAutoGain },
                set: { receiver.setAutoGain($0) }
            ))

            if !receiver.isAutoGain, receiver.supportedGains.count > 1 {
                LabeledContent("增益") {
                    HStack {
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
                    }
                }
            }
        }
    }

    // MARK: 音频

    private var audioSection: some View {
        Section("音频") {
            Toggle("播放声音", isOn: Binding(
                get: { receiver.isAudioEnabled },
                set: { receiver.setAudioEnabled($0) }
            ))
            LabeledContent("音量") {
                Slider(value: Binding(
                    get: { Double(receiver.volume) },
                    set: { receiver.setVolume(Float($0)) }
                ), in: 0...1)
            }

            if receiver.band.usesSquelch {
                Toggle("静噪", isOn: Binding(
                    get: { receiver.isSquelchEnabled },
                    set: { receiver.setSquelchEnabled($0) }
                ))
                LabeledContent("静噪门限") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(receiver.squelchDB) },
                            set: { receiver.setSquelchDB(Float($0)) }
                        ), in: -90...(-10))
                        Text(String(format: "%.0f dB", receiver.squelchDB))
                            .monospacedDigit()
                            .frame(width: 70, alignment: .trailing)
                    }
                }
                .disabled(!receiver.isSquelchEnabled)
                LabeledContent("信道电平") {
                    Text(receiver.channelLevelDB.map { String(format: "%.0f dB", $0) } ?? "—")
                        .monospacedDigit()
                        .foregroundStyle(isSquelchOpen ? Color.green : Color.secondary)
                }
            }
        }
    }

    /// 信道电平是否高于静噪门限。
    private var isSquelchOpen: Bool {
        guard let level = receiver.channelLevelDB else { return false }
        return level >= receiver.squelchDB
    }

    // MARK: 状态

    private var statusBar: some View {
        HStack(spacing: 12) {
            if let message = receiver.errorMessage {
                Text(message)
                    .foregroundStyle(.red)
            } else if receiver.isConnected {
                Text(receiver.tunerName)
                Text(String(format: "%.3f MS/s", receiver.measuredSampleRate / 1e6))
                Text(receiver.levelDBFS.map { String(format: localized("输入 %.1f dBFS"), $0) } ?? "")
            } else {
                Text("未连接")
            }
            Spacer()
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal)
        .padding(.vertical, 6)
    }
}

/// 航空无线的频率列表，点击后调到该频率。
struct AirbandChannelList: View {
    let receiver: Receiver

    var body: some View {
        List {
            ForEach(AirbandDirectory.airports) { airport in
                Text("\(airport.name) \(airport.code)")
                    .font(.headline)

                ForEach(airport.groups) { group in
                    Section(group.title) {
                        ForEach(group.channels) { channel in
                            Button {
                                receiver.tune(to: Double(channel.frequencyHz))
                            } label: {
                                HStack {
                                    Text(channel.name)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(String(format: "%.3f", Double(channel.frequencyHz) / 1e6))
                                        .monospacedDigit()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(
                                channel.frequencyHz == receiver.tunedHz
                                    ? Color.accentColor.opacity(0.25)
                                    : Color.clear
                            )
                        }
                    }
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
