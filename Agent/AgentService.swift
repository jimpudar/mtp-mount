// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation
import os

private let log = Logger(subsystem: MtpAgentConfig.logSubsystem, category: "agent")

/// Owns every attached MTP device and vends them over XPC.
///
/// All device work runs on one serial queue: the USB transport is not
/// thread-safe, and device events for all devices are delivered while
/// pumping it. Devices are opened when they're attached (USB
/// hotplug) or when a request finds them; a device's session is dropped only
/// when its transport fails, so unplug/replug recovers without restarting the
/// agent while ordinary refusals (name collision, unsupported operation, …)
/// keep the session.
final class AgentService: NSObject, MtpAgentXPC {
    /// How long a failed scan for devices is reused before probing USB again,
    /// so a burst of Finder requests for a detached device doesn't hammer USB.
    static let rescanInterval: TimeInterval = 2
    static let journalLimit = 5_000

    private let queue: DispatchQueue
    private let bus: MtpBus
    private let now: () -> Date
    /// Names an attached device that's a PTP still-image camera (no MTP
    /// interface) from its USB descriptors, or nil. Injectable for tests.
    private let ptpCameraName: (_ vendor: UInt16, _ product: UInt16) -> String?
    /// Distinguishes this agent process, so session ids never repeat across restarts.
    private let instance = UUID().uuidString.prefix(8)
    private var epoch = 0
    private var lastScan: Date?
    /// Why the last scan couldn't open an attached device, if it couldn't.
    private var problem: MtpError?
    /// Attached cameras (not file devices), by location, with their names.
    /// They aren't opened again until they're detached.
    private var ignored: [UInt64: String] = [:]
    /// Which `ignored` entries are there because the device's USB descriptors
    /// say "PTP camera" (vs. a DCF-only storage found by opening it). These are
    /// re-checked each scan, so a phone leaving PTP mode is noticed without a
    /// replug; DCF cameras stay put until detached (opening them is expensive).
    private var ptpCameras: Set<UInt64> = []
    private var devices: [String: OpenDevice] = [:]
    private var locations: [String: Location] = [:]
    private var eventTimer: DispatchSourceTimer?

    /// Called on the device queue for each affected File Provider domain.
    var onChange: ((DeviceChange) -> Void)?
    /// Called when a device couldn't be released safely; the process should
    /// exit so launchd can start a fresh agent that can open it again.
    var onUnsafeClose: (() -> Void)?

    enum DeviceChange: Equatable {
        case opened(DeviceStatus)
        case changed(DeviceStatus)
        case lost(key: String, error: MtpFailure)
    }

    init(bus: MtpBus,
         queue: DispatchQueue = DispatchQueue(label: "no.synth.mtpmount.agent.mtp"),
         now: @escaping () -> Date = Date.init,
         ptpCameraName: @escaping (UInt16, UInt16) -> String? = UsbClass.ptpCameraName) {
        self.bus = bus
        self.queue = queue
        self.now = now
        self.ptpCameraName = ptpCameraName
    }

    // MARK: - Devices

    /// One open device and its change journal.
    private final class OpenDevice {
        enum Change { case updated(UInt32), deleted(UInt32, storageID: UInt32?), rescan }

        let key: String
        let raw: RawDeviceInfo
        let device: MtpDevice
        let sessionID: String
        /// Keep the existing domain for a device opened with just one area,
        /// even if a card is inserted later. Never redirect it to another ID.
        let singleStorageID: UInt32?
        /// ObjectRemoved carries only a handle. Remember which storage Finder
        /// saw it on, without caching any file metadata.
        var owners: [UInt32: UInt32] = [:]
        var journal: [(seq: UInt64, change: Change)] = []
        var changeSeq: UInt64 = 0
        /// Positions at or below this are no longer covered by the journal.
        var journalFloor: UInt64 = 0

        init(key: String, raw: RawDeviceInfo, device: MtpDevice, sessionID: String) {
            self.key = key
            self.raw = raw
            self.device = device
            self.sessionID = sessionID
            singleStorageID = device.storages.count == 1 ? device.storages.first?.id : nil
        }

        func record(_ change: Change) {
            changeSeq += 1
            journal.append((changeSeq, change))
            if journal.count > AgentService.journalLimit {
                let dropped = journal.count - AgentService.journalLimit
                journalFloor = journal[dropped - 1].seq
                journal.removeFirst(dropped)
            }
        }
    }

    /// One Finder location. All requests in it are scoped to one storage,
    /// including operations that use only a handle on the wire.
    private struct Location {
        let open: OpenDevice
        let storageID: UInt32
        let key: String
        let name: String
        var device: MtpDevice { open.device }

        var status: DeviceStatus {
            DeviceStatus(key: key, name: name, serial: device.serialNumber(),
                         sessionID: open.sessionID, changeSeq: open.changeSeq)
        }

        func existing(_ id: UInt32) throws -> MtpEntry {
            guard let entry = try device.metadata(id: id), entry.storageID == storageID else {
                throw MtpError(.noSuchObject, "No such object on this storage.")
            }
            open.owners[id] = storageID
            return entry
        }

        func list(parent: UInt32) throws -> [MtpEntry] {
            // GetObjectInfo can report either root sentinel. Never let a
            // foreign parent through to an upload or MoveObject.
            let parent = parent == PTP.all ? MtpAgentConfig.rootParent : parent
            if parent != MtpAgentConfig.rootParent, try !existing(parent).isFolder {
                throw MtpError(.noSuchObject, "The parent isn't a folder.")
            }
            let entries = try device.list(storageID: storageID, parent: parent)
            for entry in entries { open.owners[entry.id] = storageID }
            return entries
        }

        /// FAT/exFAT and many Android filesystems compare names case-insensitively.
        func checkNameFree(_ name: String, in parent: UInt32, excluding: UInt32? = nil) throws {
            let clash = try list(parent: parent).contains {
                $0.id != excluding && $0.name.caseInsensitiveCompare(name) == .orderedSame
            }
            if clash { throw MtpError(.nameCollision, "“\(name)” already exists in that folder.") }
        }

        func deleteTree(_ id: UInt32, recursive: Bool) throws {
            let entry = try existing(id)
            if entry.isFolder {
                let children = try device.list(storageID: storageID, parent: id)
                if !recursive && !children.isEmpty {
                    throw MtpError(.directoryNotEmpty, "The folder “\(entry.name)” is not empty.")
                }
                for child in children { try deleteTree(child.id, recursive: true) }
            }
            try device.delete(id: id)
        }
    }

    private func locations(for open: OpenDevice) -> [Location] {
        locations.values.filter { $0.open === open }
    }

    /// Reconcile storage changes without closing the USB session or removing
    /// another area's domain (which could have pending uploads).
    private func syncLocations(_ open: OpenDevice, storageChanged: Bool = false) {
        let storages = open.device.storages
        let ids = Set(storages.map(\.id))
        let mounted = locations(for: open)
        let removed = mounted.filter { !ids.contains($0.storageID) }
        // Even without a StoreRemoved event, an old anchor must expire if
        // the slot later comes back with the same storage ID.
        if storageChanged || !removed.isEmpty { open.record(.rescan) }
        if removed.isEmpty && mounted.count == ids.count { return }
        for location in removed {
            locations[location.key] = nil
            onChange?(.lost(key: location.key, error: .noDevice))
        }
        if !removed.isEmpty { open.owners = open.owners.filter { ids.contains($0.value) } }
        let deviceName = open.device.deviceName() ?? "MTP Device"
        var names = Set(locations(for: open).map { $0.name.lowercased() })
        for storage in storages {
            let single = storage.id == open.singleStorageID
            let key = single ? open.key : DeviceKey.storage(storage.id, on: open.key)
            guard locations[key] == nil else { continue }
            let label = storage.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            var name = single ? deviceName : "\(deviceName) — \(label)"
            if names.contains(name.lowercased()) {
                name += String(format: " (%08X)", storage.id)
            }
            names.insert(name.lowercased())
            let location = Location(open: open, storageID: storage.id, key: key, name: name)
            locations[key] = location
            log.info("opened \(name, privacy: .public) as \(key, privacy: .public)")
            onChange?(.opened(location.status))
        }
    }

    /// Open every attached device that isn't open yet. Rate-limited unless forced.
    private func scan(force: Bool = false) {
        if !force, let last = lastScan, now().timeIntervalSince(last) < Self.rescanInterval { return }
        lastScan = now()
        problem = nil
        let attached: [RawDeviceInfo]
        do {
            attached = try bus.detect()
        } catch {
            problem = MtpError(error)
            return
        }
        let attachedLocations = Set(attached.map(\.location))
        // Re-read the descriptors of devices we left to Image Capture as PTP
        // cameras (cheap, no open). One that no longer looks like a camera --
        // a phone switched from "Photos"/PTP to "File transfer" -- drops out of
        // the ignore set and is opened below, without waiting for a replug.
        for raw in attached where ptpCameras.contains(raw.location) {
            if ptpCameraName(raw.vendor, raw.product) == nil {
                ignored[raw.location] = nil
                ptpCameras.remove(raw.location)
            }
        }
        ignored = ignored.filter { attachedLocations.contains($0.key) }
        ptpCameras = ptpCameras.intersection(attachedLocations)
        let openLocations = Set(devices.values.map(\.raw.location))
        for raw in attached where !openLocations.contains(raw.location) && ignored[raw.location] == nil {
            // A PTP still-image camera (or a phone in "Photos"/PTP mode) can't
            // be opened as an MTP file device, and claiming it only keeps Image
            // Capture and Photos from it. Recognise it from its USB descriptors
            // and leave it alone, before any backend opens (and claims) it.
            if let camera = ptpCameraName(raw.vendor, raw.product) {
                log.info("leaving PTP camera alone (no MTP interface): \(camera, privacy: .public)")
                ignored[raw.location] = camera
                ptpCameras.insert(raw.location)
                continue
            }
            let device: MtpDevice
            do {
                device = try bus.open(raw)
            } catch {
                let e = MtpError(error)
                if e.kind == .notFileDevice {
                    ignored[raw.location] = e.message
                    continue
                }
                problem = e
                log.error("opening device at \(raw.location) failed: \(e.message, privacy: .public)")
                continue
            }
            let key = DeviceKey.make(serial: device.serialNumber(), vendor: raw.vendor, product: raw.product)
            guard devices[key] == nil else {
                // The same device seen twice (e.g. at a new location before the
                // old one was noticed as gone): keep the existing session.
                device.close()
                continue
            }
            epoch += 1
            let open = OpenDevice(key: key, raw: raw, device: device, sessionID: "\(instance)-\(epoch)")
            devices[key] = open
            syncLocations(open)
        }
    }

    /// Resolve only an advertised location, scanning for its device if needed.
    private func openLocation(_ key: String) throws -> Location {
        if let location = locations[key] { return location }
        scan()
        if let location = locations[key] { return location }
        if let problem, problem.kind == .deviceBusy { throw problem }
        throw MtpError(.noDevice, "The device isn't connected.")
    }

    /// Close a device's session after a transport failure; a later request or
    /// hotplug event reopens it.
    private func drop(_ open: OpenDevice, after error: MtpError) {
        guard devices[open.key] === open else { return }
        log.error("dropping \(open.key, privacy: .public): \(error.message, privacy: .public)")
        devices[open.key] = nil
        let released = open.device.close()
        for location in locations(for: open) {
            locations[location.key] = nil
            onChange?(.lost(key: location.key, error: error.kind))
        }
        if !released { onUnsafeClose?() }
    }

    private func ping(_ open: OpenDevice, storageChanged: Bool = false) {
        do {
            try open.device.ping()
            syncLocations(open, storageChanged: storageChanged)
        } catch {
            let e = MtpError(error)
            if e.kind.isTransport || e.kind == .notFileDevice {
                drop(open, after: e)
            } else {
                if storageChanged { open.record(.rescan) }
                log.error("checking storage on \(open.key, privacy: .public) failed: \(e.message, privacy: .public)")
            }
        }
    }

    private func pingAll() {
        for open in Array(devices.values) { ping(open) }
    }

    /// USB devices came or went (from the hotplug monitor): check the open
    /// sessions and open newly attached devices.
    func usbDevicesChanged(completion: (() -> Void)? = nil) {
        queue.async {
            self.pingAll()
            self.scan(force: true)
            completion?()
        }
    }

    // MARK: - Device events

    /// Poll the devices for events every `interval` seconds on the device queue.
    func startEventPolling(interval: TimeInterval = 1) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.pollDeviceEventsOnQueue() }
        timer.resume()
        eventTimer = timer
    }

    /// One polling step (tests call this directly). Runs on the device queue.
    func pollDeviceEvents(completion: (() -> Void)? = nil) {
        queue.async {
            self.pollDeviceEventsOnQueue()
            completion?()
        }
    }

    private func pollDeviceEventsOnQueue() {
        for open in Array(devices.values) {
            let events = open.device.pollEvents()
            guard !events.isEmpty else { continue }
            let previousSeq = open.changeSeq
            var storageChanged = false
            var linkLost = false
            for event in events {
                switch event {
                case .objectAdded(let id): open.record(.updated(id))
                case .objectRemoved(let id):
                    open.record(.deleted(id, storageID: open.owners.removeValue(forKey: id)))
                case .storageChanged: storageChanged = true
                case .linkLost: linkLost = true
                }
            }
            if storageChanged || linkLost { ping(open, storageChanged: storageChanged) }
            if previousSeq != open.changeSeq, devices[open.key] === open {
                log.info("\(open.key, privacy: .public) reported changes; journal at \(open.changeSeq)")
                for location in locations(for: open) { onChange?(.changed(location.status)) }
            }
        }
    }

    /// Describe a device's journal after `seq` as updated entries and deleted ids.
    private func changeSet(_ location: Location, since seq: UInt64) throws -> ChangeSet {
        let open = location.open
        let entries = open.journal.filter { $0.seq > seq }
        var result = ChangeSet(serial: open.device.serialNumber(), sessionID: open.sessionID,
                               latestSeq: open.changeSeq, expired: false, updated: [], deleted: [])
        let needsRescan = entries.contains {
            if case .rescan = $0.change { return true } else { return false }
        }
        if seq < open.journalFloor || seq > open.changeSeq || needsRescan {
            result.expired = true
            return result
        }
        // Coalesce before filtering by storage. Otherwise a removal on the
        // card can leave a stale add in another location's batch.
        var latest: [UInt32: OpenDevice.Change] = [:]
        var order: [UInt32] = []
        for (_, change) in entries {
            switch change {
            case .updated(let id), .deleted(let id, _):
                if latest[id] == nil { order.append(id) }
                latest[id] = change
            case .rescan: break
            }
        }
        for id in order {
            if case .updated = latest[id], let entry = try open.device.metadata(id: id) {
                guard entry.storageID == location.storageID else { continue }
                open.owners[id] = entry.storageID
                result.updated.append(entry)
            } else {
                // Only report removals to the area that exposed the handle.
                // With one area there is no ambiguity, even for unseen IDs.
                let owner: UInt32?
                if case .deleted(_, let storageID) = latest[id] {
                    owner = storageID
                } else {
                    owner = open.owners[id]  // vanished before the re-read
                }
                if owner == location.storageID || (owner == nil && open.device.storages.count == 1) {
                    result.deleted.append(id)
                }
            }
        }
        return result
    }

    // MARK: - Request plumbing

    /// Run `body` on the device queue against the location `key` and reply
    /// with its result or a mapped error.
    private func perform<T>(_ key: String, _ what: @autoclosure @escaping () -> String,
                            _ body: @escaping (Location) throws -> T,
                            reply: @escaping (Result<T, MtpError>) -> Void) {
        queue.async {
            var target: OpenDevice?
            do {
                let location = try self.openLocation(key)
                target = location.open
                reply(.success(try body(location)))
            } catch {
                let e = MtpError(error)
                if e.kind.isTransport, let target { self.drop(target, after: e) }
                log.error("\(what(), privacy: .public) on \(key, privacy: .public) failed: \(e.message, privacy: .public)")
                reply(.failure(e))
            }
        }
    }

    /// A transfer progress callback driving `progress` (the caller's progress
    /// propagated over XPC, if any) and honouring its cancellation.
    private static func transferProgress(_ progress: Progress?) -> TransferProgress? {
        guard let progress else { return nil }
        return { done, total in
            if total > 0, progress.totalUnitCount != Int64(total) {
                progress.totalUnitCount = Int64(total)
            }
            progress.completedUnitCount = Int64(done)
            return !progress.isCancelled
        }
    }

    /// The progress the XPC caller made current for this call, if any. Must be
    /// read synchronously in the exported method, before hopping queues.
    private static func callerProgress(size: UInt64) -> Progress? {
        guard Progress.current() != nil else { return nil }
        return Progress(totalUnitCount: Int64(max(size, 1)))
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    private static func dataReply(_ reply: @escaping (Data?, NSError?) -> Void)
        -> (Result<Data, MtpError>) -> Void {
        { result in
            switch result {
            case .success(let data): reply(data, nil)
            case .failure(let e): reply(nil, e.nsError)
            }
        }
    }

    private static func idReply(_ reply: @escaping (UInt32, NSError?) -> Void)
        -> (Result<UInt32, MtpError>) -> Void {
        { result in
            switch result {
            case .success(let id): reply(id, nil)
            case .failure(let e): reply(0, e.nsError)
            }
        }
    }

    private static func voidReply(_ reply: @escaping (NSError?) -> Void) -> (Result<Void, MtpError>) -> Void {
        { result in
            if case .failure(let e) = result { reply(e.nsError) } else { reply(nil) }
        }
    }

    // MARK: - MtpAgentXPC

    func overview(reply: @escaping (Data?) -> Void) {
        queue.async {
            self.pingAll()
            self.scan()
            let overview = AgentOverview(
                devices: self.locations.values.map(\.status).sorted { $0.name < $1.name },
                problem: self.problem?.kind,
                message: self.problem?.message,
                ignoredDevices: self.ignored.values.sorted(),
                agentVersion: MtpAgentConfig.bundleVersion)
            reply(try? Self.encode(overview))
        }
    }

    func changes(device key: String, since seq: UInt64, reply: @escaping (Data?, NSError?) -> Void) {
        queue.async {
            // Don't open a device just to answer this: if it isn't open, the
            // anchor's session is over anyway.
            self.pollDeviceEventsOnQueue()
            guard let location = self.locations[key] else {
                reply(nil, MtpError(.noDevice, "The device isn't connected.").nsError)
                return
            }
            do {
                reply(try Self.encode(try self.changeSet(location, since: seq)), nil)
            } catch {
                let e = MtpError(error)
                if e.kind.isTransport { self.drop(location.open, after: e) }
                reply(nil, e.nsError)
            }
        }
    }

    func list(device key: String, parent: UInt32, reply: @escaping (Data?, NSError?) -> Void) {
        perform(key, "list(parent: \(parent))", { try Self.encode(try $0.list(parent: parent)) },
                reply: Self.dataReply(reply))
    }

    func item(device key: String, objectID: UInt32, reply: @escaping (Data?, NSError?) -> Void) {
        perform(key, "item(\(objectID))", { try Self.encode(try $0.existing(objectID)) },
                reply: Self.dataReply(reply))
    }

    func fetch(device key: String, objectID: UInt32, into destination: FileHandle,
               reply: @escaping (NSError?) -> Void) {
        let progress = Self.callerProgress(size: 0)
        perform(key, "fetch(\(objectID))", { (location: Location) -> Void in
            defer { try? destination.close() }
            let entry = try location.existing(objectID)
            try location.device.download(entry, toFileDescriptor: destination.fileDescriptor,
                                         progress: Self.transferProgress(progress))
        }) { result in
            if case .failure = result { try? destination.close() }
            Self.voidReply(reply)(result)
        }
    }

    func upload(device key: String, parent: UInt32, name: String, size: UInt64, from source: FileHandle,
                reply: @escaping (UInt32, NSError?) -> Void) {
        let progress = Self.callerProgress(size: size)
        perform(key, "upload to \(parent)", { (location: Location) -> UInt32 in
            defer { try? source.close() }
            try location.checkNameFree(name, in: parent)
            let id = try location.device.upload(fromFileDescriptor: source.fileDescriptor,
                                                storageID: location.storageID, parent: parent,
                                                name: name, size: size, progress: Self.transferProgress(progress))
            location.open.owners[id] = location.storageID
            return id
        }) { result in
            if case .failure = result { try? source.close() }
            Self.idReply(reply)(result)
        }
    }

    func createFolder(device key: String, parent: UInt32, name: String,
                      reply: @escaping (UInt32, NSError?) -> Void) {
        perform(key, "createFolder in \(parent)", { (location: Location) -> UInt32 in
            try location.checkNameFree(name, in: parent)
            let id = try location.device.createFolder(name: name, storageID: location.storageID, parent: parent)
            location.open.owners[id] = location.storageID
            return id
        }, reply: Self.idReply(reply))
    }

    func delete(device key: String, objectID: UInt32, recursive: Bool, reply: @escaping (NSError?) -> Void) {
        perform(key, "delete(\(objectID))", { (location: Location) -> Void in
            try location.deleteTree(objectID, recursive: recursive)
        }, reply: Self.voidReply(reply))
    }

    func rename(device key: String, objectID: UInt32, to newName: String, reply: @escaping (NSError?) -> Void) {
        perform(key, "rename(\(objectID))", { (location: Location) -> Void in
            let entry = try location.existing(objectID)
            try location.checkNameFree(newName, in: entry.parentID, excluding: objectID)
            try location.device.rename(id: objectID, to: newName)
        }, reply: Self.voidReply(reply))
    }

    func move(device key: String, objectID: UInt32, toParent newParent: UInt32,
              reply: @escaping (NSError?) -> Void) {
        perform(key, "move(\(objectID) → \(newParent))", { (location: Location) -> Void in
            let entry = try location.existing(objectID)
            try location.checkNameFree(entry.name, in: newParent, excluding: objectID)
            try location.device.move(id: objectID, storageID: location.storageID, toParent: newParent)
        }, reply: Self.voidReply(reply))
    }
}
