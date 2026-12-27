//
//  APRSPacketList.swift
//  zlpRTL
//
//  收到的 APRS 报文列表，最新的在最上面。
//

import SwiftUI

struct APRSPacketList: View {
    let receiver: Receiver

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(String(format: localized("已收到 %ld 条"), receiver.packets.count))
                    .font(.headline)
                Spacer()
                Button("清空") { receiver.clearPackets() }
                    .disabled(receiver.packets.isEmpty)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            Divider()

            if receiver.packets.isEmpty {
                ContentUnavailableView(
                    "还没有收到报文",
                    systemImage: "antenna.radiowaves.left.and.right",
                    description: Text(localized(receiver.isConnected
                        ? "APRS 是断续发送的，可能要等几分钟"
                        : "连接设备后开始接收"))
                )
            } else {
                List(receiver.packets) { packet in
                    APRSPacketRow(packet: packet)
                }
            }

            Divider()
            HStack {
                // 合成信号自检的结果：列表空着时用来判断解码器本身有没有问题
                Label(
                    localized(APRSSelfTest.passed ? "解码器自检通过" : "解码器自检失败"),
                    systemImage: APRSSelfTest.passed ? "checkmark.circle" : "xmark.octagon"
                )
                .foregroundStyle(APRSSelfTest.passed ? Color.secondary : Color.red)
                Spacer()
            }
            .font(.caption)
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
    }
}

private struct APRSPacketRow: View {
    let packet: APRSPacket

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(packet.source)
                    .font(.headline)
                    .monospaced()
                Text(packet.kind)
                    .font(.caption)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.2), in: Capsule())
                Spacer()
                Text(packet.time, format: .dateTime.hour().minute().second())
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Text(route)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let latitude = packet.latitude, let longitude = packet.longitude {
                Label(coordinate(latitude, longitude), systemImage: "mappin")
                    .font(.caption)
                    .monospacedDigit()
            }

            // 翻译出来的内容：是什么、多快、朝哪、多高、状态、机型
            if !facts.isEmpty {
                Text(facts.joined(separator: " · "))
                    .font(.caption)
            }

            // 有翻译好的文字就显示它，原文放在鼠标悬停提示里；没有就直接显示原文
            if let comment = packet.comment {
                Text(comment)
                    .font(.callout)
                    .lineLimit(4)
                    .textSelection(.enabled)
            } else if !isTranslated {
                Text(packet.text)
                    .font(.callout)
                    .monospaced()
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
        .help(String(format: localized("原文：%@"), packet.text))
    }

    /// 这条报文有没有翻译出任何内容。
    private var isTranslated: Bool {
        packet.latitude != nil || !facts.isEmpty
    }

    private var facts: [String] {
        var items: [String] = []
        if let symbol = packet.symbol {
            items.append(symbol)
        }
        if let speed = packet.speedKmh {
            items.append(speed < 1 ? localized("静止") : String(format: "%.0f km/h", speed))
        }
        if let course = packet.course, (packet.speedKmh ?? 0) >= 1 {
            items.append(String(format: localized("航向 %d°"), course))
        }
        if let altitude = packet.altitudeMeters {
            items.append(String(format: localized("海拔 %ld m"), altitude))
        }
        if let status = packet.status {
            items.append(String(format: localized("状态：%@"), status))
        }
        if let device = packet.device {
            items.append(device)
        }
        return items
    }

    /// 目的地址和中继路径。
    private var route: String {
        packet.path.isEmpty
            ? "→ \(packet.destination)"
            : String(format: localized("→ %@ 经 %@"), packet.destination, packet.path.joined(separator: ", "))
    }

    private func coordinate(_ latitude: Double, _ longitude: Double) -> String {
        String(format: "%.4f°%@  %.4f°%@",
               abs(latitude), latitude >= 0 ? "N" : "S",
               abs(longitude), longitude >= 0 ? "E" : "W")
    }
}
