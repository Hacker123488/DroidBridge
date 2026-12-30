import Foundation

// MARK: - PTP/MTP Protocol Constants

public enum PTPContainerType: UInt16, Sendable, Equatable {
    case command = 1
    case data = 2
    case response = 3
    case event = 4
}

public enum PTPOperationCode: UInt16, Sendable, Equatable {
    case getDeviceInfo = 0x1001
    case openSession = 0x1002
    case closeSession = 0x1003
    case getStorageIDs = 0x1004
    case getStorageInfo = 0x1005
}

public enum PTPResponseCode: UInt16, Sendable, Equatable {
    case ok = 0x2001
    case generalError = 0x2002
    case sessionNotOpen = 0x2003
    case invalidTransactionID = 0x2004
    case operationNotSupported = 0x2005
    case parameterNotSupported = 0x2006
    case invalidStorageID = 0x2008
    case accessDenied = 0x2019
    case sessionAlreadyOpen = 0x201E
}

public enum PTPConstants {
    public static let headerSize = 12
    /// Upper sanity limit for metadata/control PTP containers in Milestone 3.3 (16 MiB).
    public static let maxMetadataContainerLength: UInt32 = 16 * 1024 * 1024
}

// MARK: - PTP USB Container

/// Standard 12-byte little-endian PTP USB container with payload.
public struct PTPContainer: Sendable, Equatable {
    public let length: UInt32
    public let type: UInt16
    public let code: UInt16
    public let transactionID: UInt32
    public let payload: Data

    public init(type: PTPContainerType, code: UInt16, transactionID: UInt32, params: [UInt32] = []) {
        self.type = type.rawValue
        self.code = code
        self.transactionID = transactionID
        self.length = UInt32(PTPConstants.headerSize + params.count * 4)

        var paramBytes = Data(capacity: params.count * 4)
        for p in params {
            var le = p.littleEndian
            withUnsafeBytes(of: &le) { paramBytes.append(contentsOf: $0) }
        }
        self.payload = paramBytes
    }

    public init(type: UInt16, code: UInt16, transactionID: UInt32, payload: Data) {
        self.type = type
        self.code = code
        self.transactionID = transactionID
        self.length = UInt32(PTPConstants.headerSize + payload.count)
        self.payload = payload
    }

    /// Parses only the 12-byte PTP header and returns the expected total container length and fields.
    public static func parseHeader(_ data: Data) throws -> (length: UInt32, type: UInt16, code: UInt16, transactionID: UInt32) {
        guard data.count >= PTPConstants.headerSize else {
            throw MTPError.malformedContainer("Header shorter than 12 bytes (received \(data.count) bytes).")
        }

        let length = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
        let type = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self).littleEndian }
        let code = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self).littleEndian }
        let transactionID = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian }

        guard length >= UInt32(PTPConstants.headerSize) else {
            throw MTPError.malformedContainer("ContainerLength \(length) is smaller than 12-byte header.")
        }
        guard length <= PTPConstants.maxMetadataContainerLength else {
            throw MTPError.malformedContainer("ContainerLength \(length) exceeds maximum safe metadata limit (\(PTPConstants.maxMetadataContainerLength)).")
        }
        guard PTPContainerType(rawValue: type) != nil else {
            throw MTPError.malformedContainer("Unknown PTP container type: \(type).")
        }

        return (length, type, code, transactionID)
    }

    /// Deserializes a complete PTP container from raw little-endian bytes.
    public static func deserialize(from data: Data) throws -> PTPContainer {
        let header = try parseHeader(data)
        let expectedLen = Int(header.length)
        guard data.count >= expectedLen else {
            throw MTPError.malformedContainer("Truncated container: expected \(expectedLen) bytes, received \(data.count).")
        }
        let payload = expectedLen > PTPConstants.headerSize
            ? data.subdata(in: PTPConstants.headerSize..<expectedLen)
            : Data()
        return PTPContainer(
            type: header.type,
            code: header.code,
            transactionID: header.transactionID,
            payload: payload
        )
    }

    /// Serializes the container into little-endian wire format.
    public func serialize() -> Data {
        var out = Data(capacity: Int(length))
        var lenLE = length.littleEndian
        var typeLE = type.littleEndian
        var codeLE = code.littleEndian
        var txLE = transactionID.littleEndian

        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &typeLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &codeLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &txLE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    /// Determines whether a Bulk-OUT transfer requires a trailing Zero-Length Packet (ZLP).
    public static func requiresZeroLengthPacket(payloadLength: Int, maxPacketSize: UInt16) -> Bool {
        guard payloadLength > 0, maxPacketSize > 0 else { return false }
        return (payloadLength % Int(maxPacketSize)) == 0
    }
}

// MARK: - Bounds-Checked PTP Payload Reader

public struct PTPPayloadReader: Sendable {
    public let data: Data
    public private(set) var offset: Int = 0

    public init(data: Data) {
        self.data = data
        self.offset = 0
    }

    public var remainingBytes: Int {
        max(0, data.count - offset)
    }

    public mutating func readUInt8() throws -> UInt8 {
        guard offset + 1 <= data.count else {
            throw MTPError.malformedPayload("Unexpected end of payload reading UInt8 at offset \(offset).")
        }
        let value = data[offset]
        offset += 1
        return value
    }

    public mutating func readUInt16() throws -> UInt16 {
        guard offset + 2 <= data.count else {
            throw MTPError.malformedPayload("Unexpected end of payload reading UInt16 at offset \(offset).")
        }
        let val = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian }
        offset += 2
        return val
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= data.count else {
            throw MTPError.malformedPayload("Unexpected end of payload reading UInt32 at offset \(offset).")
        }
        let val = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian }
        offset += 4
        return val
    }

    public mutating func readUInt64() throws -> UInt64 {
        guard offset + 8 <= data.count else {
            throw MTPError.malformedPayload("Unexpected end of payload reading UInt64 at offset \(offset).")
        }
        let val = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian }
        offset += 8
        return val
    }

    /// Reads a PTP string: UInt8 character count (including trailing null when non-empty) + UTF-16LE characters.
    public mutating func readString() throws -> String {
        let charCount = Int(try readUInt8())
        if charCount == 0 {
            return ""
        }

        let totalBytes = charCount * 2
        guard offset + totalBytes <= data.count else {
            throw MTPError.malformedPayload("PTP string claims \(charCount) UTF-16 chars (\(totalBytes) bytes) exceeding remaining \(remainingBytes) bytes.")
        }

        // Validate trailing null character (2 zero bytes in UTF-16LE)
        let nullOffset = offset + (charCount - 1) * 2
        let trailingUnit = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: nullOffset, as: UInt16.self).littleEndian }
        guard trailingUnit == 0 else {
            throw MTPError.malformedPayload("PTP string missing required UTF-16LE null terminator.")
        }

        let byteCountWithoutNull = (charCount - 1) * 2
        let strData = data.subdata(in: offset..<(offset + byteCountWithoutNull))
        offset += totalBytes

        guard let decoded = String(data: strData, encoding: .utf16LittleEndian) else {
            throw MTPError.malformedPayload("Invalid UTF-16LE encoding in PTP string.")
        }
        return decoded
    }

    public mutating func readUInt16Array() throws -> [UInt16] {
        let count = try readUInt32()
        guard count <= 100_000, remainingBytes >= Int(count) * 2 else {
            throw MTPError.malformedPayload("UInt16 array count \(count) exceeds remaining \(remainingBytes) bytes.")
        }
        var result: [UInt16] = []
        result.reserveCapacity(Int(count))
        for _ in 0..<count {
            result.append(try readUInt16())
        }
        return result
    }

    public mutating func readUInt32Array() throws -> [UInt32] {
        let count = try readUInt32()
        guard count <= 100_000, remainingBytes >= Int(count) * 4 else {
            throw MTPError.malformedPayload("UInt32 array count \(count) exceeds remaining \(remainingBytes) bytes.")
        }
        var result: [UInt32] = []
        result.reserveCapacity(Int(count))
        for _ in 0..<count {
            result.append(try readUInt32())
        }
        return result
    }
}

// MARK: - PTP Payload Decoders

public enum PTPPayloadDecoder {
    public static func decodeDeviceInfo(from payload: Data) throws -> MTPDeviceInfo {
        var reader = PTPPayloadReader(data: payload)
        let standardVersion = try reader.readUInt16()
        let vendorExtensionID = try reader.readUInt32()
        let vendorExtensionVersion = try reader.readUInt16()
        let vendorExtensionDesc = try reader.readString()
        let functionalMode = try reader.readUInt16()
        let operationsSupported = try reader.readUInt16Array()
        let eventsSupported = try reader.readUInt16Array()
        let devicePropertiesSupported = try reader.readUInt16Array()
        let captureFormats = try reader.readUInt16Array()
        let imageFormats = try reader.readUInt16Array()
        let manufacturer = try reader.readString()
        let model = try reader.readString()
        let deviceVersion = try reader.readString()
        let serialNumber = try reader.readString()

        return MTPDeviceInfo(
            standardVersion: standardVersion,
            vendorExtensionID: vendorExtensionID,
            vendorExtensionVersion: vendorExtensionVersion,
            vendorExtensionDesc: vendorExtensionDesc,
            functionalMode: functionalMode,
            operationsSupported: operationsSupported,
            eventsSupported: eventsSupported,
            devicePropertiesSupported: devicePropertiesSupported,
            captureFormats: captureFormats,
            imageFormats: imageFormats,
            manufacturer: manufacturer,
            model: model,
            deviceVersion: deviceVersion,
            serialNumber: serialNumber
        )
    }

    public static func decodeStorageIDs(from payload: Data) throws -> [UInt32] {
        var reader = PTPPayloadReader(data: payload)
        return try reader.readUInt32Array()
    }

    /// Decodes a PTP StorageInfo dataset (PIMA 15740 Section 5.2.2) for a given StorageID.
    public static func decodeStorageInfo(storageID: UInt32, from payload: Data) throws -> MTPStorageInfo {
        var reader = PTPPayloadReader(data: payload)
        let storageTypeRaw = try reader.readUInt16()
        let filesystemTypeRaw = try reader.readUInt16()
        let accessCapabilityRaw = try reader.readUInt16()
        let maxCapacity = try reader.readUInt64()
        let freeSpaceInBytes = try reader.readUInt64()
        let freeSpaceInObjects = try reader.readUInt32()
        let storageDescription = try reader.readString()
        let volumeLabel = try reader.readString()

        return MTPStorageInfo(
            id: storageID,
            storageTypeRaw: storageTypeRaw,
            filesystemTypeRaw: filesystemTypeRaw,
            accessCapabilityRaw: accessCapabilityRaw,
            maxCapacity: maxCapacity,
            freeSpaceInBytes: freeSpaceInBytes,
            freeSpaceInObjects: freeSpaceInObjects,
            storageDescription: storageDescription,
            volumeLabel: volumeLabel
        )
    }
}

// MARK: - PTP Session Engine

/// Executes sequenced PTP transactions over an `MTPUSBPacketTransportProtocol`.
/// Manages strict transaction ID sequencing (`0` for OpenSession, `1+` for session commands)
/// and buffered Bulk-IN container ingestion.
public final class PTPSessionEngine: @unchecked Sendable {
    private let transport: any MTPUSBPacketTransportProtocol
    private var nextTransactionID: UInt32 = 0
    private var isSessionOpen: Bool = false
    private let sessionID: UInt32 = 1
    private var readBuffer = Data()

    public init(transport: any MTPUSBPacketTransportProtocol) {
        self.transport = transport
    }

    /// Current transaction ID that will be assigned to the next command (useful for tests/diagnostics).
    public var currentNextTransactionID: UInt32 {
        nextTransactionID
    }

    private func allocateTransactionID(for opcode: PTPOperationCode) -> UInt32 {
        if opcode == .openSession {
            nextTransactionID = 1
            return 0
        }
        let assigned = nextTransactionID == 0 ? 1 : nextTransactionID
        // Safe overflow wrap-around: skip 0 which is reserved for OpenSession
        nextTransactionID = assigned == UInt32.max ? 1 : (assigned + 1)
        return assigned
    }

    public func openSession(timeoutMs: UInt32 = 5000) async throws {
        let txID = allocateTransactionID(for: .openSession)
        let cmd = PTPContainer(
            type: .command,
            code: PTPOperationCode.openSession.rawValue,
            transactionID: txID,
            params: [sessionID]
        )
        try await writeContainer(cmd, timeoutMs: timeoutMs)
        let response = try await readNextContainer(timeoutMs: timeoutMs)
        try validateResponse(response, expectedTransactionID: txID, operation: "OpenSession")
        isSessionOpen = true
    }

    public func getDeviceInfo(timeoutMs: UInt32 = 5000) async throws -> MTPDeviceInfo {
        let dataPayload = try await executeDataInTransaction(
            opcode: .getDeviceInfo,
            operationName: "GetDeviceInfo",
            timeoutMs: timeoutMs
        )
        return try PTPPayloadDecoder.decodeDeviceInfo(from: dataPayload)
    }

    public func getStorageIDs(timeoutMs: UInt32 = 5000) async throws -> [UInt32] {
        let dataPayload = try await executeDataInTransaction(
            opcode: .getStorageIDs,
            operationName: "GetStorageIDs",
            timeoutMs: timeoutMs
        )
        let storageIDs = try PTPPayloadDecoder.decodeStorageIDs(from: dataPayload)
        if storageIDs.isEmpty {
            throw MTPError.phoneLocked
        }
        return storageIDs
    }

    public func getStorageInfo(storageID: UInt32, timeoutMs: UInt32 = 5000) async throws -> MTPStorageInfo {
        let dataPayload = try await executeDataInTransaction(
            opcode: .getStorageInfo,
            params: [storageID],
            operationName: "GetStorageInfo(0x\(String(storageID, radix: 16, uppercase: true)))",
            timeoutMs: timeoutMs
        )
        return try PTPPayloadDecoder.decodeStorageInfo(storageID: storageID, from: dataPayload)
    }

    public func closeSession(timeoutMs: UInt32 = 3000) async throws {
        guard isSessionOpen else { return }
        defer { isSessionOpen = false }
        let txID = allocateTransactionID(for: .closeSession)
        let cmd = PTPContainer(
            type: .command,
            code: PTPOperationCode.closeSession.rawValue,
            transactionID: txID,
            params: [sessionID]
        )
        try await writeContainer(cmd, timeoutMs: timeoutMs)
        let response = try await readNextContainer(timeoutMs: timeoutMs)
        try validateResponse(response, expectedTransactionID: txID, operation: "CloseSession")
    }

    // MARK: - Transaction Helpers

    private func executeDataInTransaction(
        opcode: PTPOperationCode,
        params: [UInt32] = [],
        operationName: String,
        timeoutMs: UInt32
    ) async throws -> Data {
        let txID = allocateTransactionID(for: opcode)
        let cmd = PTPContainer(
            type: .command,
            code: opcode.rawValue,
            transactionID: txID,
            params: params
        )
        try await writeContainer(cmd, timeoutMs: timeoutMs)

        let firstContainer = try await readNextContainer(timeoutMs: timeoutMs)

        // Device may skip Data phase and immediately send a Response container on errors (e.g. AccessDenied 0x2019)
        if firstContainer.type == PTPContainerType.response.rawValue {
            try validateResponse(firstContainer, expectedTransactionID: txID, operation: operationName)
            throw MTPError.unexpectedContainerType(
                expected: PTPContainerType.data.rawValue,
                actual: firstContainer.type
            )
        }

        guard firstContainer.type == PTPContainerType.data.rawValue else {
            throw MTPError.unexpectedContainerType(
                expected: PTPContainerType.data.rawValue,
                actual: firstContainer.type
            )
        }
        guard firstContainer.transactionID == txID else {
            throw MTPError.transactionIDMismatch(expected: txID, actual: firstContainer.transactionID)
        }

        let responseContainer = try await readNextContainer(timeoutMs: timeoutMs)
        try validateResponse(responseContainer, expectedTransactionID: txID, operation: operationName)

        return firstContainer.payload
    }

    private func writeContainer(_ container: PTPContainer, timeoutMs: UInt32) async throws {
        let bytes = container.serialize()
        try await transport.write(bytes, timeoutMs: timeoutMs)
        if PTPContainer.requiresZeroLengthPacket(
            payloadLength: bytes.count,
            maxPacketSize: transport.bulkOutMaxPacketSize
        ) {
            try await transport.sendZeroLengthPacket(timeoutMs: timeoutMs)
        }
    }

    /// Reads Bulk-IN chunks until one complete PTP container is assembled, preserving any trailing bytes
    /// for subsequent containers.
    private func readNextContainer(timeoutMs: UInt32) async throws -> PTPContainer {
        var consecutiveEmptyPackets = 0
        while true {
            if readBuffer.count >= PTPConstants.headerSize {
                let header = try PTPContainer.parseHeader(readBuffer)
                let expectedLength = Int(header.length)
                if readBuffer.count >= expectedLength {
                    let containerData = readBuffer.subdata(in: 0..<expectedLength)
                    readBuffer.removeSubrange(0..<expectedLength)
                    return try PTPContainer.deserialize(from: containerData)
                }
            }

            let readSize = max(Int(transport.bulkInMaxPacketSize), 4096)
            let chunk = try await transport.readPacket(maxLength: readSize, timeoutMs: timeoutMs)
            if chunk.isEmpty {
                consecutiveEmptyPackets += 1
                // Allow a trailing Bulk-IN ZLP between containers, but fail if empty reads repeat or arrive mid-container
                if readBuffer.isEmpty && consecutiveEmptyPackets <= 2 {
                    continue
                }
                throw MTPError.malformedContainer("Received unexpected empty USB packet while awaiting PTP container.")
            }
            consecutiveEmptyPackets = 0
            readBuffer.append(chunk)
        }
    }

    private func validateResponse(_ container: PTPContainer, expectedTransactionID: UInt32, operation: String) throws {
        guard container.type == PTPContainerType.response.rawValue else {
            throw MTPError.unexpectedContainerType(
                expected: PTPContainerType.response.rawValue,
                actual: container.type
            )
        }
        guard container.transactionID == expectedTransactionID else {
            throw MTPError.transactionIDMismatch(expected: expectedTransactionID, actual: container.transactionID)
        }

        if container.code == PTPResponseCode.ok.rawValue {
            return
        }
        if container.code == PTPResponseCode.accessDenied.rawValue {
            throw MTPError.accessDenied
        }
        throw MTPError.ptpError(code: container.code, operation: operation)
    }
}
