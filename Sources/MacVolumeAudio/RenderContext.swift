import CoreAudio
import Foundation
import Synchronization
import MacVolumeCore

/// One gain value shared between the UI thread and the render thread.
/// A relaxed atomic load/store is all that is needed: the render thread reads it once
/// per callback and ramps towards it, the UI thread writes it whenever the user moves
/// a slider. No lock, no allocation, no tearing.
final class GainSlot: @unchecked Sendable {
    private let storage: Atomic<Float>

    init(_ value: Float) { storage = Atomic(value) }

    var value: Float {
        get { storage.load(ordering: .relaxed) }
        set { storage.store(newValue, ordering: .relaxed) }
    }
}

/// Where one tap stream lives inside an AudioBufferList. A tap on a device stream
/// carries that stream's format, so the channel count is whatever the device has.
enum StreamShape {
    /// One buffer with `channels` interleaved channels.
    case interleaved(buffer: Int, channels: Int)
    /// Two single-channel buffers (non-interleaved stereo).
    case splitPair(left: Int, right: Int)
}

enum OutputShape {
    case interleaved(buffer: Int, channels: Int)
    case splitPair(left: Int, right: Int, extraBuffers: [Int])
}

/// Continue a linear fade across IO callbacks. Retarget only when the UI
/// changes the requested value, and land exactly on it on the last frame.
private struct Ramp {
    var current: Float
    var target: Float
    var remaining = 0
    var step: Float = 0

    init(_ value: Float) { current = value; target = value }

    mutating func set(_ value: Float, frames: Int) {
        guard target != value else { return }
        target = value
        remaining = frames
        step = (value - current) / Float(frames)
    }

    @inline(__always)
    mutating func next() -> Float {
        if remaining > 0 {
            remaining -= 1
            current = remaining == 0 ? target : current + step
        }
        return current
    }
}

/// Everything the IO proc touches. Built once per engine start, never resized.
///
/// Real-time rules for `render`: no allocation, no locks, no logging, no file I/O,
/// no UI. Only the preallocated scratch buffer, the atomics and the per-stream ramp
/// state (owned by the render thread) are touched.
final class RenderContext: @unchecked Sendable {
    let inputShapes: [StreamShape]
    let outputShape: OutputShape
    let outputChannels: Int
    let maxFrames: Int
    let sampleRate: Double
    let rampSeconds: Double
    let scratch: UnsafeMutablePointer<Float>
    let masterSlot: GainSlot
    let streamSlots: [GainSlot]
    /// What each tap stream carried in the last callback, before any gain. Written by
    /// the render thread, read by the main thread for diagnostics.
    let streamLevels: [GainSlot]
    /// Channels the output actually writes, which is what the level counters sum.
    let writtenOutputChannels: Int

    // Render-thread only.
    private let rampFrames: Int
    private var masterCurrent: Ramp
    private let streamCurrent: UnsafeMutablePointer<Ramp>
    private var lastSampleTime: Double = -1

    // Diagnostics, written from the render thread with relaxed atomics.
    let callbacks = Atomic<UInt64>(0)
    let framesRendered = Atomic<UInt64>(0)
    let nonSilentCallbacks = Atomic<UInt64>(0)
    let lateCallbacks = Atomic<UInt64>(0)
    /// Sum of |sample| over the last callback, before and after the gains.
    let inputLevel = Atomic<Float>(0)
    let outputLevel = Atomic<Float>(0)

    init(inputShapes: [StreamShape],
         outputShape: OutputShape,
         outputChannels: Int,
         maxFrames: Int,
         sampleRate: Double,
         rampSeconds: Double,
         initialMaster: Float,
         initialStreamGains: [Float]) {
        self.inputShapes = inputShapes
        self.outputShape = outputShape
        self.outputChannels = max(outputChannels, 1)
        self.maxFrames = maxFrames
        self.sampleRate = sampleRate
        self.rampSeconds = rampSeconds
        streamLevels = inputShapes.map { _ in GainSlot(0) }
        switch outputShape {
        case .interleaved(_, let deviceChannels):
            writtenOutputChannels = min(deviceChannels, self.outputChannels)
        case .splitPair:
            writtenOutputChannels = min(2, self.outputChannels)
        }
        scratch = UnsafeMutablePointer<Float>.allocate(capacity: self.outputChannels * maxFrames)
        scratch.initialize(repeating: 0, count: self.outputChannels * maxFrames)
        masterSlot = GainSlot(initialMaster)
        rampFrames = max(1, Int((sampleRate * rampSeconds).rounded()))
        masterCurrent = Ramp(initialMaster)
        streamSlots = initialStreamGains.map { GainSlot($0) }
        let streamCount = max(inputShapes.count, 1)
        streamCurrent = UnsafeMutablePointer<Ramp>.allocate(capacity: streamCount)
        streamCurrent.initialize(repeating: Ramp(0), count: streamCount)
        for (index, gain) in initialStreamGains.enumerated() { streamCurrent[index] = Ramp(gain) }
    }

    deinit {
        scratch.deallocate()
        streamCurrent.deallocate()
    }

    func render(input: UnsafePointer<AudioBufferList>,
                output: UnsafeMutablePointer<AudioBufferList>,
                outputTime: UnsafePointer<AudioTimeStamp>) {
        callbacks.wrappingAdd(1, ordering: .relaxed)
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outList = UnsafeMutableAudioBufferListPointer(output)
        guard outList.count > 0 else { return }

        let bufferFrames: Int
        switch outputShape {
        case .interleaved(let buffer, let channels):
            bufferFrames = Int(outList[buffer].mDataByteSize) / (MemoryLayout<Float>.size * max(channels, 1))
        case .splitPair(let left, _, _):
            bufferFrames = Int(outList[left].mDataByteSize) / MemoryLayout<Float>.size
        }
        guard bufferFrames > 0 else { return }
        guard bufferFrames <= maxFrames else {
            // Should not happen: maxFrames comes from the device's buffer range.
            zeroOutput(outList)
            return
        }
        let frames = bufferFrames
        framesRendered.wrappingAdd(UInt64(frames), ordering: .relaxed)

        let sampleTime = outputTime.pointee.mSampleTime
        if lastSampleTime >= 0 {
            let expected = lastSampleTime + Double(frames)
            if sampleTime > expected + Double(frames) * 0.5 {
                lateCallbacks.wrappingAdd(1, ordering: .relaxed)
            }
        }
        lastSampleTime = sampleTime

        let channels = outputChannels
        let writtenChannels = writtenOutputChannels
        scratch.update(repeating: 0, count: channels * frames)

        var inputMagnitude: Float = 0
        for index in 0..<inputShapes.count {
            guard index < streamSlots.count else { continue }
            let target = streamSlots[index].value
            var ramp = streamCurrent[index]
            var magnitude: Float = 0
            ramp.set(target, frames: rampFrames)
            streamLevels[index].value = 0
            switch inputShapes[index] {
            case .interleaved(let buffer, let streamChannels):
                guard buffer < inList.count,
                      let base = inList[buffer].mData?.assumingMemoryBound(to: Float.self) else { continue }
                let mixed = min(streamChannels, channels)
                let measured = min(mixed, writtenChannels)
                for frame in 0..<frames {
                    let gain = ramp.next()
                    let source = frame * streamChannels
                    let destination = frame * channels
                    for channel in 0..<mixed {
                        let sample = base[source + channel]
                        if channel < measured { magnitude += abs(sample) }
                        scratch[destination + channel] += sample * gain
                    }
                }
            case .splitPair(let leftIndex, let rightIndex):
                guard leftIndex < inList.count, rightIndex < inList.count,
                      let left = inList[leftIndex].mData?.assumingMemoryBound(to: Float.self),
                      let right = inList[rightIndex].mData?.assumingMemoryBound(to: Float.self) else { continue }
                let mixed = min(2, channels)
                let measured = min(mixed, writtenChannels)
                for frame in 0..<frames {
                    let gain = ramp.next()
                    let destination = frame * channels
                    if mixed > 0 {
                        let sample = left[frame]
                        if measured > 0 { magnitude += abs(sample) }
                        scratch[destination] += sample * gain
                    }
                    if mixed > 1 {
                        let sample = right[frame]
                        if measured > 1 { magnitude += abs(sample) }
                        scratch[destination + 1] += sample * gain
                    }
                }
            }
            streamCurrent[index] = ramp
            streamLevels[index].value = magnitude
            inputMagnitude += magnitude
        }
        if inputMagnitude > 0 { nonSilentCallbacks.wrappingAdd(1, ordering: .relaxed) }

        let masterTarget = masterSlot.value
        var masterRamp = masterCurrent
        var outputMagnitude: Float = 0
        masterRamp.set(masterTarget, frames: rampFrames)

        switch outputShape {
        case .interleaved(let buffer, let deviceChannels):
            guard let base = outList[buffer].mData?.assumingMemoryBound(to: Float.self) else { return }
            let written = writtenChannels
            for frame in 0..<frames {
                let master = masterRamp.next()
                let source = frame * channels
                let destination = frame * deviceChannels
                for channel in 0..<written {
                    let value = scratch[source + channel] * master
                    base[destination + channel] = value
                    outputMagnitude += abs(value)
                }
            }
            if deviceChannels > written {
                for channel in written..<deviceChannels {
                    for frame in 0..<frames { base[frame * deviceChannels + channel] = 0 }
                }
            }
        case .splitPair(let leftIndex, let rightIndex, let extraBuffers):
            guard leftIndex < outList.count, rightIndex < outList.count,
                  let left = outList[leftIndex].mData?.assumingMemoryBound(to: Float.self),
                  let right = outList[rightIndex].mData?.assumingMemoryBound(to: Float.self) else { return }
            for frame in 0..<frames {
                let master = masterRamp.next()
                let source = frame * channels
                let leftValue = scratch[source] * master
                left[frame] = leftValue
                outputMagnitude += abs(leftValue)
                if channels > 1 {
                    let rightValue = scratch[source + 1] * master
                    right[frame] = rightValue
                    outputMagnitude += abs(rightValue)
                }
            }
            for index in extraBuffers where index < outList.count {
                guard let data = outList[index].mData else { continue }
                memset(data, 0, Int(outList[index].mDataByteSize))
            }
        }
        masterCurrent = masterRamp
        inputLevel.store(inputMagnitude, ordering: .relaxed)
        outputLevel.store(outputMagnitude, ordering: .relaxed)
    }

    private func zeroOutput(_ list: UnsafeMutableAudioBufferListPointer) {
        for index in 0..<list.count {
            guard let data = list[index].mData else { continue }
            memset(data, 0, Int(list[index].mDataByteSize))
        }
    }
}
