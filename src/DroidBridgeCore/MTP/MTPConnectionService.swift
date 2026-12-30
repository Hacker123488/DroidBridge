import Foundation

/// Serialized connection and PTP session lifecycle manager for physical and mocked MTP devices.
/// Coordinates explicit USB opening, PTP session establishment, device info retrieval,
/// storage enumeration, and deterministic resource teardown.
public actor MTPConnectionService {
    public typealias TransportFactory = @Sendable (String) -> any MTPUSBPacketTransportProtocol

    private let transportFactory: TransportFactory
    private var activeTransport: (any MTPUSBPacketTransportProtocol)?
    private var activeSession: PTPSessionEngine?
    private var connectedDeviceID: String?
    private var isConnecting: Bool = false
    private var connectionGeneration: UInt64 = 0

    public private(set) var stage: MTPConnectionStage = .disconnected
    public private(set) var sessionData: MTPDeviceSessionData?

    public init(transportFactory: @escaping TransportFactory = { deviceID in
        IOKitMTPUSBTransport(deviceID: deviceID)
    }) {
        self.transportFactory = transportFactory
    }

    public func currentDeviceID() -> String? {
        connectedDeviceID
    }

    /// Connects explicitly to the given MTP device ID, opens its USB interface,
    /// establishes a PTP session, reads DeviceInfo, and enumerates all storage volumes.
    public func connect(
        deviceID: String,
        onStageChange: (@Sendable (MTPConnectionStage) async -> Void)? = nil,
        onUnexpectedDisconnect: (@Sendable (String) async -> Void)? = nil
    ) async throws -> MTPDeviceSessionData {
        guard !isConnecting else {
            throw MTPError.connectionInProgress
        }

        if connectedDeviceID == deviceID,
           let existingData = sessionData,
           let transport = activeTransport,
           await transport.isConnected {
            return existingData
        }

        // Cleanly tear down any previous session before establishing a new connection
        if activeTransport != nil || connectedDeviceID != nil {
            await performDisconnectInternal()
        }

        isConnecting = true
        connectionGeneration &+= 1
        let gen = connectionGeneration
        defer { isConnecting = false }

        let reportStage: @Sendable (MTPConnectionStage) async -> Void = { [weak self] newStage in
            await self?.updateStageIfGenerationMatches(newStage, generation: gen)
            await onStageChange?(newStage)
        }

        let transport = transportFactory(deviceID)
        self.activeTransport = transport
        self.connectedDeviceID = deviceID
        self.sessionData = nil

        do {
            try await transport.open(
                onStageChange: { newStage in
                    await reportStage(newStage)
                },
                onUnexpectedDisconnect: { [weak self] in
                    await self?.handleUnexpectedTransportDisconnect(
                        deviceID: deviceID,
                        generation: gen,
                        notify: onUnexpectedDisconnect
                    )
                }
            )

            guard connectionGeneration == gen else {
                throw MTPError.deviceDisconnected
            }

            let engine = PTPSessionEngine(transport: transport)
            self.activeSession = engine

            await reportStage(.openingPTPSession)
            try await engine.openSession()
            guard connectionGeneration == gen else { throw MTPError.deviceDisconnected }

            await reportStage(.readingDeviceInfo)
            let deviceInfo = try await engine.getDeviceInfo()
            guard connectionGeneration == gen else { throw MTPError.deviceDisconnected }

            await reportStage(.discoveringStorage)
            let storageIDs = try await engine.getStorageIDs()
            guard connectionGeneration == gen else { throw MTPError.deviceDisconnected }

            var storages: [MTPStorageInfo] = []
            storages.reserveCapacity(storageIDs.count)
            for sid in storageIDs {
                let info = try await engine.getStorageInfo(storageID: sid)
                guard connectionGeneration == gen else { throw MTPError.deviceDisconnected }
                storages.append(info)
            }

            let data = MTPDeviceSessionData(
                deviceID: deviceID,
                deviceInfo: deviceInfo,
                storages: storages
            )
            self.sessionData = data
            await reportStage(.connected)
            return data
        } catch {
            // Best-effort close session & deterministic release of all USB resources on any failure
            if let engine = self.activeSession {
                try? await engine.closeSession(timeoutMs: 1000)
            }
            await transport.close()

            if connectionGeneration == gen {
                self.activeSession = nil
                self.activeTransport = nil
                self.connectedDeviceID = nil
                self.sessionData = nil

                let failedStage = MTPConnectionStage.failed(error.localizedDescription)
                await reportStage(failedStage)
            }
            throw error
        }
    }

    /// Cleanly and idempotently closes the PTP session and releases all USB resources.
    public func disconnect(
        onStageChange: (@Sendable (MTPConnectionStage) async -> Void)? = nil
    ) async {
        connectionGeneration &+= 1
        await performDisconnectInternal()
        await onStageChange?(.disconnected)
    }

    private func performDisconnectInternal() async {
        let engine = activeSession
        let transport = activeTransport

        activeSession = nil
        activeTransport = nil
        connectedDeviceID = nil
        sessionData = nil
        stage = .disconnected

        if let engine, let transport, await transport.isConnected {
            try? await engine.closeSession(timeoutMs: 1500)
        }
        if let transport {
            await transport.close()
        }
    }

    private func updateStageIfGenerationMatches(_ newStage: MTPConnectionStage, generation: UInt64) {
        guard connectionGeneration == generation else { return }
        self.stage = newStage
    }

    private func handleUnexpectedTransportDisconnect(
        deviceID: String,
        generation: UInt64,
        notify: (@Sendable (String) async -> Void)?
    ) async {
        guard connectionGeneration == generation, connectedDeviceID == deviceID else { return }
        let transport = activeTransport
        activeSession = nil
        activeTransport = nil
        connectedDeviceID = nil
        sessionData = nil
        stage = .failed(MTPError.deviceDisconnected.localizedDescription)
        if let transport {
            await transport.close()
        }
        await notify?(deviceID)
    }
}
