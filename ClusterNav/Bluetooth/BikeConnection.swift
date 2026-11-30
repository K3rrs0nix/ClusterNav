import CoreBluetooth
import Foundation
import Observation
import RideCore

struct DiscoveredBike: Identifiable, Equatable {
    let id: UUID
    var name: String
    var rssi: Int
}

struct GattCharacteristicInfo: Identifiable, Equatable {
    let id: String
    let serviceID: String
    let properties: CharacteristicProperties

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.serviceID == b.serviceID && a.properties == b.properties }
}

struct GattServiceInfo: Identifiable, Equatable {
    let id: String
    var characteristics: [GattCharacteristicInfo]
}

/// Results of console operations, reported back to the Bluetooth console.
enum ConsoleLinkEvent {
    /// The bike acknowledged (or rejected) an acknowledged write.
    case wrote(characteristic: String, error: String?)
    /// Handed to Bluetooth without any acknowledgement from the bike.
    case submitted(characteristic: String)
    case read(characteristic: String, bytes: [UInt8]?, error: String?)
    case explored([GattServiceInfo])
}

/// Owns the CoreBluetooth link to the cluster: bounded discovery, explicit bike
/// selection by peripheral identifier (never by name alone), characteristic
/// validation, state restoration and bounded reconnection. Every delegate callback
/// arrives on the main queue and is handled on the main actor.
@MainActor
@Observable
final class BikeConnection: NSObject {
    private(set) var state: BikeLinkState = .idle {
        didSet { if state != oldValue { onStateChange?(state) } }
    }
    @ObservationIgnored var onStateChange: ((BikeLinkState) -> Void)?
    private(set) var discovered: [DiscoveredBike] = []
    private(set) var rememberedBikeID: UUID?
    /// Filled by `exploreGatt()` for the Bluetooth console.
    private(set) var gattServices: [GattServiceInfo] = []
    @ObservationIgnored var onConsoleEvent: ((ConsoleLinkEvent) -> Void)?
    @ObservationIgnored private var exploring = false
    @ObservationIgnored private var router = WriteCompletionRouter()

    @ObservationIgnored private let coordinator: SessionCoordinator
    @ObservationIgnored private let clock: RideClock
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let policy = ReconnectPolicy()
    @ObservationIgnored private var central: CBCentralManager!
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var transport: CoreBluetoothClusterTransport?
    @ObservationIgnored private var pump: ClusterWritePump?
    @ObservationIgnored private var wantConnection = false
    @ObservationIgnored private var releasingLink = false
    @ObservationIgnored private var bikeAfterRelease: CBPeripheral?
    @ObservationIgnored private var scanTimeout: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var discoveryTimeout: Task<Void, Never>?
    @ObservationIgnored private var lifecycle = BikeLinkLifecycle()

    static let restoreIdentifier = "com.n250ride.cluster-central"
    private static let rememberedKey = "rememberedBikeID"
    private static let scanDuration: Duration = .seconds(10)
    private static let connectTimeout: Duration = .seconds(15)
    private static let discoveryLimit: Duration = .seconds(15)

    private let serviceUUID = CBUUID(string: ClusterGATT.service)
    private let navigationUUID = CBUUID(string: ClusterGATT.navigation)
    private let statusUUID = CBUUID(string: ClusterGATT.generalStatus)
    /// Button channel (read-only on Pulsar clusters); discovered up front for the console.
    private let controlUUID = CBUUID(string: "0A10676E-6972-6565-6E69-676E4543544F")

    init(coordinator: SessionCoordinator, clock: RideClock, defaults: UserDefaults = .standard, startRadio: Bool = true) {
        self.coordinator = coordinator
        self.clock = clock
        self.defaults = defaults
        rememberedBikeID = defaults.string(forKey: Self.rememberedKey).flatMap(UUID.init(uuidString:))
        super.init()
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: true]
        #if os(iOS)
        options[CBCentralManagerOptionRestoreIdentifierKey] = Self.restoreIdentifier
        #endif
        if startRadio { central = CBCentralManager(delegate: self, queue: .main, options: options) }
        coordinator.onWriteEvent = { [weak self] event in
            switch event {
            case .unhealthy, .timedOut:
                // A timed-out acknowledged write leaves the link's ordering unknown:
                // retire it and start clean (the new link clears before anything else).
                self?.dropLinkForReconnect()
            default:
                break
            }
        }
    }

    // MARK: User actions

    /// Foreground-only bounded scan. The custom service may not be advertised, so
    /// the scan is unfiltered; nothing connects until the rider picks a bike.
    func scan() {
        guard let central, central.state == .poweredOn else { return }
        discovered = central.retrieveConnectedPeripherals(withServices: [serviceUUID])
            .map { DiscoveredBike(id: $0.identifier, name: $0.name ?? "Connected device", rssi: 0) }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        state = .scanning
        scanTimeout?.cancel()
        scanTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.scanDuration)
            guard !Task.isCancelled else { return }
            self?.stopScan()
        }
    }

    func stopScan() {
        scanTimeout?.cancel()
        if central?.isScanning == true { central.stopScan() }
        if state == .scanning { state = .idle }
    }

    func select(_ bike: DiscoveredBike) {
        rememberedBikeID = bike.id
        defaults.set(bike.id.uuidString, forKey: Self.rememberedKey)
        stopScan()
        connectRemembered()
    }

    func connectRemembered() {
        guard let id = rememberedBikeID, releasingLink || !lifecycle.isCurrent(id), let central, central.state == .poweredOn,
              let target = central.retrievePeripherals(withIdentifiers: [id]).first else { return }
        lifecycle.resetRetryBudget()
        if releasingLink || (peripheral.map { lifecycle.isCurrent($0.identifier) } ?? false) {
            releaseLink(thenConnect: target)
        } else {
            wantConnection = true
            connect(target)
        }
    }

    func disconnect() {
        releaseLink(thenConnect: nil)
    }

    var linkEpoch: Int { lifecycle.epoch }

    /// Clears the remembered bike; the rider must scan and pick again.
    func forgetBike() {
        disconnect()
        rememberedBikeID = nil
        defaults.removeObject(forKey: Self.rememberedKey)
    }

    /// Keep the old link alive just long enough for its final stop write. A
    /// second user action supersedes the queued destination without restarting the drain.
    private func releaseLink(thenConnect target: CBPeripheral?) {
        wantConnection = target != nil
        bikeAfterRelease = target
        retryTask?.cancel()
        guard !releasingLink else { return }
        guard state.isReady, pump != nil, central == nil || peripheral?.state == .connected else { return finishLinkRelease() }
        releasingLink = true
        coordinator.clearForLinkRelease { [weak self] in self?.finishLinkRelease() }
    }

    private func finishLinkRelease(cancelPeripheral: Bool = true) {
        releasingLink = false
        let next = bikeAfterRelease
        bikeAfterRelease = nil
        if let old = peripheral, lifecycle.isCurrent(old.identifier) {
            tearDownLink()
            old.delegate = nil
            if cancelPeripheral { central.cancelPeripheralConnection(old) }
        } else if pump != nil {
            tearDownLink()
        }
        if let next, central?.state == .poweredOn { connect(next) }
        else { state = .idle }
    }

    // MARK: Bluetooth console (parked bike only; the console enforces when)

    /// Texas Instruments firmware-update families seen on Pulsar clusters: OAD image
    /// transfer and control (F000FFC_) and OAD reset (F000FFD_). Never written to,
    /// because a bad write could brick the dashboard.
    static func isBlocked(_ characteristic: String) -> Bool {
        let id = characteristic.uppercased()
        return id.hasPrefix("F000FFC") || id.hasPrefix("F000FFD")
    }

    /// Also refuses any characteristic inside a firmware-update service, whatever its own UUID.
    static func isBlocked(_ characteristic: String, service: String) -> Bool {
        isBlocked(characteristic) || isBlocked(service)
    }

    func exploreGatt() {
        guard !releasingLink, state.isReady, let peripheral else { return }
        exploring = true
        peripheral.discoverServices(nil)
    }

    /// Writes raw bytes; returns a reason when refused. Navigation frames go through
    /// the session (so they are held and cleared like test frames), and the status
    /// channel only while the app is not sending its own status packets.
    func rawWrite(_ bytes: [UInt8], to uuid: String, withResponse: Bool) -> String? {
        guard !releasingLink else { return "The bike is disconnecting." }
        guard state.isReady, let peripheral else { return "Bike not connected." }
        guard !Self.isBlocked(uuid) else { return "Blocked: firmware-update service." }
        guard uuid.uppercased() != ClusterGATT.navigation else { return "Use the navigation frame sender for this channel." }
        if uuid.uppercased() == ClusterGATT.generalStatus, coordinator.statusProfile != nil, !coordinator.statusPaused {
            return "Set Status packet to Off in Diagnostics first, so the app's own packets don't interfere."
        }
        guard let characteristic = characteristic(uuid) else { return "Channel not found. Explore services first." }
        if let service = characteristic.service, Self.isBlocked(uuid, service: service.uuid.uuidString) {
            return "Blocked: firmware-update service."
        }
        let type: CBCharacteristicWriteType = withResponse ? .withResponse : .withoutResponse
        let canWrite = withResponse ? characteristic.properties.contains(.write)
                                    : characteristic.properties.contains(.writeWithoutResponse)
        guard canWrite else { return "This channel doesn't accept \(withResponse ? "acknowledged" : "unacknowledged") writes." }
        let maximum = peripheral.maximumWriteValueLength(for: type)
        guard bytes.count <= maximum else { return "Too long: \(bytes.count) bytes, the bike accepts at most \(maximum)." }
        if withResponse {
            guard case .success(let id) = router.beginRaw(characteristic.uuid.uuidString,
                                                         pumpBusyOn: pump?.inFlightChannel) else {
                return "The app's own write on this channel is still waiting for the bike. Try again in a moment."
            }
            watchRawWrite(id, on: peripheral.identifier)
        } else {
            guard peripheral.canSendWriteWithoutResponse else {
                return "Bluetooth is busy sending. Try again in a moment."
            }
        }
        peripheral.writeValue(Data(bytes), for: characteristic, type: type)
        if !withResponse { onConsoleEvent?(.submitted(characteristic: uuid)) }
        return nil
    }

    /// A raw write the bike never answers leaves the link's answer order unknown and
    /// holds its channel: after the same 3 s as the app's own writes, the link is retired.
    private func watchRawWrite(_ id: Int, on target: UUID) {
        let epoch = lifecycle.epoch
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !self.releasingLink, self.lifecycle.owns(target, epoch: epoch), self.router.isPending(id) else { return }
            self.onConsoleEvent?(.wrote(characteristic: "-", error: "No answer from the bike in 3 s; reconnecting."))
            self.dropLinkForReconnect()
        }
    }

    func rawRead(_ uuid: String) -> String? {
        guard !releasingLink else { return "The bike is disconnecting." }
        guard state.isReady, let peripheral else { return "Bike not connected." }
        guard let characteristic = characteristic(uuid) else { return "Channel not found. Explore services first." }
        guard characteristic.properties.contains(.read) else { return "This channel can't be read." }
        peripheral.readValue(for: characteristic)
        return nil
    }

    private func characteristic(_ uuid: String) -> CBCharacteristic? {
        let wanted = CBUUID(string: uuid)
        return peripheral?.services?.lazy.compactMap { $0.characteristics?.first { $0.uuid == wanted } }.first
    }

    private func recordGatt() {
        let services = peripheral?.services ?? []
        gattServices = services.map { service in
            GattServiceInfo(id: service.uuid.uuidString, characteristics: (service.characteristics ?? []).map {
                GattCharacteristicInfo(id: $0.uuid.uuidString, serviceID: service.uuid.uuidString,
                                       properties: Self.properties($0.properties))
            })
        }
        if exploring, !services.isEmpty, services.allSatisfy({ $0.characteristics != nil }) {
            exploring = false
            onConsoleEvent?(.explored(gattServices))
        }
    }

    private func connect(_ target: CBPeripheral) {
        guard !lifecycle.isCurrent(target.identifier) else { return }
        let (epoch, _) = lifecycle.begin(target.identifier)
        peripheral = target
        target.delegate = self
        retryTask?.cancel()
        if target.state == .connected { return discoverLink(target) }
        state = lifecycle.retryAttempt == 0 ? .connecting : .reconnecting(attempt: lifecycle.retryAttempt)
        central.connect(target, options: nil)
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: Self.connectTimeout)
            guard !Task.isCancelled, let self, self.lifecycle.owns(target.identifier, epoch: epoch),
                  target.state != .connected else { return }
            self.endFailedLink(.interrupted, cancelPeripheral: true)
        }
    }

    private func discoverLink(_ target: CBPeripheral) {
        retryTask?.cancel()
        state = .discovering
        startDiscoveryTimeout(for: target)
        target.discoverServices([serviceUUID])
    }

    private func startDiscoveryTimeout(for target: CBPeripheral) {
        let epoch = lifecycle.epoch
        discoveryTimeout?.cancel()
        discoveryTimeout = Task { [weak self] in
            try? await Task.sleep(for: Self.discoveryLimit)
            guard !Task.isCancelled, let self, self.lifecycle.owns(target.identifier, epoch: epoch),
                  self.state == .discovering else { return }
            self.endFailedLink(.interrupted, cancelPeripheral: true)
        }
    }

    private func endFailedLink(_ reason: BikeLinkLifecycle.EndReason, cancelPeripheral: Bool) {
        guard let target = peripheral,
              let action = lifecycle.end(target.identifier, reason: reason, retryWith: wantConnection ? policy : nil)
        else { return }
        // Retire before requesting a cancel. Its callback must not own teardown or retry.
        tearDownLink(retire: false)
        target.delegate = nil
        retryTask?.cancel()
        if cancelPeripheral { central.cancelPeripheralConnection(target) }
        switch action {
        case .fail(let failure):
            wantConnection = false
            state = .failed(failure)
        case .retry(let attempt, let delay):
            state = .reconnecting(attempt: attempt)
            let epoch = lifecycle.epoch
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, self.wantConnection,
                      self.lifecycle.owns(target.identifier, epoch: epoch) else { return }
                self.connect(target)
            }
        }
    }

    private func dropLinkForReconnect() {
        guard !releasingLink else { return }
        endFailedLink(.interrupted, cancelPeripheral: true)
    }

    private func tearDownLink(retire: Bool = true) {
        discoveryTimeout?.cancel()
        if retire { lifecycle.retire() }
        exploring = false
        router.reset()
        gattServices = []
        coordinator.linkLost()
        pump = nil
        transport = nil
    }

    private func linkValidated(_ info: ClusterLinkInfo, navigation: CBCharacteristic, status: CBCharacteristic?) {
        guard let peripheral, lifecycle.validated(peripheral.identifier, epoch: lifecycle.epoch) else { return }
        retryTask?.cancel()
        discoveryTimeout?.cancel()
        lifecycle.resetRetryBudget()
        let transport = CoreBluetoothClusterTransport(peripheral: peripheral, navigation: navigation, status: status)
        self.transport = transport
        installValidatedLink(transport, info: info)
    }

    /// The write side of a validated link. Tests supply a recording transport here without starting the radio.
    @discardableResult
    func installValidatedLink(_ transport: ClusterWriteTransport, info: ClusterLinkInfo) -> ClusterWritePump {
        let pump = ClusterWritePump(transport: transport, clock: clock, link: info)
        pump.isChannelHeld = { [weak self] channel in self?.router.holds(channel) ?? false }
        self.pump = pump
        state = .ready(info)
        coordinator.linkReady(pump)
        return pump
    }

    private func handleStateChange() {
        switch central.state {
        case .poweredOn:
            if case .unavailable = state { state = .idle }
            if wantConnection || peripheral == nil { connectRemembered() }
        case .poweredOff:
            if releasingLink { finishLinkRelease(cancelPeripheral: false) } else { tearDownLink() }
            state = .unavailable(.poweredOff)
        case .unauthorized:
            state = .unavailable(.unauthorized)
        case .unsupported:
            state = .unavailable(.unsupported)
        case .resetting:
            if releasingLink { finishLinkRelease(cancelPeripheral: false) } else { tearDownLink() }
            state = .unavailable(.resetting)
        default:
            break
        }
    }
}

extension BikeConnection: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated { handleStateChange() }
    }

    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first
        let id = restored?.identifier
        MainActor.assumeIsolated {
            guard let id, id == rememberedBikeID,
                  let target = self.central.retrievePeripherals(withIdentifiers: [id]).first else { return }
            wantConnection = true
            peripheral = target
            target.delegate = self
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let id = peripheral.identifier
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let rssi = RSSI.intValue
        MainActor.assumeIsolated {
            guard let name, !name.isEmpty else { return }
            if let index = discovered.firstIndex(where: { $0.id == id }) {
                discovered[index].rssi = rssi
            } else {
                discovered.append(DiscoveredBike(id: id, name: name, rssi: rssi))
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            guard let current = self.peripheral, current.identifier == id, lifecycle.isCurrent(id),
                  state != .discovering, !state.isReady else { return }
            discoverLink(current)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == id, lifecycle.isCurrent(id) else { return }
            endFailedLink(.interrupted, cancelPeripheral: false)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == id, lifecycle.isCurrent(id) else { return }
            if releasingLink {
                finishLinkRelease(cancelPeripheral: false)
            } else {
                endFailedLink(.interrupted, cancelPeripheral: false)
            }
        }
    }
}

extension BikeConnection: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let id = peripheral.identifier
        let failed = error != nil
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == id, lifecycle.isCurrent(id) else { return }
            // Once the link is up, discovery only serves the console's service list.
            if state.isReady {
                guard !failed, !releasingLink else { return }
                for service in self.peripheral?.services ?? [] {
                    self.peripheral?.discoverCharacteristics(nil, for: service)
                }
                recordGatt()
                return
            }
            guard state == .discovering else { return }
            guard !failed else { return endFailedLink(.interrupted, cancelPeripheral: true) }
            guard let service = self.peripheral?.services?.first(where: { $0.uuid == serviceUUID }) else {
                return endFailedLink(.incompatible(.serviceNotFound), cancelPeripheral: true)
            }
            self.peripheral?.discoverCharacteristics([navigationUUID, statusUUID, controlUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        let id = peripheral.identifier
        let serviceID = service.uuid.uuidString
        let failed = error != nil
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == id, lifecycle.isCurrent(id) else { return }
            if state.isReady {
                if !failed, !releasingLink { recordGatt() }
                return
            }
            guard state == .discovering, serviceID == ClusterGATT.service else { return }
            guard !failed else { return endFailedLink(.interrupted, cancelPeripheral: true) }
            guard let current = self.peripheral,
                  let clusterService = current.services?.first(where: { $0.uuid == serviceUUID }) else { return }
            let characteristics = clusterService.characteristics ?? []
            let navigation = characteristics.first { $0.uuid == navigationUUID }
            let status = characteristics.first { $0.uuid == statusUUID }
            let result = ClusterGATT.validate(
                serviceFound: true,
                navigation: navigation.map { Self.properties($0.properties) },
                status: status.map { Self.properties($0.properties) },
                maximumWriteLength: { mode in
                    current.maximumWriteValueLength(for: mode == .withResponse ? .withResponse : .withoutResponse)
                }
            )
            switch result {
            case .success(let info):
                if let navigation { linkValidated(info, navigation: navigation, status: status) }
            case .failure(let failure):
                endFailedLink(.incompatible(failure), cancelPeripheral: true)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        let uuid = characteristic.uuid.uuidString.uppercased()
        let id = peripheral.identifier
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            // Only the current bike's answers count; anything else belongs to a link that's gone.
            guard self.peripheral?.identifier == id, lifecycle.isCurrent(id) else { return }
            switch router.complete(uuid) {
            case .raw:
                onConsoleEvent?(.wrote(characteristic: uuid, error: message))
                pump?.channelReleased()
            case .pump(let channel):
                pump?.didCompleteWrite(on: channel, success: message == nil)
            case .none:
                break
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        let uuid = characteristic.uuid.uuidString
        let id = peripheral.identifier
        let bytes = characteristic.value.map { [UInt8]($0) }
        let message = error?.localizedDescription
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == id, lifecycle.isCurrent(id) else { return }
            onConsoleEvent?(.read(characteristic: uuid, bytes: bytes, error: message))
        }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        let id = peripheral.identifier
        MainActor.assumeIsolated {
            guard self.peripheral?.identifier == id, lifecycle.isCurrent(id) else { return }
            pump?.transportReadyForWriteWithoutResponse()
        }
    }

    private static func properties(_ p: CBCharacteristicProperties) -> CharacteristicProperties {
        var result: CharacteristicProperties = []
        if p.contains(.read) { result.insert(.read) }
        if p.contains(.write) { result.insert(.write) }
        if p.contains(.writeWithoutResponse) { result.insert(.writeWithoutResponse) }
        if p.contains(.notify) { result.insert(.notify) }
        return result
    }
}

/// Bridges the RideCore write pump to one connected peripheral.
final class CoreBluetoothClusterTransport: ClusterWriteTransport {
    private let peripheral: CBPeripheral
    private let navigation: CBCharacteristic
    private let status: CBCharacteristic?

    init(peripheral: CBPeripheral, navigation: CBCharacteristic, status: CBCharacteristic?) {
        self.peripheral = peripheral
        self.navigation = navigation
        self.status = status
    }

    func maximumWriteLength(for mode: WriteMode) -> Int {
        peripheral.maximumWriteValueLength(for: mode == .withResponse ? .withResponse : .withoutResponse)
    }

    var canSendWriteWithoutResponse: Bool { peripheral.canSendWriteWithoutResponse }

    func write(_ bytes: [UInt8], to channel: ClusterChannel, mode: WriteMode) {
        guard let characteristic = channel == .navigation ? navigation : status else { return }
        peripheral.writeValue(Data(bytes), for: characteristic, type: mode == .withResponse ? .withResponse : .withoutResponse)
    }
}
