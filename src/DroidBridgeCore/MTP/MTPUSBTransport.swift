import Foundation
import IOKit
import IOKit.usb
import IOKit.usb.IOUSBLib

// MARK: - USB Packet Transport Protocol

/// Abstraction for low-level USB Bulk-IN / Bulk-OUT packet I/O, allowing
/// deterministic mock transport injection alongside native IOKit USB transport.
public protocol MTPUSBPacketTransportProtocol: AnyObject, Sendable {
    var bulkInMaxPacketSize: UInt16 { get }
    var bulkOutMaxPacketSize: UInt16 { get }
    var isConnected: Bool { get async }

    func open(
        onStageChange: (@Sendable (MTPConnectionStage) async -> Void)?,
        onUnexpectedDisconnect: (@Sendable () async -> Void)?
    ) async throws

    func close() async
    func write(_ data: Data, timeoutMs: UInt32) async throws
    func sendZeroLengthPacket(timeoutMs: UInt32) async throws
    func readPacket(maxLength: Int, timeoutMs: UInt32) async throws -> Data
}

// MARK: - IOKit COM UUID Constants

private let kIOUSBDeviceUserClientTypeID_bytes = CFUUIDBytes(
    byte0: 0x9d, byte1: 0xc7, byte2: 0xb7, byte3: 0x80,
    byte4: 0x9e, byte5: 0xc0, byte6: 0x11, byte7: 0xd4,
    byte8: 0xa5, byte9: 0x4f, byte10: 0x00, byte11: 0x0a,
    byte12: 0x27, byte13: 0x05, byte14: 0x28, byte15: 0x61
)

private let kIOUSBDeviceInterfaceID500_bytes = CFUUIDBytes(
    byte0: 0xA3, byte1: 0x3C, byte2: 0xF0, byte3: 0x47,
    byte4: 0x4B, byte5: 0x5B, byte6: 0x48, byte7: 0xE2,
    byte8: 0xB5, byte9: 0x7D, byte10: 0x02, byte11: 0x07,
    byte12: 0xFC, byte13: 0xEA, byte14: 0xE1, byte15: 0x3B
)

private let kIOUSBInterfaceUserClientTypeID_bytes = CFUUIDBytes(
    byte0: 0x2d, byte1: 0x97, byte2: 0x86, byte3: 0xc6,
    byte4: 0x9e, byte5: 0xf3, byte6: 0x11, byte7: 0xd4,
    byte8: 0xad, byte9: 0x51, byte10: 0x00, byte11: 0x0a,
    byte12: 0x27, byte13: 0x05, byte14: 0x28, byte15: 0x61
)

private let kIOCFPlugInInterfaceID_bytes = CFUUIDBytes(
    byte0: 0xc2, byte1: 0x44, byte2: 0xe8, byte3: 0x58,
    byte4: 0x10, byte5: 0x9c, byte6: 0x11, byte7: 0xd4,
    byte8: 0x91, byte9: 0xd4, byte10: 0x00, byte11: 0x50,
    byte12: 0xe4, byte13: 0xc6, byte14: 0x42, byte15: 0x6f
)

private let kIOUSBInterfaceInterfaceID500_bytes = CFUUIDBytes(
    byte0: 0x6c, byte1: 0x0d, byte2: 0x38, byte3: 0xc3,
    byte4: 0xb0, byte5: 0x93, byte6: 0x4e, byte7: 0xa7,
    byte8: 0x80, byte9: 0x9b, byte10: 0x09, byte11: 0xfb,
    byte12: 0x5d, byte13: 0xdd, byte14: 0xac, byte15: 0x16
)

private func createIOUSBDeviceUserClientTypeID() -> CFUUID {
    CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, kIOUSBDeviceUserClientTypeID_bytes)
}

private func createIOUSBInterfaceUserClientTypeID() -> CFUUID {
    CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, kIOUSBInterfaceUserClientTypeID_bytes)
}

private func createIOCFPlugInInterfaceID() -> CFUUID {
    CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, kIOCFPlugInInterfaceID_bytes)
}

// MARK: - IOKit Return Code Helpers

private let kIOKitExclusiveAccess: IOReturn = Int32(bitPattern: 0xE00002C5)
private let kIOKitNoDevice: IOReturn = Int32(bitPattern: 0xE00002C0)
private let kIOKitNotResponding: IOReturn = Int32(bitPattern: 0xE00002ED)
private let kIOKitTimeout: IOReturn = Int32(bitPattern: 0xE00002D6)
private let kIOKitUSBTransactionTimeout: IOReturn = Int32(bitPattern: 0xE0004051)

// MARK: - IOKit Termination Callback

private func mtpActiveTransportTerminatedCallback(refcon: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    guard let refcon = refcon else { return }
    let transport = Unmanaged<IOKitMTPUSBTransport>.fromOpaque(refcon).takeUnretainedValue()
    transport.handleTerminationIterator(iterator)
}

// MARK: - Native IOKit MTP USB Transport

/// Native user-space IOKit COM transport for explicit MTP device sessions.
/// Acquires and opens the USB device & MTP interface ONLY when `open(...)` is called,
/// and releases all acquired COM and IOKit resources deterministically in reverse order.
public final class IOKitMTPUSBTransport: MTPUSBPacketTransportProtocol, @unchecked Sendable {
    public let targetDeviceID: String

    private let ioQueue = DispatchQueue(label: "com.droidbridge.mtp.usb.io", qos: .userInitiated)
    private let terminationQueue = DispatchQueue(label: "com.droidbridge.mtp.usb.termination", qos: .utility)
    private let stateLock = NSLock()

    private var _isConnected: Bool = false
    private var _bulkInMaxPacketSize: UInt16 = 512
    private var _bulkOutMaxPacketSize: UInt16 = 512

    // Explicitly tracked IOKit / COM resources (accessed on ioQueue or under cleanup)
    private var interfaceService: io_service_t = 0
    private var deviceService: io_service_t = 0
    private var interfaceEntryID: UInt64 = 0

    private var devicePlugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
    private var deviceInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBDeviceStruct500>>?
    private var isDeviceOpen: Bool = false

    private var interfacePlugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
    private var interfaceInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceStruct500>>?
    private var isInterfaceOpen: Bool = false

    private var bulkInPipe: UInt8 = 0
    private var bulkOutPipe: UInt8 = 0
    private var interruptInPipe: UInt8?

    private var terminationPort: IONotificationPortRef?
    private var terminationIterator: io_iterator_t = 0
    private var onUnexpectedDisconnect: (@Sendable () async -> Void)?

    public var bulkInMaxPacketSize: UInt16 {
        stateLock.withLock { _bulkInMaxPacketSize }
    }

    public var bulkOutMaxPacketSize: UInt16 {
        stateLock.withLock { _bulkOutMaxPacketSize }
    }

    public var isConnected: Bool {
        get async {
            readIsConnectedSync()
        }
    }

    private func readIsConnectedSync() -> Bool {
        stateLock.withLock { _isConnected }
    }

    private func setUnexpectedDisconnectSync(_ cb: (@Sendable () async -> Void)?) {
        stateLock.withLock {
            self.onUnexpectedDisconnect = cb
        }
    }

    private func abortInFlightPipesSync() {
        stateLock.lock()
        let intf = self.interfaceInterface
        let inPipe = self.bulkInPipe
        let outPipe = self.bulkOutPipe
        let openFlag = self.isInterfaceOpen
        stateLock.unlock()

        if openFlag, let intfPtr = intf {
            if inPipe != 0 { _ = intfPtr.pointee.pointee.AbortPipe(intfPtr, inPipe) }
            if outPipe != 0 { _ = intfPtr.pointee.pointee.AbortPipe(intfPtr, outPipe) }
        }
    }

    public init(deviceID: String) {
        self.targetDeviceID = deviceID
    }

    public func open(
        onStageChange: (@Sendable (MTPConnectionStage) async -> Void)?,
        onUnexpectedDisconnect: (@Sendable () async -> Void)?
    ) async throws {
        await onStageChange?(.openingUSBDevice)
        setUnexpectedDisconnectSync(onUnexpectedDisconnect)

        let (stageStream, stageContinuation) = AsyncStream<MTPConnectionStage>.makeStream()
        let forwardTask = Task {
            for await stage in stageStream {
                await onStageChange?(stage)
            }
        }

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                ioQueue.async { [self] in
                    do {
                        try self.openSync { stage in
                            stageContinuation.yield(stage)
                        }
                        continuation.resume()
                    } catch {
                        self.releaseAllResourcesSync()
                        continuation.resume(throwing: error)
                    }
                }
            }
            stageContinuation.finish()
            await forwardTask.value
        } catch {
            stageContinuation.finish()
            await forwardTask.value
            throw error
        }
    }

    public func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Abort any blocked pipe I/O first so ioQueue unblocks promptly if reading
            abortInFlightPipesSync()

            ioQueue.async { [self] in
                self.releaseAllResourcesSync()
                continuation.resume()
            }
        }
    }

    public func write(_ data: Data, timeoutMs: UInt32 = 5000) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ioQueue.async { [self] in
                do {
                    try self.writeSync(data, timeoutMs: timeoutMs)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func sendZeroLengthPacket(timeoutMs: UInt32 = 5000) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ioQueue.async { [self] in
                do {
                    try self.writeSync(Data(), timeoutMs: timeoutMs)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func readPacket(maxLength: Int, timeoutMs: UInt32 = 5000) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            ioQueue.async { [self] in
                do {
                    let result = try self.readSync(maxLength: maxLength, timeoutMs: timeoutMs)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Synchronous IOKit Lifecycle (Executed strictly on ioQueue)

    private func openSync(stageSync: (MTPConnectionStage) -> Void) throws {
        releaseAllResourcesSync()

        guard let (matchedIntfService, matchedInfo) = findTargetMTPInterfaceService() else {
            throw MTPError.deviceNotFound(deviceID: targetDeviceID)
        }
        self.interfaceService = matchedIntfService
        self.interfaceEntryID = matchedInfo.entryID

        // Step 1: Acquire and open parent USB device (when accessible via IOUSBDevice parent)
        var parentService: io_registry_entry_t = 0
        if IORegistryEntryGetParentEntry(matchedIntfService, kIOServicePlane, &parentService) == KERN_SUCCESS,
           parentService != 0 {
            self.deviceService = parentService

            var devPlugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
            var devScore: Int32 = 0
            let plugRes = IOCreatePlugInInterfaceForService(
                parentService,
                createIOUSBDeviceUserClientTypeID(),
                createIOCFPlugInInterfaceID(),
                &devPlugIn,
                &devScore
            )
            if plugRes == KERN_SUCCESS, let dPlug = devPlugIn, let dPlugVT = dPlug.pointee {
                self.devicePlugIn = dPlug

                var rawDevIntf: UnsafeMutableRawPointer?
                let queryRes = dPlugVT.pointee.QueryInterface(
                    dPlug,
                    kIOUSBDeviceInterfaceID500_bytes,
                    &rawDevIntf
                )
                if queryRes == KERN_SUCCESS, let rawDev = rawDevIntf {
                    let devIntf = rawDev.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceStruct500>.self)
                    self.deviceInterface = devIntf

                    let devOpenRes = devIntf.pointee.pointee.USBDeviceOpen(devIntf)
                    if devOpenRes == KERN_SUCCESS {
                        self.isDeviceOpen = true
                    } else if devOpenRes == kIOKitExclusiveAccess {
                        // Do not seize! If another non-MTP composite client (e.g. ADB) holds device-level handle
                        // or another app holds it exclusively, check whether interface access succeeds or reject cleanly.
                        // Release device interface handle before proceeding to avoid holding half-open state.
                        _ = devIntf.pointee.pointee.Release(devIntf)
                        self.deviceInterface = nil
                        _ = IODestroyPlugInInterface(dPlug)
                        self.devicePlugIn = nil
                    } else {
                        throw mapIOKitError(devOpenRes, operation: "USBDeviceOpen")
                    }
                }
            }
        }

        // Step 2: Open MTP interface COM plugin
        stageSync(.openingMTPInterface)

        var intfPlugIn: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var intfScore: Int32 = 0
        let intfPlugRes = IOCreatePlugInInterfaceForService(
            matchedIntfService,
            createIOUSBInterfaceUserClientTypeID(),
            createIOCFPlugInInterfaceID(),
            &intfPlugIn,
            &intfScore
        )
        guard intfPlugRes == KERN_SUCCESS, let iPlug = intfPlugIn, let iPlugVT = iPlug.pointee else {
            throw mapIOKitError(intfPlugRes, operation: "IOCreatePlugInInterfaceForService(MTPInterface)")
        }
        self.interfacePlugIn = iPlug

        var rawIntfPtr: UnsafeMutableRawPointer?
        let intfQueryRes = iPlugVT.pointee.QueryInterface(
            iPlug,
            kIOUSBInterfaceInterfaceID500_bytes,
            &rawIntfPtr
        )
        guard intfQueryRes == KERN_SUCCESS, let rawIntf = rawIntfPtr else {
            throw mapIOKitError(intfQueryRes, operation: "QueryInterface(IOUSBInterfaceInterface500)")
        }
        let usbIntf = rawIntf.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBInterfaceStruct500>.self)
        self.interfaceInterface = usbIntf

        // Step 3: Claim MTP interface (non-seizing) & inspect dynamic endpoints
        stageSync(.claimingInterface)

        let openIntfRes = usbIntf.pointee.pointee.USBInterfaceOpen(usbIntf)
        guard openIntfRes == KERN_SUCCESS else {
            throw mapIOKitError(openIntfRes, operation: "USBInterfaceOpen")
        }
        stateLock.lock()
        self.isInterfaceOpen = true
        stateLock.unlock()

        var numEndpoints: UInt8 = 0
        let numEpRes = usbIntf.pointee.pointee.GetNumEndpoints(usbIntf, &numEndpoints)
        guard numEpRes == KERN_SUCCESS, numEndpoints > 0 else {
            throw MTPError.endpointNotFound
        }

        var foundInPipe: UInt8 = 0
        var foundOutPipe: UInt8 = 0
        var foundIntPipe: UInt8?
        var foundInMaxPacket: UInt16 = 512
        var foundOutMaxPacket: UInt16 = 512

        for pipeRef in 1...numEndpoints {
            var direction: UInt8 = 0
            var number: UInt8 = 0
            var transferType: UInt8 = 0
            var maxPacketSize: UInt16 = 0
            var interval: UInt8 = 0

            let propRes = usbIntf.pointee.pointee.GetPipeProperties(
                usbIntf,
                pipeRef,
                &direction,
                &number,
                &transferType,
                &maxPacketSize,
                &interval
            )
            guard propRes == KERN_SUCCESS else { continue }

            if transferType == 2 { // Bulk
                if direction == 1 && foundInPipe == 0 {
                    foundInPipe = pipeRef
                    foundInMaxPacket = maxPacketSize > 0 ? maxPacketSize : 512
                } else if direction == 0 && foundOutPipe == 0 {
                    foundOutPipe = pipeRef
                    foundOutMaxPacket = maxPacketSize > 0 ? maxPacketSize : 512
                }
            } else if transferType == 3 && direction == 1 && foundIntPipe == nil {
                foundIntPipe = pipeRef
            }
        }

        guard foundInPipe != 0, foundOutPipe != 0 else {
            throw MTPError.endpointNotFound
        }

        stateLock.lock()
        self.bulkInPipe = foundInPipe
        self.bulkOutPipe = foundOutPipe
        self.interruptInPipe = foundIntPipe
        self._bulkInMaxPacketSize = foundInMaxPacket
        self._bulkOutMaxPacketSize = foundOutMaxPacket
        self._isConnected = true
        stateLock.unlock()

        startTerminationMonitoringSync(entryID: matchedInfo.entryID)
    }

    private func writeSync(_ data: Data, timeoutMs: UInt32) throws {
        stateLock.lock()
        let connected = _isConnected
        let openFlag = isInterfaceOpen
        let intfPtr = interfaceInterface
        let pipe = bulkOutPipe
        stateLock.unlock()

        guard connected, openFlag, let usbIntf = intfPtr, pipe != 0 else {
            throw MTPError.deviceDisconnected
        }

        var bytes = [UInt8](data)
        let count = UInt32(bytes.count)
        let kr: IOReturn = bytes.withUnsafeMutableBytes { rawBuf in
            usbIntf.pointee.pointee.WritePipeTO(
                usbIntf,
                pipe,
                rawBuf.baseAddress,
                count,
                timeoutMs,
                timeoutMs
            )
        }

        guard kr == KERN_SUCCESS else {
            throw mapIOKitError(kr, operation: "WritePipeTO")
        }
    }

    private func readSync(maxLength: Int, timeoutMs: UInt32) throws -> Data {
        stateLock.lock()
        let connected = _isConnected
        let openFlag = isInterfaceOpen
        let intfPtr = interfaceInterface
        let pipe = bulkInPipe
        stateLock.unlock()

        guard connected, openFlag, let usbIntf = intfPtr, pipe != 0 else {
            throw MTPError.deviceDisconnected
        }

        let capacity = max(512, maxLength)
        var buffer = [UInt8](repeating: 0, count: capacity)
        var readBytes = UInt32(capacity)

        let kr: IOReturn = buffer.withUnsafeMutableBytes { rawBuf in
            usbIntf.pointee.pointee.ReadPipeTO(
                usbIntf,
                pipe,
                rawBuf.baseAddress,
                &readBytes,
                timeoutMs,
                timeoutMs
            )
        }

        guard kr == KERN_SUCCESS else {
            throw mapIOKitError(kr, operation: "ReadPipeTO")
        }

        return Data(buffer[0..<Int(readBytes)])
    }

    /// Releases all COM and IOKit resources strictly in reverse acquisition order.
    /// Safe and idempotent across partial failures and repeated calls.
    private func releaseAllResourcesSync() {
        stopTerminationMonitoringSync()

        stateLock.lock()
        _isConnected = false
        let wasInterfaceOpen = isInterfaceOpen
        let intfPtr = interfaceInterface
        let intfPlug = interfacePlugIn
        let wasDeviceOpen = isDeviceOpen
        let devPtr = deviceInterface
        let devPlug = devicePlugIn
        let intfSvc = interfaceService
        let devSvc = deviceService

        isInterfaceOpen = false
        interfaceInterface = nil
        interfacePlugIn = nil
        isDeviceOpen = false
        deviceInterface = nil
        devicePlugIn = nil
        interfaceService = 0
        deviceService = 0
        interfaceEntryID = 0
        bulkInPipe = 0
        bulkOutPipe = 0
        interruptInPipe = nil
        stateLock.unlock()

        // Reverse order: interface close -> interface COM release -> interface plugin -> device close -> device COM release -> device plugin -> services
        if wasInterfaceOpen, let usbIntf = intfPtr {
            _ = usbIntf.pointee.pointee.USBInterfaceClose(usbIntf)
        }
        if let usbIntf = intfPtr {
            _ = usbIntf.pointee.pointee.Release(usbIntf)
        }
        if let plug = intfPlug {
            _ = IODestroyPlugInInterface(plug)
        }

        if wasDeviceOpen, let usbDev = devPtr {
            _ = usbDev.pointee.pointee.USBDeviceClose(usbDev)
        }
        if let usbDev = devPtr {
            _ = usbDev.pointee.pointee.Release(usbDev)
        }
        if let plug = devPlug {
            _ = IODestroyPlugInInterface(plug)
        }

        if intfSvc != 0 {
            IOObjectRelease(intfSvc)
        }
        if devSvc != 0 {
            IOObjectRelease(devSvc)
        }
    }

    // MARK: - Passive Registry Lookup & Termination Monitoring

    private func findTargetMTPInterfaceService() -> (io_service_t, MTPUSBInterfaceInfo)? {
        guard let matching = IOServiceMatching(kIOUSBInterfaceClassName) as? [String: Any] else {
            return nil
        }

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching as CFDictionary, &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        while case let service = IOIteratorNext(iter), service != 0 {
            if let info = MTPUSBInterfaceInfo.extract(from: service), info.isMTPCandidate {
                let candidateID = info.serialNumber.isEmpty
                    ? "USB-MTP-\(info.entryID)"
                    : info.serialNumber
                if candidateID == targetDeviceID {
                    return (service, info) // Caller owns `service`
                }
            }
            IOObjectRelease(service)
        }

        return nil
    }

    private func startTerminationMonitoringSync(entryID: UInt64) {
        stopTerminationMonitoringSync()
        guard entryID != 0,
              let port = IONotificationPortCreate(kIOMainPortDefault),
              let matching = IORegistryEntryIDMatching(entryID) else {
            return
        }

        IONotificationPortSetDispatchQueue(port, terminationQueue)

        var termIter: io_iterator_t = 0
        let kr = IOServiceAddMatchingNotification(
            port,
            kIOTerminatedNotification,
            matching,
            mtpActiveTransportTerminatedCallback,
            Unmanaged.passUnretained(self).toOpaque(),
            &termIter
        )

        guard kr == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            return
        }

        stateLock.lock()
        self.terminationPort = port
        self.terminationIterator = termIter
        stateLock.unlock()

        // Drain initial iterator to arm termination notifications
        handleTerminationIterator(termIter)
    }

    private func stopTerminationMonitoringSync() {
        stateLock.lock()
        let port = terminationPort
        let iter = terminationIterator
        terminationPort = nil
        terminationIterator = 0
        stateLock.unlock()

        if iter != 0 { IOObjectRelease(iter) }
        if let p = port { IONotificationPortDestroy(p) }
    }

    internal func handleTerminationIterator(_ iterator: io_iterator_t) {
        guard iterator != 0 else { return }
        var didTerminateTarget = false

        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var terminatedID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &terminatedID) == KERN_SUCCESS {
                stateLock.lock()
                if terminatedID == interfaceEntryID && interfaceEntryID != 0 {
                    didTerminateTarget = true
                }
                stateLock.unlock()
            }
        }

        if didTerminateTarget {
            stateLock.lock()
            _isConnected = false
            let callback = onUnexpectedDisconnect
            stateLock.unlock()

            Task {
                await self.close()
                await callback?()
            }
        }
    }

    private func mapIOKitError(_ kr: IOReturn, operation: String) -> MTPError {
        if kr == kIOKitExclusiveAccess {
            return .exclusiveAccess(operation: operation, code: kr)
        }
        if kr == kIOKitNoDevice || kr == kIOKitNotResponding {
            return .deviceDisconnected
        }
        if kr == kIOKitTimeout || kr == kIOKitUSBTransactionTimeout {
            return .timeout
        }
        return .usbError(operation: operation, code: kr)
    }

    deinit {
        releaseAllResourcesSync()
    }
}

// MARK: - Deterministic Mock USB Packet Transport for Tests

public final class MockMTPUSBPacketTransport: MTPUSBPacketTransportProtocol, @unchecked Sendable {
    private let lock = NSLock()

    public var bulkInMaxPacketSize: UInt16
    public var bulkOutMaxPacketSize: UInt16

    private var _isConnected: Bool = false
    private var _openCallCount: Int = 0
    private var _closeCallCount: Int = 0
    private var _zlpCount: Int = 0
    private var _writtenPackets: [Data] = []
    private var _readQueue: [Result<Data, Error>] = []
    private var _openFailureAtStage: (stage: MTPConnectionStage, error: Error)?
    private var _responder: (@Sendable (Data) -> [Data])?
    private var _onUnexpectedDisconnect: (@Sendable () async -> Void)?

    public var isConnected: Bool {
        get async {
            lock.withLock { _isConnected }
        }
    }

    public var openCallCount: Int {
        lock.withLock { _openCallCount }
    }

    public var closeCallCount: Int {
        lock.withLock { _closeCallCount }
    }

    public var zlpCount: Int {
        lock.withLock { _zlpCount }
    }

    public var writtenPackets: [Data] {
        lock.withLock { _writtenPackets }
    }

    public init(bulkInMaxPacketSize: UInt16 = 512, bulkOutMaxPacketSize: UInt16 = 512) {
        self.bulkInMaxPacketSize = bulkInMaxPacketSize
        self.bulkOutMaxPacketSize = bulkOutMaxPacketSize
    }

    public func setOpenFailure(at stage: MTPConnectionStage, error: Error) {
        lock.withLock { _openFailureAtStage = (stage, error) }
    }

    public func clearOpenFailure() {
        lock.withLock { _openFailureAtStage = nil }
    }

    public func enqueueReadChunks(_ chunks: [Data]) {
        lock.withLock {
            for c in chunks { _readQueue.append(.success(c)) }
        }
    }

    public func enqueueReadResult(_ result: Result<Data, Error>) {
        lock.withLock { _readQueue.append(result) }
    }

    public func setResponder(_ responder: @Sendable @escaping (Data) -> [Data]) {
        lock.withLock { _responder = responder }
    }

    public func resetTracking() {
        lock.withLock {
            _writtenPackets.removeAll()
            _readQueue.removeAll()
            _zlpCount = 0
        }
    }

    private func popDisconnectCallbackSync() -> (@Sendable () async -> Void)? {
        lock.withLock {
            _isConnected = false
            return _onUnexpectedDisconnect
        }
    }

    public func simulateUnexpectedDisconnect() async {
        let cb = popDisconnectCallbackSync()
        await cb?()
    }

    private func prepareOpenSync(onUnexpectedDisconnect: (@Sendable () async -> Void)?) -> (stage: MTPConnectionStage, error: Error)? {
        lock.withLock {
            _openCallCount += 1
            _onUnexpectedDisconnect = onUnexpectedDisconnect
            return _openFailureAtStage
        }
    }

    private func markConnectedSync() {
        lock.withLock { _isConnected = true }
    }

    public func open(
        onStageChange: (@Sendable (MTPConnectionStage) async -> Void)?,
        onUnexpectedDisconnect: (@Sendable () async -> Void)?
    ) async throws {
        let failure = prepareOpenSync(onUnexpectedDisconnect: onUnexpectedDisconnect)

        for stage in [MTPConnectionStage.openingUSBDevice, .openingMTPInterface, .claimingInterface] {
            await onStageChange?(stage)
            if let failure, failure.stage == stage {
                throw failure.error
            }
        }

        markConnectedSync()
    }

    public func close() async {
        lock.withLock {
            _isConnected = false
            _closeCallCount += 1
        }
    }

    public func write(_ data: Data, timeoutMs: UInt32) async throws {
        try lock.withLock {
            guard _isConnected else { throw MTPError.deviceDisconnected }
            _writtenPackets.append(data)
            if let responder = _responder {
                for chunk in responder(data) {
                    _readQueue.append(.success(chunk))
                }
            }
        }
    }

    public func sendZeroLengthPacket(timeoutMs: UInt32) async throws {
        try lock.withLock {
            guard _isConnected else { throw MTPError.deviceDisconnected }
            _zlpCount += 1
        }
    }

    public func readPacket(maxLength: Int, timeoutMs: UInt32) async throws -> Data {
        let result: Result<Data, Error> = try lock.withLock {
            guard _isConnected else { throw MTPError.deviceDisconnected }
            guard !_readQueue.isEmpty else { throw MTPError.timeout }
            return _readQueue.removeFirst()
        }
        return try result.get()
    }
}
