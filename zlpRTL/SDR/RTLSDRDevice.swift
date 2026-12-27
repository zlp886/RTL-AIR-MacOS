//
//  RTLSDRDevice.swift
//  zlpRTL
//
//  librtlsdr 的 Swift 薄封装：枚举、打开、调谐、读取 IQ 数据。
//  这个类不绑定主线程，采样回调在专用读取线程上执行。
//

import Foundation

nonisolated struct RTLSDRDeviceInfo: Identifiable, Hashable, Sendable {
    let index: UInt32
    let name: String
    let manufacturer: String
    let product: String
    let serial: String

    var id: UInt32 { index }

    var displayName: String {
        let label = product.isEmpty ? name : product
        return serial.isEmpty ? label : "\(label) (SN \(serial))"
    }
}

nonisolated struct RTLSDRError: LocalizedError, Sendable {
    let operation: String
    let code: Int32

    var errorDescription: String? {
        String(format: localized("%@失败（错误码 %ld）"), localized(operation), Int(code))
    }
}

/// 交给读取线程的两个裸指针。它们在 stop() 等到线程退出之前一直有效，所以跨线程传递是安全的。
nonisolated private struct ReaderArguments: @unchecked Sendable {
    let handle: OpaquePointer
    let context: UnsafeMutableRawPointer
}

nonisolated final class RTLSDRDevice: @unchecked Sendable {
    /// 采样回调。buffer 是交错的无符号 8 位 I/Q（I0 Q0 I1 Q1 …），只在回调期间有效。
    typealias SampleHandler = @Sendable (UnsafeBufferPointer<UInt8>) -> Void

    private let handle: OpaquePointer
    private let lock = NSLock()
    private var handler: SampleHandler?
    private var readerDone: DispatchSemaphore?

    // MARK: 枚举

    static func enumerate() -> [RTLSDRDeviceInfo] {
        let count = rtlsdr_get_device_count()
        return (0..<count).map { index in
            var manufacturer = [CChar](repeating: 0, count: 256)
            var product = [CChar](repeating: 0, count: 256)
            var serial = [CChar](repeating: 0, count: 256)
            _ = rtlsdr_get_device_usb_strings(index, &manufacturer, &product, &serial)
            let name = rtlsdr_get_device_name(index).map { String(cString: $0) } ?? ""
            return RTLSDRDeviceInfo(
                index: index,
                name: name,
                manufacturer: String(cString: manufacturer),
                product: String(cString: product),
                serial: String(cString: serial)
            )
        }
    }

    // MARK: 打开 / 关闭

    init(index: UInt32) throws {
        var dev: OpaquePointer?
        let result = rtlsdr_open(&dev, index)
        guard result == 0, let dev else {
            throw RTLSDRError(operation: "打开设备", code: result)
        }
        handle = dev
    }

    deinit {
        stop()
        rtlsdr_close(handle)
    }

    // MARK: 设备信息

    var tunerName: String {
        switch rtlsdr_get_tuner_type(handle) {
        case RTLSDR_TUNER_E4000: return "E4000"
        case RTLSDR_TUNER_FC0012: return "FC0012"
        case RTLSDR_TUNER_FC0013: return "FC0013"
        case RTLSDR_TUNER_FC2580: return "FC2580"
        case RTLSDR_TUNER_R820T: return "R820T"
        case RTLSDR_TUNER_R828D: return "R828D"
        default: return localized("未知")
        }
    }

    /// 调谐器支持的增益档位，单位 0.1 dB。
    var supportedGains: [Int32] {
        let count = rtlsdr_get_tuner_gains(handle, nil)
        guard count > 0 else { return [] }
        var gains = [Int32](repeating: 0, count: Int(count))
        let written = rtlsdr_get_tuner_gains(handle, &gains)
        return Array(gains.prefix(Int(max(written, 0))))
    }

    var centerFrequency: UInt32 { rtlsdr_get_center_freq(handle) }
    var sampleRate: UInt32 { rtlsdr_get_sample_rate(handle) }

    // MARK: 参数设置

    func setCenterFrequency(_ hz: UInt32) throws {
        try check(rtlsdr_set_center_freq(handle, hz), "设置频率")
    }

    func setSampleRate(_ hz: UInt32) throws {
        try check(rtlsdr_set_sample_rate(handle, hz), "设置采样率")
    }

    func setAutomaticGain() throws {
        try check(rtlsdr_set_tuner_gain_mode(handle, 0), "切换自动增益")
    }

    /// 手动增益，单位 0.1 dB，取值应来自 `supportedGains`。
    func setManualGain(_ tenthsOfDb: Int32) throws {
        try check(rtlsdr_set_tuner_gain_mode(handle, 1), "切换手动增益")
        try check(rtlsdr_set_tuner_gain(handle, tenthsOfDb), "设置增益")
    }

    func setFrequencyCorrection(ppm: Int32) throws {
        let result = rtlsdr_set_freq_correction(handle, ppm)
        // 值未变化时 librtlsdr 返回 -2，不算错误
        if result != 0 && result != -2 {
            throw RTLSDRError(operation: "设置频偏校正", code: result)
        }
    }

    // MARK: 采样流

    var isStreaming: Bool {
        lock.lock()
        defer { lock.unlock() }
        return readerDone != nil
    }

    func start(handler: @escaping SampleHandler) throws {
        lock.lock()
        guard readerDone == nil else {
            lock.unlock()
            return
        }
        let done = DispatchSemaphore(value: 0)
        readerDone = done
        self.handler = handler
        lock.unlock()

        let resetResult = rtlsdr_reset_buffer(handle)
        if resetResult != 0 {
            lock.lock()
            readerDone = nil
            self.handler = nil
            lock.unlock()
            throw RTLSDRError(operation: "重置缓冲区", code: resetResult)
        }

        let arguments = ReaderArguments(
            handle: handle,
            context: Unmanaged.passUnretained(self).toOpaque()
        )
        let thread = Thread {
            // 阻塞直到 rtlsdr_cancel_async 被调用或设备被拔出
            _ = rtlsdr_read_async(arguments.handle, { buffer, length, context in
                guard let buffer, let context else { return }
                let device = Unmanaged<RTLSDRDevice>.fromOpaque(context).takeUnretainedValue()
                device.handler?(UnsafeBufferPointer(start: buffer, count: Int(length)))
            }, arguments.context, 15, 65536)
            done.signal()
        }
        thread.name = "RTLSDR reader"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// 停止采样并等待读取线程退出。可重复调用。
    func stop() {
        lock.lock()
        let done = readerDone
        lock.unlock()
        guard let done else { return }

        // 读取线程可能还没进入运行状态，此时取消会被忽略，所以重试到线程真正退出为止
        repeat {
            rtlsdr_cancel_async(handle)
        } while done.wait(timeout: .now() + .milliseconds(50)) == .timedOut

        lock.lock()
        readerDone = nil
        handler = nil
        lock.unlock()
    }

    private func check(_ result: Int32, _ operation: String) throws {
        if result != 0 {
            throw RTLSDRError(operation: operation, code: result)
        }
    }
}
