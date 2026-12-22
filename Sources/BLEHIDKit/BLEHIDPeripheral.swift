import CoreBluetooth
import Foundation

/// Minimal BLE HID-over-GATT peripheral (relative mouse + keyboard + consumer
/// controls) so an iOS 16 iPhone can be controlled after pairing the Mac as a
/// Bluetooth mouse/keyboard via AssistiveTouch.
///
/// CoreBluetooth calls and all GATT state live on a private serial queue.
public final class BLEHIDPeripheral: NSObject, CBPeripheralManagerDelegate, @unchecked Sendable {
    public struct Status: Sendable {
        public let name: String
        public let state: String
        public let advertising: Bool
        public let subscribed: Bool
        public let reports: [String]
    }

    public let localName: String
    private let queue = DispatchQueue(label: "mirrorue.ble-hid-peripheral", qos: .userInteractive)

    private var manager: CBPeripheralManager?
    private var published = false
    private var stateDescription = "starting"
    private var advertising = false

    private var servicesToAdd: [CBMutableService] = []
    private var serviceBeingAdded: CBMutableService?

    private var inputs: [HIDReportID: CBMutableCharacteristic] = [:]
    private var reportIDs: [ObjectIdentifier: HIDReportID] = [:]
    private var reportMaps: [ObjectIdentifier: [UInt8]] = [:]
    private var staticValues: [ObjectIdentifier: Data] = [:]
    private var keyboardOutput: CBMutableCharacteristic?
    private var batteryLevel: CBMutableCharacteristic?
    private var serviceChanged: CBMutableCharacteristic?

    private var subscribedIDs = Set<HIDReportID>()
    private var pendingReports: [(id: HIDReportID, payload: [UInt8])] = []

    public init(name: String? = nil) {
        let envName = ProcessInfo.processInfo.environment["MIRRORUE_BLE_NAME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.localName = (name ?? envName).flatMap { $0.isEmpty ? nil : $0 } ?? "MirrorUE"
        super.init()
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, self.manager == nil else { return }
            self.manager = CBPeripheralManager(delegate: self, queue: self.queue)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.manager?.stopAdvertising()
            self.manager?.removeAllServices()
            self.manager = nil
            self.published = false
            self.advertising = false
            self.servicesToAdd.removeAll()
            self.serviceBeingAdded = nil
            self.inputs.removeAll()
            self.reportIDs.removeAll()
            self.reportMaps.removeAll()
            self.staticValues.removeAll()
            self.subscribedIDs.removeAll()
            self.pendingReports.removeAll()
            self.keyboardOutput = nil
            self.batteryLevel = nil
            self.serviceChanged = nil
            self.stateDescription = "stopped"
        }
    }

    public var status: Status {
        queue.sync {
            Status(
                name: localName,
                state: stateDescription,
                advertising: advertising,
                subscribed: !subscribedIDs.isEmpty,
                reports: subscribedIDs.map(Self.reportName).sorted()
            )
        }
    }

    // MARK: Reports

    public func sendMouse(buttons: UInt8, dx: Int, dy: Int, wheel: Int = 0) {
        enqueue(.relativeMouse, HIDReportPayload.relativeMouse(buttons: buttons, dx: dx, dy: dy, wheel: wheel))
    }

    public func sendKeyboard(modifiers: UInt8, keys: [UInt8]) {
        enqueue(.keyboard, HIDReportPayload.keyboard(modifiers: modifiers, keys: keys))
    }

    public func sendConsumer(_ usage: UInt16) {
        enqueue(.consumer, HIDReportPayload.consumer(usage))
    }

    private func enqueue(_ id: HIDReportID, _ payload: [UInt8]) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.subscribedIDs.contains(id) else { return }
            self.pendingReports.append((id, payload))
            if self.pendingReports.count > 256 {
                self.pendingReports.removeFirst(self.pendingReports.count - 256)
            }
            self.drainReports()
        }
    }

    private func drainReports() {
        guard let manager, manager.state == .poweredOn else { return }
        while let first = pendingReports.first {
            guard let characteristic = inputs[first.id] else {
                pendingReports.removeFirst()
                continue
            }
            if manager.updateValue(Data(first.payload), for: characteristic, onSubscribedCentrals: nil) {
                pendingReports.removeFirst()
            } else {
                break
            }
        }
    }

    // MARK: GATT database

    private static func sig(_ short: String) -> CBUUID {
        CBUUID(string: "0000\(short)-0000-1000-8000-00805F9B34FB")
    }

    private static func reportName(_ id: HIDReportID) -> String {
        switch id {
        case .keyboard: return "keyboard"
        case .relativeMouse: return "relativeMouse"
        case .consumer: return "consumer"
        }
    }

    private func buildServices() -> [CBMutableService] {
        reportMaps.removeAll()
        reportIDs.removeAll()
        staticValues.removeAll()
        inputs.removeAll()
        return [makeGenericAttributeService(),
                makeHIDService(reports: HIDReportMap.primaryReports),
                makeDeviceInformationService(),
                makeBatteryService()]
    }

    private func makeGenericAttributeService() -> CBMutableService {
        let characteristic = CBMutableCharacteristic(
            type: CBUUID(string: "2A05"),
            properties: [.indicate],
            value: nil,
            permissions: [.readable]
        )
        serviceChanged = characteristic
        let service = CBMutableService(type: Self.sig("1801"), primary: true)
        service.characteristics = [characteristic]
        return service
    }

    private func makeHIDService(reports: [HIDReportID]) -> CBMutableService {
        let info = CBMutableCharacteristic(
            type: CBUUID(string: "2A4A"),
            properties: [.read],
            value: Data([0x11, 0x01, 0x00, 0x02]),
            permissions: [.readable]
        )
        staticValues[ObjectIdentifier(info)] = Data([0x11, 0x01, 0x00, 0x02])

        let reportMap = CBMutableCharacteristic(
            type: CBUUID(string: "2A4B"),
            properties: [.read],
            value: nil,
            permissions: [.readEncryptionRequired]
        )
        reportMaps[ObjectIdentifier(reportMap)] = HIDReportMap.descriptor(for: reports)

        let control = CBMutableCharacteristic(
            type: CBUUID(string: "2A4C"),
            properties: [.writeWithoutResponse],
            value: nil,
            permissions: [.writeEncryptionRequired]
        )

        let protocolMode = CBMutableCharacteristic(
            type: CBUUID(string: "2A4E"),
            properties: [.read, .writeWithoutResponse],
            value: nil,
            permissions: [.readable, .writeable]
        )

        var characteristics: [CBMutableCharacteristic] = [info, reportMap, control, protocolMode]
        for id in reports {
            let report = CBMutableCharacteristic(
                type: CBUUID(string: "2A4D"),
                properties: [.read, .notify],
                value: nil,
                permissions: [.readEncryptionRequired]
            )
            report.descriptors = [
                CBMutableDescriptor(type: CBUUID(string: "2908"), value: Data([id.rawValue, 1]))
            ]
            inputs[id] = report
            reportIDs[ObjectIdentifier(report)] = id
            characteristics.append(report)
        }
        if reports.contains(.keyboard) {
            let output = CBMutableCharacteristic(
                type: CBUUID(string: "2A4D"),
                properties: [.read, .write, .writeWithoutResponse],
                value: nil,
                permissions: [.readEncryptionRequired, .writeEncryptionRequired]
            )
            output.descriptors = [
                CBMutableDescriptor(type: CBUUID(string: "2908"), value: Data([HIDReportID.keyboard.rawValue, 2]))
            ]
            keyboardOutput = output
            characteristics.append(output)
        }

        let service = CBMutableService(type: Self.sig("1812"), primary: true)
        service.characteristics = characteristics
        return service
    }

    private func makeDeviceInformationService() -> CBMutableService {
        let manufacturer = CBMutableCharacteristic(
            type: CBUUID(string: "2A29"),
            properties: [.read],
            value: Data("MirrorUE".utf8),
            permissions: [.readable]
        )
        staticValues[ObjectIdentifier(manufacturer)] = Data("MirrorUE".utf8)
        let pnp = CBMutableCharacteristic(
            type: CBUUID(string: "2A50"),
            properties: [.read],
            value: Data([0x02, 0xFF, 0xFF, 0x00, 0x01, 0x00, 0x01]),
            permissions: [.readable]
        )
        staticValues[ObjectIdentifier(pnp)] = Data([0x02, 0xFF, 0xFF, 0x00, 0x01, 0x00, 0x01])
        let service = CBMutableService(type: Self.sig("180A"), primary: true)
        service.characteristics = [manufacturer, pnp]
        return service
    }

    private func makeBatteryService() -> CBMutableService {
        let level = CBMutableCharacteristic(
            type: CBUUID(string: "2A19"),
            properties: [.read, .notify],
            value: nil,
            permissions: [.readable]
        )
        batteryLevel = level
        let service = CBMutableService(type: Self.sig("180F"), primary: true)
        service.characteristics = [level]
        return service
    }

    private func addNextService() {
        guard let manager, manager.state == .poweredOn else { return }
        guard !servicesToAdd.isEmpty else {
            published = true
            advertise()
            return
        }
        let service = servicesToAdd.removeFirst()
        serviceBeingAdded = service
        manager.add(service)
    }

    private func advertise() {
        guard let manager, manager.state == .poweredOn, published, !manager.isAdvertising else { return }
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: localName,
            CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: "1812")],
        ])
    }

    private func resetState() {
        subscribedIDs.removeAll()
        pendingReports.removeAll()
        reportIDs.removeAll()
        reportMaps.removeAll()
        staticValues.removeAll()
        inputs.removeAll()
        servicesToAdd.removeAll()
        serviceBeingAdded = nil
        keyboardOutput = nil
        batteryLevel = nil
        serviceChanged = nil
        published = false
        advertising = false
    }

    // MARK: CBPeripheralManagerDelegate

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        resetState()
        switch peripheral.state {
        case .poweredOn:
            stateDescription = "advertising"
            peripheral.removeAllServices()
            servicesToAdd = buildServices()
            addNextService()
        case .unauthorized:
            stateDescription = "bluetooth not allowed"
            fputs("BLEHID: Bluetooth permission denied — allow Bluetooth for MirrorUE in System Settings → Privacy & Security → Bluetooth\n", stderr)
        case .poweredOff:
            stateDescription = "bluetooth off"
        case .unsupported:
            stateDescription = "bluetooth unsupported"
        default:
            stateDescription = "bluetooth unavailable (\(peripheral.state.rawValue))"
        }
        fputs("BLEHID: \(stateDescription)\n", stderr)
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard peripheral === manager, peripheral.state == .poweredOn, service === serviceBeingAdded else { return }
        serviceBeingAdded = nil
        if let error {
            stateDescription = "failed to add \(service.uuid): \(error.localizedDescription)"
            fputs("BLEHID: \(stateDescription)\n", stderr)
            return
        }
        addNextService()
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard peripheral === manager, peripheral.state == .poweredOn, published else { return }
        if let error, (error as? CBError)?.code != .alreadyAdvertising {
            stateDescription = "advertising failed: \(error.localizedDescription)"
            advertising = false
        } else {
            stateDescription = "advertising"
            advertising = true
        }
        fputs("BLEHID: \(stateDescription) as \"\(localName)\" (HID 0x1812)\n", stderr)
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard peripheral === manager else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        let value: Data
        let key = ObjectIdentifier(request.characteristic)
        switch request.characteristic.uuid {
        case CBUUID(string: "2A4B"):
            guard let descriptor = reportMaps[key] else {
                peripheral.respond(to: request, withResult: .attributeNotFound)
                return
            }
            value = Data(descriptor)
        case CBUUID(string: "2A4E"):
            value = Data([0x01])
        case CBUUID(string: "2A19"):
            value = Data([100])
        case CBUUID(string: "2A4D"):
            if let reportID = reportIDs[key] {
                value = Data(count: HIDReportMap.reportLength(reportID))
            } else if request.characteristic === keyboardOutput {
                value = Data(count: 1)
            } else {
                peripheral.respond(to: request, withResult: .attributeNotFound)
                return
            }
        default:
            if let staticValue = staticValues[key] {
                value = staticValue
            } else if request.characteristic.value != nil {
                peripheral.respond(to: request, withResult: .success)
                return
            } else {
                peripheral.respond(to: request, withResult: .attributeNotFound)
                return
            }
        }
        guard request.offset <= value.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = value.subdata(in: request.offset..<value.count)
        peripheral.respond(to: request, withResult: .success)
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard peripheral === manager, peripheral.state == .poweredOn, published else {
            if let first = requests.first { peripheral.respond(to: first, withResult: .unlikelyError) }
            return
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        guard peripheral === manager, peripheral.state == .poweredOn, published,
              let id = reportIDs[ObjectIdentifier(characteristic)] else { return }
        subscribedIDs.insert(id)
        fputs("BLEHID: host subscribed to \(Self.reportName(id)) (\(central.identifier))\n", stderr)
    }

    public func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        guard peripheral === manager, peripheral.state == .poweredOn, published,
              let id = reportIDs[ObjectIdentifier(characteristic)] else { return }
        subscribedIDs.remove(id)
        pendingReports.removeAll { $0.id == id }
        fputs("BLEHID: host unsubscribed from \(Self.reportName(id))\n", stderr)
    }

    public func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        drainReports()
    }
}
