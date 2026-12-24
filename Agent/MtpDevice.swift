// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// A failure from the device layer, carrying the category sent over XPC.
struct MtpError: Error, CustomStringConvertible, Equatable {
    var kind: MtpFailure
    var message: String

    init(_ kind: MtpFailure, _ message: String) {
        self.kind = kind
        self.message = message
    }

    /// Normalize any error into an `MtpError`.
    init(_ error: Error) {
        if let e = error as? MtpError { self = e } else { self.init(.failed, "\(error)") }
    }

    var description: String { message }
    var nsError: NSError { .mtp(kind, message) }
}

/// Something the device reported on its own (MTP events), e.g. a photo taken
/// on a phone while it's connected.
enum DeviceEvent: Equatable {
    case objectAdded(UInt32)
    case objectRemoved(UInt32)
    /// A storage appeared/disappeared (e.g. an SD card): too coarse to patch up.
    case storageChanged
    /// The event channel failed; the session is probably dead.
    case linkLost
}

/// Byte progress for a transfer: called with (done, total); return false to cancel.
typealias TransferProgress = (_ done: UInt64, _ total: UInt64) -> Bool

/// An MTP device seen on USB but not necessarily opened.
struct RawDeviceInfo: Equatable, Hashable {
    /// USB bus location + device number: identifies the attachment.
    var location: UInt64
    var vendor: UInt16
    var product: UInt16
}

/// A storage area in one MTP session. IDs, unlike labels, distinguish media
/// even when two cards report the same name.
struct MtpStorage: Equatable {
    let id: UInt32
    let name: String
}

/// Finds and opens devices. `NativeMtpBus` implements it over IOUSBHost; tests
/// use a fake. Not thread-safe: callers serialize.
protocol MtpBus: AnyObject {
    func detect() throws -> [RawDeviceInfo]
    /// Open a detected device. Throws `.noDevice` or `.deviceBusy`.
    func open(_ device: RawDeviceInfo) throws -> MtpDevice
}

/// The operations on one open device. `NativeMtpDevice` implements it over
/// IOUSBHost; tests use an in-memory fake. Not thread-safe: callers serialize.
protocol MtpDevice: AnyObject {
    /// Release the device. Returns false if it couldn't be released safely
    /// (the backend would be left with a pending USB transfer pointing at freed
    /// memory); the handle is then abandoned and the owner should restart the
    /// process to get the device back.
    @discardableResult func close() -> Bool
    func deviceName() -> String?
    func serialNumber() -> String?
    var storages: [MtpStorage] { get }
    /// Refresh the storage list and throw `.disconnected` if the session is dead.
    func ping() throws
    /// Collect device events received since the last call, without blocking,
    /// and keep listening for more.
    func pollEvents() -> [DeviceEvent]

    // Object handles are session-wide. Listing and choosing a destination
    // also require a storage ID, particularly for the shared root sentinel.
    func list(storageID: UInt32, parent: UInt32) throws -> [MtpEntry]
    /// Metadata for one object, or nil if it doesn't exist.
    func metadata(id: UInt32) throws -> MtpEntry?
    func download(_ entry: MtpEntry, toFileDescriptor fd: Int32, progress: TransferProgress?) throws
    func upload(fromFileDescriptor fd: Int32, storageID: UInt32, parent: UInt32, name: String, size: UInt64,
                progress: TransferProgress?) throws -> UInt32
    func createFolder(name: String, storageID: UInt32, parent: UInt32) throws -> UInt32
    /// Delete one object (a folder is expected to be empty).
    func delete(id: UInt32) throws
    func rename(id: UInt32, to newName: String) throws
    func move(id: UInt32, storageID: UInt32, toParent parent: UInt32) throws
}
