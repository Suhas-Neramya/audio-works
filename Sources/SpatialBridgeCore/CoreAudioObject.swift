import CoreAudio
import Foundation

/// Error thrown by Core Audio HAL calls.
public struct CoreAudioError: Error, CustomStringConvertible {
    public let status: OSStatus
    public let operation: String

    public init(_ status: OSStatus, _ operation: String) {
        self.status = status
        self.operation = operation
    }

    public var description: String {
        "\(operation) failed: \(CoreAudioError.fourCC(status)) (\(status))"
    }

    public static func fourCC(_ value: OSStatus) -> String {
        let n = UInt32(bitPattern: value)
        let bytes = [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) {
            return "'" + String(bytes: bytes, encoding: .ascii)! + "'"
        }
        return String(value)
    }
}

@inline(__always)
public func caCheck(_ status: OSStatus, _ op: @autoclosure () -> String) throws {
    if status != noErr { throw CoreAudioError(status, op()) }
}

public extension AudioObjectPropertyAddress {
    init(_ selector: AudioObjectPropertySelector,
         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
         _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) {
        self.init(mSelector: selector, mScope: scope, mElement: element)
    }
}

/// Thin typed wrapper around the AudioObject property API.
public enum AudioObject {
    public static let system = AudioObjectID(kAudioObjectSystemObject)

    public static func has(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var addr = address
        return AudioObjectHasProperty(id, &addr)
    }

    public static func isSettable(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var addr = address
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &addr, &settable) == noErr && settable.boolValue
    }

    public static func dataSize(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> UInt32 {
        var addr = address
        var size: UInt32 = 0
        try caCheck(AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size), "GetPropertyDataSize")
        return size
    }

    public static func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, default value: T) throws -> T {
        var addr = address
        var result = value
        var size = UInt32(MemoryLayout<T>.size)
        try caCheck(AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &result),
                    "GetPropertyData(\(CoreAudioError.fourCC(OSStatus(bitPattern: address.mSelector))))")
        return result
    }

    public static func getArray<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, of _: T.Type) throws -> [T] {
        var addr = address
        var size = try dataSize(id, address)
        let count = Int(size) / MemoryLayout<T>.stride
        if count == 0 { return [] }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { buffer.deallocate() }
        try caCheck(AudioObjectGetPropertyData(id, &addr, 0, nil, &size, buffer), "GetPropertyData(array)")
        let typed = buffer.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    public static func getString(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> String {
        var addr = address
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        try caCheck(AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value), "GetPropertyData(string)")
        guard let value else { return "" }
        return value.takeRetainedValue() as String
    }

    public static func getCFDictionary(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) throws -> [String: Any] {
        var addr = address
        var size = UInt32(MemoryLayout<CFDictionary?>.size)
        var value: Unmanaged<CFDictionary>?
        try caCheck(AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value), "GetPropertyData(dict)")
        guard let value else { return [:] }
        return (value.takeRetainedValue() as? [String: Any]) ?? [:]
    }

    public static func set<T: BitwiseCopyable>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) throws {
        var addr = address
        var v = value
        let size = UInt32(MemoryLayout<T>.size)
        try caCheck(AudioObjectSetPropertyData(id, &addr, 0, nil, size, &v),
                    "SetPropertyData(\(CoreAudioError.fourCC(OSStatus(bitPattern: address.mSelector))))")
    }

    public static func setArray<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ values: [T]) throws {
        var addr = address
        try values.withUnsafeBufferPointer { buf in
            try caCheck(AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(buf.count * MemoryLayout<T>.stride), buf.baseAddress!),
                        "SetPropertyData(array)")
        }
    }

    /// Translate a device UID to an AudioObjectID (kAudioObjectUnknown if not present).
    public static func deviceID(forUID uid: String) -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(system, &addr, UInt32(MemoryLayout<CFString>.size), uidPtr, &size, &device)
        }
        return status == noErr ? device : AudioObjectID(kAudioObjectUnknown)
    }
}

/// A registered property listener; removes itself on `cancel()` / deinit.
public final class PropertyListener {
    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private var block: AudioObjectPropertyListenerBlock?

    public init(object: AudioObjectID, address: AudioObjectPropertyAddress, queue: DispatchQueue = .main,
                handler: @escaping () -> Void) throws {
        self.objectID = object
        self.address = address
        self.queue = queue
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        self.block = block
        try caCheck(AudioObjectAddPropertyListenerBlock(object, &self.address, queue, block), "AddPropertyListenerBlock")
    }

    public func cancel() {
        guard let block else { return }
        AudioObjectRemovePropertyListenerBlock(objectID, &address, queue, block)
        self.block = nil
    }

    deinit { cancel() }
}
