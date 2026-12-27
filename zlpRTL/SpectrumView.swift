//
//  SpectrumView.swift
//  zlpRTL
//
//  实时频谱。红线是正在收听的频率，点击任意位置调到该频率。
//

import SwiftUI

struct SpectrumView: View {
    let receiver: Receiver

    private let minDB: Float = -100
    private let maxDB: Float = 0

    var body: some View {
        // 在 body 里读取，数据更新时视图才会重绘
        let spectrum = receiver.spectrum
        let marker = markerFraction
        VStack(spacing: 4) {
            GeometryReader { geometry in
                Canvas { context, size in
                    drawGrid(in: &context, size: size, marker: marker)
                    drawSpectrum(spectrum, in: &context, size: size)
                }
                .background(.black)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    guard receiver.isConnected, geometry.size.width > 0 else { return }
                    let fraction = location.x / geometry.size.width - 0.5
                    receiver.tuneSnapped(to: receiver.centerHz + fraction * spanHz)
                }
                .overlay(alignment: .center) {
                    if spectrum.isEmpty {
                        Text(localized(receiver.isConnected ? "等待数据…" : "未连接"))
                            .foregroundStyle(.gray)
                    }
                }
            }

            HStack {
                Text(label(receiver.centerHz - spanHz / 2))
                Spacer()
                Text(label(receiver.centerHz))
                Spacer()
                Text(label(receiver.centerHz + spanHz / 2))
            }
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }

    private var spanHz: Double { Double(receiver.sampleRate) }

    /// 收听频率在频谱宽度上的位置（0…1）。
    private var markerFraction: Double {
        0.5 + (Double(receiver.tunedHz) - receiver.centerHz) / spanHz
    }

    private func label(_ hz: Double) -> String {
        String(format: "%.3f MHz", hz / 1e6)
    }

    private func drawGrid(in context: inout GraphicsContext, size: CGSize, marker: Double) {
        var grid = Path()
        // 每 20 dB 一条横线
        for step in 1..<5 {
            let y = size.height * CGFloat(step) / 5
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: size.width, y: y))
        }
        context.stroke(grid, with: .color(.white.opacity(0.15)), lineWidth: 0.5)

        var line = Path()
        let x = size.width * CGFloat(marker)
        line.move(to: CGPoint(x: x, y: 0))
        line.addLine(to: CGPoint(x: x, y: size.height))
        context.stroke(line, with: .color(.red.opacity(0.7)), lineWidth: 1)
    }

    private func drawSpectrum(_ spectrum: [Float], in context: inout GraphicsContext, size: CGSize) {
        guard spectrum.count > 1 else { return }

        var path = Path()
        let xStep = size.width / CGFloat(spectrum.count - 1)
        for (index, value) in spectrum.enumerated() {
            let normalized = CGFloat((min(max(value, minDB), maxDB) - minDB) / (maxDB - minDB))
            let point = CGPoint(x: CGFloat(index) * xStep, y: size.height * (1 - normalized))
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        context.stroke(path, with: .color(.green), lineWidth: 1)
    }
}
