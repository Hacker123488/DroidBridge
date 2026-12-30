import Foundation

/// Explicit connection lifecycle stages for a physical or mocked MTP USB session.
public enum MTPConnectionStage: Sendable, Equatable {
    case disconnected
    case openingUSBDevice
    case openingMTPInterface
    case claimingInterface
    case openingPTPSession
    case readingDeviceInfo
    case discoveringStorage
    case connected
    case failed(String)

    public var displayText: String {
        switch self {
        case .disconnected:
            return "Disconnected"
        case .openingUSBDevice:
            return "Opening USB device..."
        case .openingMTPInterface:
            return "Opening MTP interface..."
        case .claimingInterface:
            return "Claiming interface..."
        case .openingPTPSession:
            return "Opening PTP session..."
        case .readingDeviceInfo:
            return "Reading device information..."
        case .discoveringStorage:
            return "Discovering storage volumes..."
        case .connected:
            return "Connected"
        case .failed(let message):
            return "Failed: \(message)"
        }
    }

    public var isConnecting: Bool {
        switch self {
        case .openingUSBDevice,
             .openingMTPInterface,
             .claimingInterface,
             .openingPTPSession,
             .readingDeviceInfo,
             .discoveringStorage:
            return true
        default:
            return false
        }
    }
}

/// Errors produced during native USB MTP connection, PTP transactions, or payload parsing.
public enum MTPError: Error, LocalizedError, Sendable, Equatable {
    case deviceNotFound(deviceID: String)
    case exclusiveAccess(operation: String, code: Int32)
    case usbError(operation: String, code: Int32)
    case endpointNotFound
    case deviceDisconnected
    case timeout
    case phoneLocked
    case accessDenied
    case ptpError(code: UInt16, operation: String)
    case unexpectedContainerType(expected: UInt16, actual: UInt16)
    case transactionIDMismatch(expected: UInt32, actual: UInt32)
    case malformedContainer(String)
    case malformedPayload(String)
    case connectionInProgress

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound(let deviceID):
            return "MTP device '\(deviceID)' could not be found on USB. Ensure the cable is connected and File Transfer (MTP) is selected."
        case .exclusiveAccess(let operation, let code):
            let hex = "0x" + String(UInt32(bitPattern: code), radix: 16, uppercase: true)
            return "USB interface is exclusively held by another app during \(operation) (\(hex)). Close Apple Photos, Image Capture, Android File Transfer, or OpenMTP and try again."
        case .usbError(let operation, let code):
            let hex = "0x" + String(UInt32(bitPattern: code), radix: 16, uppercase: true)
            return "USB error during \(operation) (\(hex))."
        case .endpointNotFound:
            return "Required Bulk-IN and Bulk-OUT USB endpoints were not found on the MTP interface."
        case .deviceDisconnected:
            return "MTP device disconnected unexpectedly."
        case .timeout:
            return "USB MTP communication timed out. Ensure the phone screen is unlocked and File Transfer (MTP) mode is active."
        case .phoneLocked:
            return "Phone is locked. Please unlock screen and select File Transfer."
        case .accessDenied:
            return "Access denied by Android device (0x2019). Please unlock your phone and accept File Transfer (MTP) access."
        case .ptpError(let code, let operation):
            let hex = "0x" + String(code, radix: 16, uppercase: true)
            return "PTP operation \(operation) failed with response code \(hex)."
        case .unexpectedContainerType(let expected, let actual):
            return "Unexpected PTP container type \(actual) (expected \(expected))."
        case .transactionIDMismatch(let expected, let actual):
            return "PTP transaction ID mismatch: expected \(expected), got \(actual)."
        case .malformedContainer(let reason):
            return "Malformed PTP container: \(reason)"
        case .malformedPayload(let reason):
            return "Malformed PTP payload: \(reason)"
        case .connectionInProgress:
            return "An MTP connection operation is already in progress."
        }
    }
}

/// Device metadata parsed from PTP `GetDeviceInfo` (0x1001).
public struct MTPDeviceInfo: Sendable, Equatable, Codable {
    public let standardVersion: UInt16
    public let vendorExtensionID: UInt32
    public let vendorExtensionVersion: UInt16
    public let vendorExtensionDesc: String
    public let functionalMode: UInt16
    public let operationsSupported: [UInt16]
    public let eventsSupported: [UInt16]
    public let devicePropertiesSupported: [UInt16]
    public let captureFormats: [UInt16]
    public let imageFormats: [UInt16]
    public let manufacturer: String
    public let model: String
    public let deviceVersion: String
    public let serialNumber: String

    public init(
        standardVersion: UInt16,
        vendorExtensionID: UInt32,
        vendorExtensionVersion: UInt16,
        vendorExtensionDesc: String,
        functionalMode: UInt16,
        operationsSupported: [UInt16],
        eventsSupported: [UInt16],
        devicePropertiesSupported: [UInt16],
        captureFormats: [UInt16],
        imageFormats: [UInt16],
        manufacturer: String,
        model: String,
        deviceVersion: String,
        serialNumber: String
    ) {
        self.standardVersion = standardVersion
        self.vendorExtensionID = vendorExtensionID
        self.vendorExtensionVersion = vendorExtensionVersion
        self.vendorExtensionDesc = vendorExtensionDesc
        self.functionalMode = functionalMode
        self.operationsSupported = operationsSupported
        self.eventsSupported = eventsSupported
        self.devicePropertiesSupported = devicePropertiesSupported
        self.captureFormats = captureFormats
        self.imageFormats = imageFormats
        self.manufacturer = manufacturer
        self.model = model
        self.deviceVersion = deviceVersion
        self.serialNumber = serialNumber
    }
}

/// PTP StorageType codes (PIMA 15740 Table 12).
public enum MTPStorageType: UInt16, Sendable, Equatable, Codable {
    case undefined = 0x0000
    case fixedROM = 0x0001
    case removableROM = 0x0002
    case fixedRAM = 0x0003
    case removableRAM = 0x0004

    public var displayName: String {
        switch self {
        case .undefined: return "Undefined"
        case .fixedROM: return "Fixed ROM"
        case .removableROM: return "Removable ROM"
        case .fixedRAM: return "Fixed RAM (Internal Storage)"
        case .removableRAM: return "Removable RAM (SD Card)"
        }
    }
}

/// PTP FilesystemType codes (PIMA 15740 Table 13).
public enum MTPFilesystemType: UInt16, Sendable, Equatable, Codable {
    case undefined = 0x0000
    case genericFlat = 0x0001
    case genericHierarchical = 0x0002
    case dcf = 0x0003

    public var displayName: String {
        switch self {
        case .undefined: return "Undefined"
        case .genericFlat: return "Generic Flat"
        case .genericHierarchical: return "Generic Hierarchical"
        case .dcf: return "DCF"
        }
    }
}

/// PTP AccessCapability codes (PIMA 15740 Table 14).
public enum MTPAccessCapability: UInt16, Sendable, Equatable, Codable {
    case readWrite = 0x0000
    case readOnlyWithoutObjectDeletion = 0x0001
    case readOnlyWithObjectDeletion = 0x0002

    public var displayName: String {
        switch self {
        case .readWrite: return "Read-Write"
        case .readOnlyWithoutObjectDeletion: return "Read-Only"
        case .readOnlyWithObjectDeletion: return "Read-Only (With Deletion)"
        }
    }
}

/// Strongly typed MTP storage volume metadata parsed from `GetStorageInfo` (0x1005).
/// Uses StorageID (`UInt32`) strictly separate from POSIX filesystem paths.
public struct MTPStorageInfo: Identifiable, Sendable, Equatable, Codable {
    public let id: UInt32
    public let storageTypeRaw: UInt16
    public let filesystemTypeRaw: UInt16
    public let accessCapabilityRaw: UInt16
    public let maxCapacity: UInt64
    public let freeSpaceInBytes: UInt64
    public let freeSpaceInObjects: UInt32
    public let storageDescription: String
    public let volumeLabel: String

    public var storageType: MTPStorageType? {
        MTPStorageType(rawValue: storageTypeRaw)
    }

    public var storageTypeDescription: String {
        storageType?.displayName ?? "Unknown (0x\(String(storageTypeRaw, radix: 16, uppercase: true)))"
    }

    public var filesystemType: MTPFilesystemType? {
        MTPFilesystemType(rawValue: filesystemTypeRaw)
    }

    public var filesystemTypeDescription: String {
        filesystemType?.displayName ?? "Unknown (0x\(String(filesystemTypeRaw, radix: 16, uppercase: true)))"
    }

    public var accessCapability: MTPAccessCapability? {
        MTPAccessCapability(rawValue: accessCapabilityRaw)
    }

    public var accessCapabilityDescription: String {
        accessCapability?.displayName ?? "Unknown (0x\(String(accessCapabilityRaw, radix: 16, uppercase: true)))"
    }

    public var formattedTotalCapacity: String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: maxCapacity), countStyle: .file)
    }

    public var formattedFreeSpace: String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: freeSpaceInBytes), countStyle: .file)
    }

    public var displayTitle: String {
        if !volumeLabel.isEmpty { return volumeLabel }
        if !storageDescription.isEmpty { return storageDescription }
        return "Storage 0x\(String(id, radix: 16, uppercase: true))"
    }

    public init(
        id: UInt32,
        storageTypeRaw: UInt16,
        filesystemTypeRaw: UInt16,
        accessCapabilityRaw: UInt16,
        maxCapacity: UInt64,
        freeSpaceInBytes: UInt64,
        freeSpaceInObjects: UInt32,
        storageDescription: String,
        volumeLabel: String
    ) {
        self.id = id
        self.storageTypeRaw = storageTypeRaw
        self.filesystemTypeRaw = filesystemTypeRaw
        self.accessCapabilityRaw = accessCapabilityRaw
        self.maxCapacity = maxCapacity
        self.freeSpaceInBytes = freeSpaceInBytes
        self.freeSpaceInObjects = freeSpaceInObjects
        self.storageDescription = storageDescription
        self.volumeLabel = volumeLabel
    }
}

/// Complete session snapshot populated upon successful Milestone 3.3 MTP connection.
public struct MTPDeviceSessionData: Sendable, Equatable {
    public let deviceID: String
    public let deviceInfo: MTPDeviceInfo
    public let storages: [MTPStorageInfo]

    public init(deviceID: String, deviceInfo: MTPDeviceInfo, storages: [MTPStorageInfo]) {
        self.deviceID = deviceID
        self.deviceInfo = deviceInfo
        self.storages = storages
    }
}
