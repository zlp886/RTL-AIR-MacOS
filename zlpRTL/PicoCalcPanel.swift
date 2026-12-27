//
//  PicoCalcPanel.swift
//  zlpRTL
//
//  工具栏上 PicoCalc 按钮点开的面板：开关、连接状态、要填进 radio.py 的地址，以及自己的位置。
//

import SwiftUI

struct PicoCalcPanel: View {
    let service: PicoCalcService

    var body: some View {
        Form {
            Section {
                Toggle("允许 PicoCalc 连接", isOn: Binding(
                    get: { service.isEnabled },
                    set: { service.setEnabled($0) }
                ))
                LabeledContent("状态") {
                    Text(service.statusText)
                        .foregroundStyle(service.status == .portUnavailable ? Color.red : Color.secondary)
                        .multilineTextAlignment(.trailing)
                }
            } footer: {
                Text("没有加密和登录，局域网里的任何设备都能连上并切换接收种类，只在自己信任的网络里打开。")
            }

            Section("填进 radio.py") {
                LabeledContent("HOST") {
                    if service.addresses.isEmpty {
                        Text("没有找到局域网地址")
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .trailing, spacing: 2) {
                            ForEach(service.addresses, id: \.self) { address in
                                Text(address)
                                    .monospaced()
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
                LabeledContent("端口") {
                    Text(String(PicoCalcServer.port))
                        .monospaced()
                        .textSelection(.enabled)
                }
            }

            Section {
                TextField("纬度", text: Binding(
                    get: { service.latitudeText },
                    set: { service.setLatitude($0) }
                ), prompt: Text("北纬为正"))
                TextField("经度", text: Binding(
                    get: { service.longitudeText },
                    set: { service.setLongitude($0) }
                ), prompt: Text("东经为正"))
            } header: {
                Text("我的位置（可以不填）")
            } footer: {
                if let problem = service.locationProblem {
                    Text(problem)
                        .foregroundStyle(.red)
                } else {
                    Text("用来算距离和方位，只存在这台 Mac 上。不填时显示经纬度。")
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 360, height: 440)
        .onAppear { service.refreshAddresses() }
    }
}
