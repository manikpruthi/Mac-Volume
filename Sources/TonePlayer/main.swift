import AudioToolbox
import CoreAudio
import Foundation

// vd-tone: a deterministic signal source for the automated audio tests.
//
// It plays a sine wave to a chosen output device at a known amplitude so the tests can
// measure what actually reaches the device. It is a test tool, not part of mac-volume.

struct ToneState {
    var amplitude: Double
    var frequency: Double
    var sampleRate: Double
    var phase: Double
}

let renderProc: AURenderCallback = { inRefCon, _, _, _, inNumberFrames, ioData in
    guard let ioData else { return noErr }
    let state = inRefCon.assumingMemoryBound(to: ToneState.self)
    let frames = Int(inNumberFrames)
    let increment = 2 * Double.pi * state.pointee.frequency / state.pointee.sampleRate
    let amplitude = state.pointee.amplitude
    let startPhase = state.pointee.phase
    let list = UnsafeMutableAudioBufferListPointer(ioData)
    for buffer in list {
        guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
        let channels = max(Int(buffer.mNumberChannels), 1)
        var phase = startPhase
        if channels >= 2 {
            for frame in 0..<frames {
                let value = Float(amplitude * sin(phase))
                phase += increment
                data[frame * channels] = value
                data[frame * channels + 1] = value
            }
        } else {
            for frame in 0..<frames {
                data[frame] = Float(amplitude * sin(phase))
                phase += increment
            }
        }
    }
    state.pointee.phase = startPhase + increment * Double(frames)
    return noErr
}

func value(for flag: String, default defaultValue: String) -> String {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return defaultValue }
    return args[index + 1]
}

func has(_ flag: String) -> Bool { CommandLine.arguments.contains(flag) }

func fourCC(_ value: UInt32) -> String {
    let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
    var result = ""
    for byte in bytes { result.append((0x20...0x7E).contains(byte) ? Character(UnicodeScalar(byte)) : ".") }
    return result
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("vd-tone: \(message)\n".utf8))
    exit(2)
}

// MARK: - helper mode

if has("--spawn-helper") {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    // .../ToneA.app/Contents/MacOS/vd-tone -> .../ToneA.app
    let appBundle = executable
        .deletingLastPathComponent()                       // MacOS
        .deletingLastPathComponent()                       // Contents
        .deletingLastPathComponent()                       // ToneA.app
    let helperName = appBundle.deletingPathExtension().lastPathComponent + " Helper.app"
    let helper = appBundle
        .appendingPathComponent("Contents/Frameworks")
        .appendingPathComponent(helperName)
        .appendingPathComponent("Contents/MacOS")
        .appendingPathComponent(executable.lastPathComponent)
    guard FileManager.default.isExecutableFile(atPath: helper.path) else {
        fail("helper binary not found at \(helper.path)")
    }
    var arguments = Array(CommandLine.arguments.dropFirst()).filter { $0 != "--spawn-helper" }
    arguments.append("--helper")
    let process = Process()
    process.executableURL = helper
    process.arguments = arguments
    process.standardOutput = FileHandle.standardOutput
    process.standardError = FileHandle.standardError
    do { try process.run() } catch { fail("could not spawn helper: \(error)") }
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    source.setEventHandler { process.terminate() }
    source.resume()
    process.waitUntilExit()
    exit(process.terminationStatus)
}

// MARK: - device

let system = AudioObjectID(kAudioObjectSystemObject)
var deviceAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
var deviceID = AudioObjectID(kAudioObjectUnknown)
var deviceSize = UInt32(MemoryLayout<AudioObjectID>.size)
if let requestedUID = CommandLine.arguments.firstIndex(of: "--device").map({ CommandLine.arguments[$0 + 1] }) {
    var listAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
    var listSize: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &listAddress, 0, nil, &listSize) == noErr else { fail("no device list") }
    var ids = [AudioObjectID](repeating: 0, count: Int(listSize) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &listAddress, 0, nil, &listSize, &ids) == noErr else { fail("no device list") }
    for candidate in ids {
        var uidAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                                    mScope: kAudioObjectPropertyScopeGlobal,
                                                    mElement: kAudioObjectPropertyElementMain)
        var uidSize = UInt32(MemoryLayout<CFString>.size)
        var cf: CFString = "" as CFString
        let status = withUnsafeMutablePointer(to: &cf) {
            AudioObjectGetPropertyData(candidate, &uidAddress, 0, nil, &uidSize, $0)
        }
        if status == noErr,
           (cf as String) == requestedUID {
            deviceID = candidate
            break
        }
    }
    guard deviceID != kAudioObjectUnknown else { fail("no device with UID \(requestedUID)") }
} else {
    guard AudioObjectGetPropertyData(system, &deviceAddress, 0, nil, &deviceSize, &deviceID) == noErr,
          deviceID != kAudioObjectUnknown else { fail("no default output device") }
}

var rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
var sampleRate: Float64 = 48_000
var rateSize = UInt32(MemoryLayout<Float64>.size)
AudioObjectGetPropertyData(deviceID, &rateAddress, 0, nil, &rateSize, &sampleRate)

// MARK: - output unit

var componentDescription = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                                     componentSubType: kAudioUnitSubType_HALOutput,
                                                     componentManufacturer: kAudioUnitManufacturer_Apple,
                                                     componentFlags: 0, componentFlagsMask: 0)
guard let component = AudioComponentFindNext(nil, &componentDescription) else { fail("no HAL output component") }
var unit: AudioUnit?
var status = AudioComponentInstanceNew(component, &unit)
guard status == noErr, let unit else { fail("AudioComponentInstanceNew failed (\(status))") }

var device = deviceID
status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                              &device, UInt32(MemoryLayout<AudioDeviceID>.size))
guard status == noErr else { fail("could not select device (\(status) '\(fourCC(UInt32(bitPattern: status)))')") }

var format = AudioStreamBasicDescription(mSampleRate: sampleRate,
                                         mFormatID: kAudioFormatLinearPCM,
                                         mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                         mBytesPerPacket: 8,
                                         mFramesPerPacket: 1,
                                         mBytesPerFrame: 8,
                                         mChannelsPerFrame: 2,
                                         mBitsPerChannel: 32,
                                         mReserved: 0)
status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                              &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
guard status == noErr else { fail("could not set the stream format (\(status))") }

var state = ToneState(amplitude: Double(value(for: "--amplitude", default: "0.05")) ?? 0.05,
                      frequency: Double(value(for: "--freq", default: "1000")) ?? 1000,
                      sampleRate: sampleRate,
                      phase: 0)
var callback = AURenderCallbackStruct(inputProc: renderProc, inputProcRefCon: &state)
status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                              &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
guard status == noErr else { fail("could not install the render callback (\(status))") }

status = AudioUnitInitialize(unit)
guard status == noErr else { fail("AudioUnitInitialize failed (\(status))") }
status = AudioOutputUnitStart(unit)
guard status == noErr else { fail("AudioOutputUnitStart failed (\(status))") }

let duration = Double(value(for: "--duration", default: "0")) ?? 0
let role = has("--helper") ? "helper" : "main"
print("vd-tone \(role) pid=\(getpid()) device=\(deviceID) rate=\(Int(sampleRate)) amplitude=\(state.amplitude) freq=\(state.frequency)")
fflush(stdout)
if let path = CommandLine.arguments.firstIndex(of: "--ready-file").map({ CommandLine.arguments[$0 + 1] }) {
    try? "ready \(getpid())\n".write(toFile: path, atomically: true, encoding: .utf8)
}

signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termination.setEventHandler {
    AudioOutputUnitStop(unit)
    AudioUnitUninitialize(unit)
    AudioComponentInstanceDispose(unit)
    exit(0)
}
termination.resume()

// A test source must never outlive the test that started it, even if that test crashes.
let originalParent = getppid()
let deadline = duration > 0 ? Date().addingTimeInterval(duration) : Date.distantFuture
while Date() < deadline {
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
    if getppid() != originalParent { break }
}
AudioOutputUnitStop(unit)
AudioUnitUninitialize(unit)
AudioComponentInstanceDispose(unit)
