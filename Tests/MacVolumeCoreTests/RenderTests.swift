import CoreAudio
import Testing
@testable import MacVolumeAudio

@Suite("Render callback")
struct RenderTests {
    @Test("Mute reaches silence after 30 ms across buffer boundaries", arguments: [64, 128, 512, 2048], [true, false])
    func mute(frames: Int, master: Bool) {
        let context = RenderContext(inputShapes: [.interleaved(buffer: 0, channels: 2)],
                                    outputShape: .interleaved(buffer: 0, channels: 2),
                                    outputChannels: 2, maxFrames: frames, sampleRate: 48_000,
                                    rampSeconds: 0.03, initialMaster: 1, initialStreamGains: [1])
        if master { context.masterSlot.value = 0 } else { context.streamSlots[0].value = 0 }
        var samples = [Float](repeating: 1, count: frames * 2)
        var result = [Float](repeating: 0, count: frames * 2)
        var time = AudioTimeStamp()
        samples.withUnsafeMutableBytes { source in
            result.withUnsafeMutableBytes { destination in
                func list(_ bytes: UnsafeMutableRawBufferPointer) -> AudioBufferList {
                    AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                        mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                }
                var input = list(source)
                var output = list(destination)
                for offset in stride(from: 0, through: 1500, by: frames) {
                    time.mSampleTime = Double(offset)
                    context.render(input: &input, output: &output, outputTime: &time)
                    for frame in 0..<frames {
                        let expected = max(0, 1 - Float(offset + frame + 1) / 1440)
                        let actual = destination.load(fromByteOffset: frame * 8, as: Float.self)
                        if abs(actual - expected) > 0.0001 || (expected == 0 && actual != 0) {
                            Issue.record("Frame \(offset + frame) expected \(expected), got \(actual)")
                            return
                        }
                    }
                }
            }
        }
    }
}
