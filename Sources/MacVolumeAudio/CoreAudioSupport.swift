import CoreAudio
import Foundation

/// Thin, allocation-light wrappers over the Core Audio property API.
public enum CA {
    public static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func has(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                    _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var a = address(selector, scope, element)
        return AudioObjectHasProperty(object, &a)
    }

    public static func isSettable(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                           _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                           _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var a = address(selector, scope, element)
        guard AudioObjectHasProperty(object, &a) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(object, &a, &settable) == noErr && settable.boolValue
    }

    public static func scalar<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                          _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                          _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                          as type: T.Type) -> T? {
        var a = address(selector, scope, element)
        guard AudioObjectHasProperty(object, &a) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { buffer in
            guard let value = buffer.baseAddress,
                  AudioObjectGetPropertyData(object, &a, 0, nil, &size, value) == noErr,
                  size == MemoryLayout<T>.size else { return nil }
            return value.pointee
        }
    }

    @discardableResult
    public static func setScalar<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                             _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                             value: T) -> OSStatus {
        var a = address(selector, scope, element)
        var v = value
        return AudioObjectSetPropertyData(object, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v)
    }

    public static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var a = address(selector, scope)
        guard AudioObjectHasProperty(object, &a) else { return nil }
        var size = UInt32(MemoryLayout<CFString>.size)
        var cf: CFString = "" as CFString
        let status = withUnsafeMutablePointer(to: &cf) { AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0) }
        guard status == noErr else { return nil }
        return cf as String
    }

    public static func objectArray(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                   _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var result = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &result) == noErr else { return [] }
        return result
    }

    public struct StreamBuffer {
        public let channels: Int
        public let bytes: Int
    }

    public static func streamBuffers(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [StreamBuffer] {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return [] }
        // The buffer list is a flexible array: read it by hand with bounds checking
        // instead of trusting mNumberBuffers, and give the read some headroom because
        // some plug-ins report a size smaller than the data they hand back.
        let capacity = Int(size) + 512
        let raw = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: capacity)
        var readSize = UInt32(capacity)
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &readSize, raw) == noErr else { return [] }
        let header = raw.assumingMemoryBound(to: AudioBufferList.self)
        let bufferOffset = MemoryLayout<AudioBufferList>.size - MemoryLayout<AudioBuffer>.size
        let buffers = UnsafeRawPointer(header).advanced(by: bufferOffset).assumingMemoryBound(to: AudioBuffer.self)
        let maximum = max((Int(readSize) - bufferOffset) / MemoryLayout<AudioBuffer>.size, 0)
        let count = min(Int(header.pointee.mNumberBuffers), maximum)
        var result: [StreamBuffer] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let buffer = buffers[index]
            result.append(StreamBuffer(channels: Int(buffer.mNumberChannels), bytes: Int(buffer.mDataByteSize)))
        }
        return result
    }

    /// Channel count of one stream object, from its virtual format.
    public static func streamChannelCount(_ stream: AudioObjectID) -> Int {
        for selector in [kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyPhysicalFormat] {
            var a = address(selector)
            guard AudioObjectHasProperty(stream, &a) else { continue }
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            var format = AudioStreamBasicDescription()
            guard AudioObjectGetPropertyData(stream, &a, 0, nil, &size, &format) == noErr else { continue }
            return Int(format.mChannelsPerFrame)
        }
        return 0
    }

    public static func outputChannelCount(_ device: AudioObjectID) -> Int {
        streamBuffers(device, kAudioDevicePropertyScopeOutput).reduce(0) { $0 + $1.channels }
    }

    public static func outputStreamCount(_ device: AudioObjectID) -> Int {
        streamBuffers(device, kAudioDevicePropertyScopeOutput).count
    }

    public static func processObject(for pid: pid_t) -> AudioObjectID {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var a = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pidCopy = pid
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var result = AudioObjectID(kAudioObjectUnknown)
        let status = withUnsafePointer(to: &pidCopy) { qualifier in
            AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), qualifier, &size, &result)
        }
        return status == noErr ? result : AudioObjectID(kAudioObjectUnknown)
    }

    public static func devices() -> [AudioObjectID] {
        objectArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
    }

    public static func defaultOutputDevice() -> AudioObjectID? {
        guard let id = scalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, as: AudioObjectID.self),
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    @discardableResult
    public static func setDefaultOutputDevice(_ device: AudioObjectID) -> OSStatus {
        setScalar(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, value: device)
    }

    public static func fourCC(_ value: UInt32) -> String {
        let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
        var result = ""
        for byte in bytes { result.append((0x20...0x7E).contains(byte) ? Character(UnicodeScalar(byte)) : ".") }
        return result
    }

    public static func describe(_ status: OSStatus) -> String {
        "\(status) ('\(fourCC(UInt32(bitPattern: status)))')"
    }
}

/// One Core Audio property listener that can be removed again.
public final class PropertyListener {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private var block: AudioObjectPropertyListenerBlock?

    public init?(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue = .main, block: @escaping AudioObjectPropertyListenerBlock) {
        self.object = object
        self.address = address
        self.queue = queue
        self.block = block
        let status = AudioObjectAddPropertyListenerBlock(object, &self.address, queue, block)
        guard status == noErr else { return nil }
    }

    public func invalidate() {
        guard let block else { return }
        AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        self.block = nil
    }

    deinit { invalidate() }
}
