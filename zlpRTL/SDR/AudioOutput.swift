//
//  AudioOutput.swift
//  zlpRTL
//
//  把解调后的 48 kHz 单声道音频送到系统默认输出设备。
//

import AVFoundation

/// 读取线程写、音频线程读的环形缓冲。
nonisolated final class AudioRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Float]
    private var readIndex = 0
    private var count = 0
    /// 攒够这么多再开始播放，避免刚起步或断流后噼啪作响
    private let prefill: Int
    private var isBuffering = true

    init(capacity: Int, prefill: Int) {
        storage = [Float](repeating: 0, count: capacity)
        self.prefill = prefill
    }

    func write(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        let capacity = storage.count
        let incoming = samples.suffix(capacity)
        // 写不下时丢掉最旧的数据
        let overflow = count + incoming.count - capacity
        if overflow > 0 {
            readIndex = (readIndex + overflow) % capacity
            count -= overflow
        }
        var writeIndex = (readIndex + count) % capacity
        for sample in incoming {
            storage[writeIndex] = sample
            writeIndex += 1
            if writeIndex == capacity { writeIndex = 0 }
        }
        count += incoming.count
    }

    func read(into output: UnsafeMutableBufferPointer<Float>) {
        lock.lock()
        defer { lock.unlock() }
        if isBuffering && count >= prefill {
            isBuffering = false
        }
        let available = isBuffering ? 0 : min(count, output.count)
        let capacity = storage.count
        for index in 0..<available {
            output[index] = storage[readIndex]
            readIndex += 1
            if readIndex == capacity { readIndex = 0 }
        }
        count -= available
        for index in available..<output.count {
            output[index] = 0
        }
        if available < output.count {
            isBuffering = true
        }
    }

    func reset() {
        lock.lock()
        readIndex = 0
        count = 0
        isBuffering = true
        lock.unlock()
    }
}

nonisolated final class AudioOutput: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let ring = AudioRingBuffer(capacity: 48_000, prefill: 7_200)

    init() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let ring = self.ring
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                let samples = data.bindMemory(to: Float.self, capacity: Int(frameCount))
                ring.read(into: UnsafeMutableBufferPointer(start: samples, count: Int(frameCount)))
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
    }

    var volume: Float {
        get { engine.mainMixerNode.outputVolume }
        set { engine.mainMixerNode.outputVolume = newValue }
    }

    func start() throws {
        ring.reset()
        if !engine.isRunning {
            try engine.start()
        }
    }

    func stop() {
        engine.stop()
        ring.reset()
    }

    func write(_ samples: [Float]) {
        ring.write(samples)
    }
}
