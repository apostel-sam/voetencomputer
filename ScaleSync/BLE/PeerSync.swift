//
//  PeerSync.swift
//  ScaleSync
//
//  Phones of one household pass each other's readings on, directly over
//  Bluetooth. The scale talks to whichever phone answers first, so a weigh-in
//  regularly lands on the wrong one; this is how it gets home. There is no
//  server: nothing leaves the two phones.
//
//  Linking: one phone shows a 12-character household code, the other types
//  it in. From the code both derive
//    - a private service UUID, so phones only ever find their own household,
//    - a ChaCha20-Poly1305 key; everything exchanged is sealed with it.
//
//  Every linked phone is a peripheral (it advertises the service, also from
//  the background, and iOS relaunches the app when a housemate's phone
//  calls) and a central (it scans for the service). The phone that has
//  something new looks for the other one and runs one exchange:
//
//    1. central writes  "send me what you have after X"            → inbox
//    2. central reads   the peripheral's readings, and its own "after Y" ← outbox
//    3. central writes  its readings after Y                        → inbox
//
//  A message is JSON, zlib-compressed, sealed, and cut into frames that fit
//  one ATT packet: byte 0 holds the first/last flags, the rest is payload.
//  The first exchange carries the whole history, later ones the last 60 days.
//
//  Readings merge by their key (minute + profile), so an exchange can be
//  repeated or cut off at any point without harm. Only scale profiles P1–P8
//  travel; guests and unassigned weigh-ins stay on the phone that has them.
//  Each phone still writes only its own person to Apple Health.
//
//  Corrections travel too: a reading deleted or moved to someone else on
//  one phone is deleted or moved on the others, and stays that way when it
//  comes round again (see Corrections.swift).
//

import Foundation
import Combine
import CoreBluetooth
import CryptoKit
import SwiftData

nonisolated struct PeerReading: Codable {
    var t: Double       // seconds since 1970
    var u: Int          // scale profile
    var w: Double       // weight, kg
    var f: Double?      // fat %
    var a: Double?      // water %
    var m: Double?      // muscle %
    var b: Double?      // bone, kg
    var k: Int?         // kcal
    var s: String       // source
}

nonisolated struct PeerMessage: Codable {
    /// "Send me your readings dated after this" (seconds since 1970, 0 for
    /// everything). Absent in the closing message of an exchange.
    var want: Double?
    /// `readings` holds everything the sender has after this. Absent when the
    /// message only asks.
    var covers: Double?
    /// The sender's names for the scale's profiles.
    var names: [String: String]?
    var readings: [PeerReading] = []
    /// Decisions about readings (minute → whose, or deleted). Older builds
    /// don't send it and ignore it.
    var fixes: [String: Corrections.Entry]?
}

final class PeerSync: NSObject, ObservableObject {

    /// The household code, nil while this phone isn't linked.
    @Published private(set) var code: String?
    @Published private(set) var lastExchange: Date?

    enum Activity: Equatable { case idle, looking, exchanging }

    /// What this phone is doing about the others right now, for Household.
    @Published private(set) var activity: Activity = .idle
    /// Why the last attempt didn't finish, until one does.
    @Published private(set) var problem: String?
    /// Readings the last finished exchange brought to this phone.
    @Published private(set) var lastReceived = 0

    var isLinked: Bool { code != nil }

    /// Called after an exchange brought readings this phone didn't have.
    var onReceived: (() -> Void)?

    private let modelContainer: ModelContainer
    private let health: HealthSync

    private var central: CBCentralManager?
    private var peripheralManager: CBPeripheralManager?
    private var key: SymmetricKey?
    private var serviceUUID: CBUUID?
    private var servicePublished = false
    private var restoredForeignService = false

    private static let inboxUUID = CBUUID(string: "6F1D0001-5C1E-4B7A-9D43-7A1E5C0FFEE1")
    private static let outboxUUID = CBUUID(string: "6F1D0002-5C1E-4B7A-9D43-7A1E5C0FFEE1")

    private static let firstFlag: UInt8 = 1
    private static let lastFlag: UInt8 = 2

    /// After the first full exchange, only this much history travels.
    private static let window: TimeInterval = 60 * 86400
    /// An exchange is given up when nothing moves for this long. Not a limit
    /// on the whole exchange: the first one carries the entire history,
    /// which can take well over a minute over Bluetooth.
    private static let stallTimeout: TimeInterval = 15
    /// How long "Looking for the other phone" may show before it says so.
    private static let lookTimeout: TimeInterval = 30
    private static let bluetoothOff = "Bluetooth is off."
    /// With nothing new to say, phones still compare notes this often.
    private static let idleInterval: TimeInterval = 6 * 3600

    // MARK: Stored state

    private enum Keys {
        static let code = "peerSync.code"
        static let lastExchange = "peerSync.lastExchange"
        static let eager = "peerSync.eager"
        static let fullDone = "peerSync.fullDone"
    }

    /// This phone has something the others haven't seen, or was just opened.
    private var eager: Bool {
        get { UserDefaults.standard.bool(forKey: Keys.eager) }
        set { UserDefaults.standard.set(newValue, forKey: Keys.eager) }
    }

    /// The whole history has been received once.
    private var fullDone: Bool {
        get { UserDefaults.standard.bool(forKey: Keys.fullDone) }
        set { UserDefaults.standard.set(newValue, forKey: Keys.fullDone) }
    }

    // MARK: The exchange this phone runs as central

    private enum Phase { case asking, reading, pushing }

    private final class Session {
        let peripheral: CBPeripheral
        var inbox: CBCharacteristic?
        var outbox: CBCharacteristic?
        var phase = Phase.asking
        var outgoing: [Data] = []
        var incoming = Data()
        var received = 0
        init(_ peripheral: CBPeripheral) { self.peripheral = peripheral }
    }

    private var session: Session?
    private var sessionTimeout: DispatchWorkItem?
    private var lookTimeout: DispatchWorkItem?

    // MARK: Exchanges other phones run against this one

    private struct Visitor {
        var incoming = Data()
        var outgoing: [Data] = []
        var current = Data()
        var received = 0
    }

    private var visitors: [UUID: Visitor] = [:]

    // MARK: - Life cycle

    init(modelContainer: ModelContainer, health: HealthSync) {
        self.modelContainer = modelContainer
        self.health = health
        super.init()
        code = UserDefaults.standard.string(forKey: Keys.code)
        let t = UserDefaults.standard.double(forKey: Keys.lastExchange)
        if t > 0 { lastExchange = Date(timeIntervalSince1970: t) }
        if code != nil { start() }
    }

    // MARK: - Linking

    private static let alphabet = Array("ABCDEFGHJKMNPQRSTVWXYZ23456789")

    /// "K7QM-2XVD-9PRA"
    static func display(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 4).map { i in
            String(code.dropFirst(i).prefix(4))
        }.joined(separator: "-")
    }

    /// Start a household on this phone: makes the code the others type in.
    func createHousehold() {
        guard code == nil else { return }
        link(String((0..<12).map { _ in Self.alphabet.randomElement()! }))
    }

    /// Join the household whose code was typed in. False if it isn't a code.
    func join(_ typed: String) -> Bool {
        let cleaned = String(typed.uppercased().filter { Self.alphabet.contains($0) })
        guard cleaned.count == 12 else { return false }
        if cleaned != code { link(cleaned) }
        return true
    }

    func leave() {
        endSession(completed: false, retry: false)
        central?.stopScan()
        peripheralManager?.stopAdvertising()
        peripheralManager?.removeAllServices()
        servicePublished = false
        visitors.removeAll()
        lookTimeout?.cancel()
        activity = .idle
        problem = nil
        lastReceived = 0
        key = nil
        serviceUUID = nil
        code = nil
        lastExchange = nil
        for k in [Keys.code, Keys.lastExchange, Keys.eager, Keys.fullDone] {
            UserDefaults.standard.removeObject(forKey: k)
        }
    }

    private func link(_ newCode: String) {
        if code != nil { leave() }
        code = newCode
        UserDefaults.standard.set(newCode, forKey: Keys.code)
        fullDone = false
        eager = true
        start()
    }

    private func start() {
        guard let code else { return }
        let material = SymmetricKey(data: Data(code.utf8))
        let salt = Data("voetencomputer.household.v1".utf8)
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt,
                                     info: Data("readings".utf8), outputByteCount: 32)
        let id = HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: salt,
                                        info: Data("service".utf8), outputByteCount: 16)
        serviceUUID = CBUUID(data: id.withUnsafeBytes { Data($0) })

        if let peripheralManager {
            publish(on: peripheralManager)
        } else {
            peripheralManager = CBPeripheralManager(
                delegate: self, queue: .main,
                options: [CBPeripheralManagerOptionRestoreIdentifierKey: "ScaleSync.household"])
        }
        if central != nil {
            scan()
        } else {
            central = CBCentralManager(delegate: self, queue: .main)
        }
    }

    // MARK: - Triggers

    /// This phone stored readings the other phones don't have yet.
    func readingsChanged() {
        guard isLinked else { return }
        eager = true
        scan()
    }

    /// The app came to the front: a good moment to compare notes.
    func appBecameActive() {
        guard isLinked else { return }
        if lastExchange.map({ Date().timeIntervalSince($0) > 60 }) ?? true { eager = true }
        scan()
    }

    /// Household › Other phones › Exchange now.
    func exchangeNow() {
        guard isLinked else { return }
        eager = true
        problem = nil
        scan()
    }

    /// (Re)start looking for housemates. A scan reports each phone once, so
    /// restarting is what makes a phone that was already nearby show up again.
    private func scan() {
        guard let central, central.state == .poweredOn, let serviceUUID, session == nil else { return }
        central.stopScan()
        central.scanForPeripherals(withServices: [serviceUUID])
        guard eager else { return }
        activity = .looking
        lookTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.activity == .looking else { return }
            self.activity = .idle
            self.problem = "The other phone isn't answering. Open the app on it, with Bluetooth on, and keep the phones close."
        }
        lookTimeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.lookTimeout, execute: item)
    }

    private func publish(on manager: CBPeripheralManager) {
        guard manager.state == .poweredOn, let serviceUUID else { return }
        if restoredForeignService {
            manager.removeAllServices()
            restoredForeignService = false
            servicePublished = false
        }
        guard !servicePublished else {
            advertise(on: manager)
            return
        }
        let inbox = CBMutableCharacteristic(type: Self.inboxUUID, properties: [.write],
                                            value: nil, permissions: [.writeable])
        let outbox = CBMutableCharacteristic(type: Self.outboxUUID, properties: [.read],
                                             value: nil, permissions: [.readable])
        let service = CBMutableService(type: serviceUUID, primary: true)
        service.characteristics = [inbox, outbox]
        servicePublished = true
        manager.add(service)
    }

    private func advertise(on manager: CBPeripheralManager) {
        guard let serviceUUID, !manager.isAdvertising else { return }
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceUUID]])
    }

    // MARK: - Messages

    private var myWant: Double {
        fullDone ? Date().addingTimeInterval(-Self.window).timeIntervalSince1970 : 0
    }

    private func seal(_ message: PeerMessage) -> Data? {
        guard let key,
              let json = try? JSONEncoder().encode(message),
              let packed = try? (json as NSData).compressed(using: .zlib) as Data else { return nil }
        return try? ChaChaPoly.seal(packed, using: key).combined
    }

    private func open(_ data: Data) -> PeerMessage? {
        guard let key,
              let box = try? ChaChaPoly.SealedBox(combined: data),
              let packed = try? ChaChaPoly.open(box, using: key),
              let json = try? (packed as NSData).decompressed(using: .zlib) as Data else { return nil }
        return try? JSONDecoder().decode(PeerMessage.self, from: json)
    }

    private static func frames(of data: Data, chunk: Int) -> [Data] {
        let size = max(chunk, 16)
        let bytes = [UInt8](data)
        var frames: [Data] = []
        var offset = 0
        repeat {
            let end = min(offset + size, bytes.count)
            var flags: UInt8 = 0
            if offset == 0 { flags |= firstFlag }
            if end == bytes.count { flags |= lastFlag }
            frames.append(Data([flags] + bytes[offset..<end]))
            offset = end
        } while offset < bytes.count
        return frames
    }

    /// Everything this phone has for the scale's own profiles after `want`.
    private func message(want: Double?, covering after: Double?) -> PeerMessage {
        var message = PeerMessage(want: want, covers: after)
        guard let after else { return message }
        let readings: [PeerReading] = MainActor.assumeIsolated {
            let firstGuest = Household.firstGuestSlot
            let since = Date(timeIntervalSince1970: after)
            let descriptor = FetchDescriptor<ScaleMeasurement>(
                predicate: #Predicate { $0.userId > 0 && $0.userId < firstGuest && $0.date > since })
            let rows = (try? modelContainer.mainContext.fetch(descriptor)) ?? []
            return rows.filter { $0.source != "debug" }.map { m in
                PeerReading(t: m.date.timeIntervalSince1970, u: m.userId, w: m.weightKg,
                            f: m.fatPercent, a: m.waterPercent, m: m.musclePercent,
                            b: m.boneKg, k: m.kcal, s: m.source)
            }
        }
        message.readings = readings
        // Guests are this phone's own: to the others, a reading moved to a
        // guest is simply no longer anybody's.
        message.fixes = Corrections.all().reduce(into: [String: Corrections.Entry]()) { dict, item in
            var entry = item.value
            if Household.isGuest(entry.u) { entry.u = Corrections.deleted }
            dict[String(item.key)] = entry
        }
        let names = UserProfiles.decode(UserDefaults.standard.string(forKey: UserProfiles.defaultsKey) ?? "{}")
            .filter { !Household.isGuest($0.key) }
        message.names = names.reduce(into: [:]) { $0[String($1.key)] = $1.value }
        return message
    }

    /// Store what another phone sent. Never overwrites: a reading this phone
    /// already has only gains the parts it was missing. Corrections are the
    /// exception: the newest decision about a reading wins. Returns how many
    /// readings changed.
    @discardableResult
    private func merge(_ message: PeerMessage) -> Int {
        MainActor.assumeIsolated {
            let context = modelContainer.mainContext
            let firstGuest = Household.firstGuestSlot
            var changed = 0
            for (minuteText, entry) in message.fixes ?? [:] {
                guard let minute = Int(minuteText),
                      entry.u == Corrections.deleted || (entry.u > 0 && entry.u < firstGuest),
                      Corrections.adopt(minute: minute, entry: entry) else { continue }
                if Readings.apply(minute: minute, entry: entry, context: context, health: health) { changed += 1 }
            }
            if !message.readings.isEmpty {
                let descriptor = FetchDescriptor<ScaleMeasurement>(
                    predicate: #Predicate { $0.userId > 0 && $0.userId < firstGuest })
                var known = ((try? context.fetch(descriptor)) ?? [])
                    .reduce(into: [String: ScaleMeasurement]()) { $0[$1.key] = $1 }
                for r in message.readings where r.u > 0 && r.u < firstGuest {
                    let date = Date(timeIntervalSince1970: r.t)
                    // Deleted or moved here: it doesn't come back as it was.
                    var slot = r.u
                    if let decided = Corrections.target(date: date, weightKg: r.w) {
                        guard decided > 0, decided < firstGuest else { continue }
                        slot = decided
                    }
                    let key = ScaleMeasurement.makeKey(date: date, userId: slot)
                    if let m = known[key] {
                        var touched = false
                        if m.weightKg <= 0, r.w > 0 {
                            m.weightKg = r.w
                            touched = true
                        }
                        if m.fatPercent == nil, r.f != nil {
                            m.fatPercent = r.f
                            m.waterPercent = r.a
                            m.musclePercent = r.m
                            m.boneKg = r.b
                            m.kcal = r.k
                            touched = true
                        }
                        if touched {
                            m.healthSynced = false
                            changed += 1
                        }
                    } else {
                        let m = ScaleMeasurement(date: date, userId: slot, weightKg: r.w,
                                                 fatPercent: r.f, waterPercent: r.a, musclePercent: r.m,
                                                 boneKg: r.b, kcal: r.k,
                                                 source: r.s == "csv" ? "csv" : "scale")
                        context.insert(m)
                        known[key] = m
                        changed += 1
                    }
                }
            }
            if changed > 0 {
                try? context.save()
                health.pushUnsynced(container: modelContainer)
            }

            // Names this phone doesn't have yet; its own names stay.
            if let theirs = message.names {
                let defaults = UserDefaults.standard
                var names = UserProfiles.decode(defaults.string(forKey: UserProfiles.defaultsKey) ?? "{}")
                var added = false
                for (slotText, name) in theirs {
                    guard let slot = Int(slotText), slot > 0, slot < firstGuest, names[slot] == nil else { continue }
                    names[slot] = name
                    added = true
                }
                if added { defaults.set(UserProfiles.encode(names), forKey: UserProfiles.defaultsKey) }
            }

            if let covers = message.covers, covers <= 0 { fullDone = true }
            if changed > 0 { onReceived?() }
            return changed
        }
    }

    private func noteExchange(received: Int) {
        let now = Date()
        lastExchange = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Keys.lastExchange)
        eager = false
        lastReceived = received
        problem = nil
        activity = .idle
        lookTimeout?.cancel()
    }

    // MARK: - Central side

    private func begin(with peripheral: CBPeripheral) {
        guard let central else { return }
        central.stopScan()
        lookTimeout?.cancel()
        activity = .exchanging
        let session = Session(peripheral)
        self.session = session
        peripheral.delegate = self
        central.connect(peripheral)
        progressed()
    }

    /// Something arrived or went out: push the stall timeout back. A fixed
    /// limit on the whole exchange cut off every first exchange of a long
    /// history, which then started over and was cut off again.
    private func progressed() {
        sessionTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            self?.endSession(completed: false, retry: true)
        }
        sessionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.stallTimeout, execute: timeout)
    }

    private func endSession(completed: Bool, retry: Bool) {
        sessionTimeout?.cancel()
        sessionTimeout = nil
        guard let session else { return }
        self.session = nil
        central?.cancelPeripheralConnection(session.peripheral)
        if completed {
            noteExchange(received: session.received)
            // Keep listening, so the phones find each other again later.
            scan()
        } else {
            activity = .idle
            problem = retry
                ? "Found the other phone, but the exchange broke off. Trying again; keep the phones close."
                : "Found a phone with a different household code. Check the code on both phones."
            if retry {
                // The other phone walked off, or was busy. Look again shortly.
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.scan() }
            }
        }
    }

    private func send(_ message: PeerMessage, in session: Session) {
        guard let sealed = seal(message) else {
            endSession(completed: false, retry: true)
            return
        }
        // One ATT packet per frame; the flag byte takes one.
        let room = session.peripheral.maximumWriteValueLength(for: .withoutResponse) - 1
        session.outgoing = Self.frames(of: sealed, chunk: room)
        writeNext(in: session)
    }

    private func writeNext(in session: Session) {
        guard let inbox = session.inbox, !session.outgoing.isEmpty else { return }
        session.peripheral.writeValue(session.outgoing.removeFirst(), for: inbox, type: .withResponse)
    }
}

// MARK: - CBCentralManagerDelegate

extension PeerSync: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if problem == Self.bluetoothOff { problem = nil }
            scan()
        } else {
            sessionTimeout?.cancel()
            sessionTimeout = nil
            session = nil
            lookTimeout?.cancel()
            activity = .idle
            if central.state == .poweredOff { problem = Self.bluetoothOff }
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard session == nil else { return }
        let overdue = lastExchange.map { Date().timeIntervalSince($0) > Self.idleInterval } ?? true
        guard eager || overdue else { return }
        begin(with: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == session?.peripheral.identifier, let serviceUUID else { return }
        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == session?.peripheral.identifier else { return }
        endSession(completed: false, retry: true)
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == session?.peripheral.identifier else { return }
        endSession(completed: false, retry: true)
    }
}

// MARK: - CBPeripheralDelegate (this phone talking to a housemate's)

extension PeerSync: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let session, peripheral.identifier == session.peripheral.identifier else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else {
            endSession(completed: false, retry: true)
            return
        }
        peripheral.discoverCharacteristics([Self.inboxUUID, Self.outboxUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let session, peripheral.identifier == session.peripheral.identifier else { return }
        session.inbox = service.characteristics?.first { $0.uuid == Self.inboxUUID }
        session.outbox = service.characteristics?.first { $0.uuid == Self.outboxUUID }
        guard session.inbox != nil, session.outbox != nil else {
            endSession(completed: false, retry: true)
            return
        }
        session.phase = .asking
        send(PeerMessage(want: myWant), in: session)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let session, peripheral.identifier == session.peripheral.identifier else { return }
        if error != nil {
            endSession(completed: false, retry: true)
            return
        }
        progressed()
        if !session.outgoing.isEmpty {
            writeNext(in: session)
            return
        }
        switch session.phase {
        case .asking:
            guard let outbox = session.outbox else { return }
            session.phase = .reading
            session.incoming = Data()
            peripheral.readValue(for: outbox)
        case .pushing:
            endSession(completed: true, retry: false)
        case .reading:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let session, peripheral.identifier == session.peripheral.identifier,
              session.phase == .reading, characteristic.uuid == Self.outboxUUID else { return }
        guard error == nil, let frame = characteristic.value, let flags = frame.first else {
            endSession(completed: false, retry: true)
            return
        }
        progressed()
        session.incoming.append(contentsOf: frame.dropFirst())
        guard flags & Self.lastFlag != 0 else {
            peripheral.readValue(for: characteristic)
            return
        }
        guard let theirs = open(session.incoming) else {
            // Not sealed with this household's code.
            endSession(completed: false, retry: false)
            return
        }
        session.received = merge(theirs)
        session.incoming = Data()
        session.phase = .pushing
        send(message(want: nil, covering: theirs.want ?? myWant), in: session)
    }
}

// MARK: - CBPeripheralManagerDelegate (a housemate's phone talking to this one)

extension PeerSync: CBPeripheralManagerDelegate {

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn { publish(on: peripheral) }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        // Relaunched in the background because a housemate's phone called.
        // The service is still published; adding it again would double it.
        let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService] ?? []
        if services.contains(where: { $0.uuid == serviceUUID }) {
            servicePublished = true
        } else if !services.isEmpty {
            restoredForeignService = true
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if error != nil {
            servicePublished = false
            return
        }
        advertise(on: peripheral)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        for request in requests {
            guard request.characteristic.uuid == Self.inboxUUID, request.offset == 0,
                  let frame = request.value, let flags = frame.first else {
                peripheral.respond(to: first, withResult: .requestNotSupported)
                return
            }
            let id = request.central.identifier
            if visitors[id] == nil && visitors.count > 6 { visitors.removeAll() }
            var visitor = visitors[id] ?? Visitor()
            if flags & Self.firstFlag != 0 { visitor.incoming = Data() }
            visitor.incoming.append(contentsOf: frame.dropFirst())
            if flags & Self.lastFlag != 0 {
                if let theirs = open(visitor.incoming) {
                    visitor.received += merge(theirs)
                    if let want = theirs.want {
                        // They asked: lay out the answer for them to read.
                        let room = request.central.maximumUpdateValueLength - 2
                        visitor.outgoing = seal(message(want: myWant, covering: want))
                            .map { Self.frames(of: $0, chunk: room) } ?? []
                        visitor.current = Data()
                    } else {
                        // Their closing message: the exchange is complete.
                        visitor.outgoing = []
                        noteExchange(received: visitor.received)
                        visitor.received = 0
                    }
                }
                visitor.incoming = Data()
            }
            visitors[id] = visitor
        }
        peripheral.respond(to: first, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        let id = request.central.identifier
        guard request.characteristic.uuid == Self.outboxUUID, var visitor = visitors[id] else {
            peripheral.respond(to: request, withResult: .readNotPermitted)
            return
        }
        if request.offset == 0 {
            // A fresh read takes the next frame; a continued one finishes the current.
            guard !visitor.outgoing.isEmpty else {
                peripheral.respond(to: request, withResult: .readNotPermitted)
                return
            }
            visitor.current = visitor.outgoing.removeFirst()
            visitors[id] = visitor
        }
        guard request.offset <= visitor.current.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = Data(visitor.current.dropFirst(request.offset))
        peripheral.respond(to: request, withResult: .success)
    }
}
