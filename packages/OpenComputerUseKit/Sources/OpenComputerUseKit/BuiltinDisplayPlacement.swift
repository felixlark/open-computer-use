import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

struct BuiltinDisplayInfo: Equatable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let visibleBounds: CGRect
    let isBuiltin: Bool
    let isOnline: Bool
    let isActive: Bool
    let isAsleep: Bool
    let isInMirrorSet: Bool
    let isInHardwareMirrorSet: Bool
}

enum BuiltinDisplayPlacementConnection {
    static let process = "process:\(getpid()):\(UUID().uuidString)"
}

enum BuiltinDisplaySelector {
    static func select(_ displays: [BuiltinDisplayInfo]) throws -> BuiltinDisplayInfo {
        let builtins = displays.filter(\.isBuiltin)
        guard builtins.count == 1, let display = builtins.first else {
            throw ComputerUseError.stateUnavailable(
                builtins.isEmpty
                    ? "builtin_display requires one online CGDisplayIsBuiltin=1 display; none is available"
                    : "builtin_display requires one unique CGDisplayIsBuiltin=1 display; multiple are available"
            )
        }
        guard display.isOnline, display.isActive, !display.isAsleep else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display requires the built-in display to be online, active and awake"
            )
        }
        guard !display.isInMirrorSet, !display.isInHardwareMirrorSet else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display refuses a built-in display that participates in mirroring"
            )
        }
        guard BuiltinDisplayRect(display.bounds).valid else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not confirm the built-in display visible frame"
            )
        }
        guard BuiltinDisplayRect(display.visibleBounds).valid,
              display.bounds.contains(display.visibleBounds) else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not confirm the built-in display visible area"
            )
        }
        return display
    }

    static func current() throws -> BuiltinDisplayInfo {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else {
            throw ComputerUseError.stateUnavailable("builtin_display could not enumerate online displays")
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success, count <= ids.count else {
            throw ComputerUseError.stateUnavailable("builtin_display could not read the online display list")
        }
        return try select(ids.prefix(Int(count)).map { id in
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            let bounds = CGDisplayBounds(id)
            let visibleBounds = isBuiltin
                ? try visibleQuartzBounds(displayID: id, displayBounds: bounds)
                : bounds
            return BuiltinDisplayInfo(
                id: id,
                bounds: bounds,
                visibleBounds: visibleBounds,
                isBuiltin: isBuiltin,
                isOnline: CGDisplayIsOnline(id) != 0,
                isActive: CGDisplayIsActive(id) != 0,
                isAsleep: CGDisplayIsAsleep(id) != 0,
                isInMirrorSet: CGDisplayIsInMirrorSet(id) != 0,
                isInHardwareMirrorSet: CGDisplayIsInHWMirrorSet(id) != 0
            )
        })
    }

    static func visibleFrame(for display: BuiltinDisplayInfo) -> CGRect {
        display.visibleBounds
    }

    static func fittedFrame(original: CGRect, visibleFrame: CGRect) -> CGRect {
        guard BuiltinDisplayRect(visibleFrame).valid, BuiltinDisplayRect(original).valid else {
            return visibleFrame
        }
        if visibleFrame.contains(original) { return original }
        return CGRect(
            origin: visibleFrame.origin,
            size: CGSize(
                width: min(original.width, visibleFrame.width),
                height: min(original.height, visibleFrame.height)
            )
        )
    }

    private static func visibleQuartzBounds(
        displayID: CGDirectDisplayID,
        displayBounds: CGRect
    ) throws -> CGRect {
        func screenNumber(_ screen: NSScreen) -> CGDirectDisplayID? {
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        }
        let screens = NSScreen.screens.filter { screenNumber($0) == displayID }
        let primaries = NSScreen.screens.filter { screenNumber($0) == CGMainDisplayID() }
        guard screens.count == 1, let screen = screens.first,
              primaries.count == 1, let primary = primaries.first,
              let quartz = quartzVisibleFrame(
                  appKitVisibleFrame: screen.visibleFrame,
                  primaryFrame: primary.frame,
                  displayBounds: displayBounds
              ) else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not map the unique built-in display to its visible area"
            )
        }
        return quartz
    }

    static func quartzVisibleFrame(
        appKitVisibleFrame: CGRect,
        primaryFrame: CGRect,
        displayBounds: CGRect
    ) -> CGRect? {
        guard primaryFrame.origin == .zero else { return nil }
        let quartz = CGRect(
            x: appKitVisibleFrame.minX,
            y: primaryFrame.maxY - appKitVisibleFrame.maxY,
            width: appKitVisibleFrame.width,
            height: appKitVisibleFrame.height
        )
        guard BuiltinDisplayRect(quartz).valid, displayBounds.contains(quartz) else { return nil }
        return quartz
    }
}

struct BuiltinDisplayRect: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        width = rect.size.width
        height = rect.size.height
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    var valid: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && width > 0 && height > 0
    }
}

struct ProcessStartIdentity: Codable, Equatable {
    let seconds: UInt64
    let microseconds: UInt32

    static func capture(pid: pid_t) -> ProcessStartIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard bytes == size, info.pbi_pid == UInt32(bitPattern: pid) else { return nil }
        return .init(seconds: info.pbi_start_tvsec, microseconds: UInt32(truncatingIfNeeded: info.pbi_start_tvusec))
    }

    static func exists(pid: pid_t) -> Bool? {
        errno = 0
        if kill(pid, 0) == 0 { return true }
        if errno == ESRCH { return false }
        return nil
    }
}

struct BuiltinDisplayOwner: Codable, Equatable {
    enum Kind: String, Codable {
        case task
        case connection
    }

    let kind: Kind
    let id: String

    static func current(
        connectionOwner: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> BuiltinDisplayOwner {
        if let task = environment["OPEN_COMPUTER_USE_TASK_ID"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty {
            return .init(kind: .task, id: task)
        }
        return .init(kind: .connection, id: connectionOwner)
    }
}

enum BuiltinDisplayPlacementPhase: String, Codable {
    case prepared
    case writingSize = "writing_size"
    case writingPosition = "writing_position"
    case placed
    case rollingBack = "rolling_back"
    case restoring
    case restored
    case released
    case rolledBack = "rolled_back"
    case restoreUncertain = "restore_uncertain"
    case identityUnknown = "identity_unknown"
}

struct BuiltinDisplayRecoveryRecord: Codable, Equatable {
    static let schemaName = "open-computer-use.builtin-display-recovery/v1"
    static let protocolVersion = 1

    var schema: String
    var protocolVersion: Int
    var owner: BuiltinDisplayOwner
    var pid: Int32
    var processStart: ProcessStartIdentity
    var windowID: UInt32
    var parentWindowID: UInt32
    var requestedWindowID: UInt32
    var phase: BuiltinDisplayPlacementPhase
    var originalFrame: BuiltinDisplayRect
    var builtinFrame: BuiltinDisplayRect
    var visibleFrame: BuiltinDisplayRect
    var displayID: UInt32
    var isBuiltin: Bool

    init(
        owner: BuiltinDisplayOwner,
        pid: pid_t,
        processStart: ProcessStartIdentity,
        windowID: CGWindowID,
        parentWindowID: CGWindowID,
        requestedWindowID: CGWindowID,
        phase: BuiltinDisplayPlacementPhase,
        originalFrame: CGRect,
        display: BuiltinDisplayInfo
    ) {
        schema = Self.schemaName
        protocolVersion = Self.protocolVersion
        self.owner = owner
        self.pid = pid
        self.processStart = processStart
        self.windowID = windowID
        self.parentWindowID = parentWindowID
        self.requestedWindowID = requestedWindowID
        self.phase = phase
        self.originalFrame = BuiltinDisplayRect(originalFrame)
        builtinFrame = BuiltinDisplayRect(display.bounds)
        visibleFrame = BuiltinDisplayRect(BuiltinDisplaySelector.visibleFrame(for: display))
        displayID = display.id
        isBuiltin = display.isBuiltin
    }

    var valid: Bool {
        schema == Self.schemaName
            && protocolVersion == Self.protocolVersion
            && pid > 0
            && windowID > 0
            && parentWindowID > 0
            && requestedWindowID > 0
            && displayID > 0
            && isBuiltin
            && originalFrame.valid
            && builtinFrame.valid
            && visibleFrame.valid
            && !owner.id.isEmpty
    }

    func withPhase(_ phase: BuiltinDisplayPlacementPhase) -> BuiltinDisplayRecoveryRecord {
        var record = self
        record.phase = phase
        return record
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case protocolVersion = "protocol_version"
        case owner
        case pid
        case processStart = "process_start"
        case windowID = "window_id"
        case parentWindowID = "parent_window_id"
        case requestedWindowID = "requested_window_id"
        case phase
        case originalFrame = "original_frame"
        case builtinFrame = "builtin_frame"
        case visibleFrame = "visible_frame"
        case displayID = "display_id"
        case isBuiltin = "is_builtin"
    }
}

struct BuiltinDisplayReceipt: Codable {
    static let schemaName = "open-computer-use.builtin-display-receipt/v1"

    let schema: String
    let protocolVersion: Int
    let operation: String
    let result: String
    let owner: BuiltinDisplayOwner
    let pid: Int32
    let processStart: ProcessStartIdentity
    let windowID: UInt32
    let parentWindowID: UInt32
    let requestedWindowID: UInt32
    let phase: BuiltinDisplayPlacementPhase
    let originalFrame: BuiltinDisplayRect
    let builtinFrame: BuiltinDisplayRect
    let visibleFrame: BuiltinDisplayRect
    let displayID: UInt32
    let isBuiltin: Bool
    let observedFrame: BuiltinDisplayRect?
    let message: String?

    init(
        operation: String,
        result: String,
        record: BuiltinDisplayRecoveryRecord,
        observedFrame: CGRect? = nil,
        message: String? = nil
    ) {
        schema = Self.schemaName
        protocolVersion = BuiltinDisplayRecoveryRecord.protocolVersion
        self.operation = operation
        self.result = result
        owner = record.owner
        pid = record.pid
        processStart = record.processStart
        windowID = record.windowID
        parentWindowID = record.parentWindowID
        requestedWindowID = record.requestedWindowID
        phase = record.phase
        originalFrame = record.originalFrame
        builtinFrame = record.builtinFrame
        visibleFrame = record.visibleFrame
        displayID = record.displayID
        isBuiltin = record.isBuiltin
        self.observedFrame = observedFrame.map(BuiltinDisplayRect.init)
        self.message = message
    }

    func jsonText() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    private enum CodingKeys: String, CodingKey {
        case schema
        case protocolVersion = "protocol_version"
        case operation
        case result
        case owner
        case pid
        case processStart = "process_start"
        case windowID = "window_id"
        case parentWindowID = "parent_window_id"
        case requestedWindowID = "requested_window_id"
        case phase
        case originalFrame = "original_frame"
        case builtinFrame = "builtin_frame"
        case visibleFrame = "visible_frame"
        case displayID = "display_id"
        case isBuiltin = "is_builtin"
        case observedFrame = "observed_frame"
        case message
    }
}

struct BuiltinDisplayPlacementFailure: Error, LocalizedError {
    let message: String
    let receipt: BuiltinDisplayReceipt?

    var errorDescription: String? {
        guard let receipt, let text = try? receipt.jsonText() else { return message }
        return "\(message); receipt=\(text)"
    }
}

protocol BuiltinDisplayRecoveryStoring {
    func all() throws -> [BuiltinDisplayRecoveryRecord]
    func find(windowID: CGWindowID) throws -> BuiltinDisplayRecoveryRecord?
    func save(_ record: BuiltinDisplayRecoveryRecord) throws
    func remove(windowID: CGWindowID) throws
}

final class FileBuiltinDisplayRecoveryStore: BuiltinDisplayRecoveryStoring {
    private let directory: URL
    private let lockDirectory: URL

    init(directory: URL) throws {
        self.directory = directory
        lockDirectory = directory.appendingPathComponent("locks", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: lockDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockDirectory.path)
    }

    static func defaultDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/open-computer-use/builtin-display-recovery", isDirectory: true)
    }

    func all() throws -> [BuiltinDisplayRecoveryRecord] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        return try entries
            .filter { $0.pathExtension == "json" }
            .map(decode)
            .sorted { $0.windowID < $1.windowID }
    }

    func find(windowID: CGWindowID) throws -> BuiltinDisplayRecoveryRecord? {
        let exact = fileURL(windowID: windowID)
        if FileManager.default.fileExists(atPath: exact.path) {
            return try decode(exact)
        }
        return nil
    }

    func save(_ record: BuiltinDisplayRecoveryRecord) throws {
        guard record.valid else {
            throw ComputerUseError.stateUnavailable("builtin_display refused an invalid recovery record")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        let file = fileURL(windowID: record.windowID)
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try fullSyncFileAndDirectory(file)
    }

    func remove(windowID: CGWindowID) throws {
        let file = fileURL(windowID: windowID)
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
            try fullSyncDirectory()
        }
    }

    func withLock<T>(windowID: CGWindowID, _ body: () throws -> T) throws -> T {
        let file = lockDirectory.appendingPathComponent("\(windowID).lock")
        let descriptor = Darwin.open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw ComputerUseError.stateUnavailable("builtin_display could not open its window recovery lock")
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw ComputerUseError.stateUnavailable("builtin_display could not acquire its window recovery lock")
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func fileURL(windowID: CGWindowID) -> URL {
        directory.appendingPathComponent("\(windowID).json")
    }

    private func decode(_ file: URL) throws -> BuiltinDisplayRecoveryRecord {
        let record = try JSONDecoder().decode(BuiltinDisplayRecoveryRecord.self, from: Data(contentsOf: file))
        guard record.valid else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display found an invalid recovery record for window_id \(record.windowID)"
            )
        }
        return record
    }

    private func fullSyncFileAndDirectory(_ file: URL) throws {
        let fileDescriptor = Darwin.open(file.path, O_RDONLY | O_CLOEXEC)
        guard fileDescriptor >= 0 else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not reopen its recovery record for durable storage"
            )
        }
        defer { close(fileDescriptor) }
        guard fcntl(fileDescriptor, F_FULLFSYNC) == 0 else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not durably sync its recovery record"
            )
        }
        try fullSyncDirectory()
    }

    private func fullSyncDirectory() throws {
        let directoryDescriptor = Darwin.open(
            directory.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC
        )
        guard directoryDescriptor >= 0 else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not open its recovery directory for durable storage"
            )
        }
        defer { close(directoryDescriptor) }
        guard fcntl(directoryDescriptor, F_FULLFSYNC) == 0 else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not durably sync its recovery directory"
            )
        }
    }
}

enum BuiltinWindowIdentity {
    case live
    case gone
    case unknown
}

enum BuiltinDisplaySheetParent {
    static func resolve(
        requestedWindowID: CGWindowID,
        parentWindowID: CGWindowID?,
        parentRole: String?,
        resolvedParentID: CGWindowID?,
        resolvedElementMatches: Bool
    ) throws -> CGWindowID {
        guard let parentWindowID, parentWindowID > 0,
              parentWindowID != requestedWindowID,
              parentRole == kAXWindowRole as String,
              resolvedParentID == parentWindowID,
              resolvedElementMatches else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display requires one confirmed parent window for a sheet"
            )
        }
        return parentWindowID
    }
}

struct BuiltinDisplayWindowHandle {
    let requestedWindowID: CGWindowID
    let windowID: CGWindowID
    let parentWindowID: CGWindowID
    let pid: pid_t
    let processStart: ProcessStartIdentity
    let readIdentity: () -> BuiltinWindowIdentity
    let readPlacementIdentity: () -> BuiltinWindowIdentity
    let readServerIdentity: () -> BuiltinWindowIdentity
    let readAXFrame: () -> CGRect?
    let readFrame: () -> CGRect?
    let setPosition: (CGPoint) throws -> Void
    let setSize: (CGSize) throws -> Void
    let setPlacementPosition: (CGPoint) throws -> Void
    let setPlacementSize: (CGSize) throws -> Void
    let settle: (() -> Bool) -> Bool

    static let moveSettle: TimeInterval = 2

    static func make(
        app: RunningAppDescriptor,
        requestedWindowID: CGWindowID,
        requestedWindow: AXUIElement,
        requireOnScreen: Bool = true
    ) throws -> BuiltinDisplayWindowHandle {
        guard requestedWindowID > 0,
              let processStart = ProcessStartIdentity.capture(pid: app.pid),
              SkyLightSPI.shared.windowID(for: requestedWindow) == requestedWindowID,
              case .found = serverWindowLookup(
                windowID: requestedWindowID,
                pid: app.pid,
                onScreenOnly: requireOnScreen
              ) else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not bind the exact PID and requested window_id"
            )
        }

        let role = stringValue(of: requestedWindow, attribute: kAXRoleAttribute)
        let target: AXUIElement
        let targetID: CGWindowID
        if role == kAXWindowRole as String {
            target = requestedWindow
            targetID = requestedWindowID
        } else if role == kAXSheetRole as String {
            guard let parent = parentWindow(of: requestedWindow),
                  let parentID = SkyLightSPI.shared.windowID(for: parent),
                  let parentContext = try? SnapshotBuilder.resolveTargetWindow(for: app, windowID: parentID) else {
                throw ComputerUseError.stateUnavailable("builtin_display could not resolve the sheet parent window")
            }
            _ = try BuiltinDisplaySheetParent.resolve(
                requestedWindowID: requestedWindowID,
                parentWindowID: parentID,
                parentRole: stringValue(of: parent, attribute: kAXRoleAttribute),
                resolvedParentID: parentContext.windowID,
                resolvedElementMatches: CFEqual(parentContext.windowElement, parent)
            )
            target = parent
            targetID = parentID
        } else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display requires an AXWindow; a sheet is moved only through its confirmed parent"
            )
        }

        AXUIElementSetMessagingTimeout(target, 2)
        func identity() -> BuiltinWindowIdentity {
            guard let currentStart = ProcessStartIdentity.capture(pid: app.pid) else {
                return ProcessStartIdentity.exists(pid: app.pid) == false ? .gone : .unknown
            }
            guard currentStart == processStart else { return .gone }
            guard stringValue(of: target, attribute: kAXRoleAttribute) == kAXWindowRole as String else {
                return .unknown
            }
            switch serverWindowLookup(windowID: targetID, pid: app.pid, onScreenOnly: false) {
            case .found:
                break
            case .missing:
                return .gone
            case .unavailable:
                return .unknown
            }
            guard let currentWindowID = SkyLightSPI.shared.windowID(for: target) else {
                return .unknown
            }
            guard currentWindowID == targetID else { return .unknown }
            switch serverWindowLookup(windowID: targetID, pid: app.pid, onScreenOnly: requireOnScreen) {
            case .found:
                return .live
            case .missing:
                return .unknown
            case .unavailable:
                return .unknown
            }
        }
        func placementIdentity() -> BuiltinWindowIdentity {
            let targetIdentity = identity()
            guard targetIdentity == .live else { return targetIdentity }
            guard requestedWindowID != targetID else { return .live }
            guard let currentStart = ProcessStartIdentity.capture(pid: app.pid) else {
                return ProcessStartIdentity.exists(pid: app.pid) == false ? .gone : .unknown
            }
            guard currentStart == processStart,
                  stringValue(of: requestedWindow, attribute: kAXRoleAttribute) == kAXSheetRole as String,
                  let parent = parentWindow(of: requestedWindow),
                  SkyLightSPI.shared.windowID(for: parent) == targetID else {
                return .unknown
            }
            switch serverWindowLookup(
                windowID: requestedWindowID,
                pid: app.pid,
                onScreenOnly: requireOnScreen
            ) {
            case .found:
                return .live
            case .missing:
                return .gone
            case .unavailable:
                return .unknown
            }
        }
        func currentFrame() -> CGRect? {
            guard identity() == .live,
                  case let .found(info) = serverWindowLookup(
                    windowID: targetID,
                    pid: app.pid,
                    onScreenOnly: requireOnScreen
                  ),
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: dictionary),
                  BuiltinDisplayRect(frame).valid else {
                return nil
            }
            return frame
        }
        func currentAXFrame() -> CGRect? {
            guard identity() == .live,
                  let point = axPoint(target, kAXPositionAttribute as String),
                  let size = axSize(target),
                  BuiltinDisplayRect(CGRect(origin: point, size: size)).valid else {
                return nil
            }
            return CGRect(origin: point, size: size)
        }
        func writePosition(_ point: CGPoint, placementChecked: Bool) throws {
            let state = placementChecked ? placementIdentity() : identity()
            guard state == .live else {
                throw ComputerUseError.stateUnavailable(
                    "builtin_display lost exact identity immediately before the position write"
                )
            }
            try setAXPosition(target, point)
        }
        func writeSize(_ size: CGSize, placementChecked: Bool) throws {
            let state = placementChecked ? placementIdentity() : identity()
            guard state == .live else {
                throw ComputerUseError.stateUnavailable(
                    "builtin_display lost exact identity immediately before the size write"
                )
            }
            try setAXSize(target, size)
        }

        return .init(
            requestedWindowID: requestedWindowID,
            windowID: targetID,
            parentWindowID: targetID,
            pid: app.pid,
            processStart: processStart,
            readIdentity: identity,
            readPlacementIdentity: placementIdentity,
            readServerIdentity: {
                processWindowIdentity(pid: app.pid, processStart: processStart, windowID: targetID)
            },
            readAXFrame: currentAXFrame,
            readFrame: currentFrame,
            setPosition: { point in
                try writePosition(point, placementChecked: false)
            },
            setSize: { size in
                try writeSize(size, placementChecked: false)
            },
            setPlacementPosition: { point in
                try writePosition(point, placementChecked: true)
            },
            setPlacementSize: { size in
                try writeSize(size, placementChecked: true)
            },
            settle: { condition in
                let deadline = Date().addingTimeInterval(moveSettle)
                repeat {
                    if condition() { return true }
                    Thread.sleep(forTimeInterval: 0.025)
                } while Date() < deadline
                return condition()
            }
        )
    }

    static func processWindowIdentity(
        pid: pid_t,
        processStart: ProcessStartIdentity,
        windowID: CGWindowID
    ) -> BuiltinWindowIdentity {
        guard let currentStart = ProcessStartIdentity.capture(pid: pid) else {
            return ProcessStartIdentity.exists(pid: pid) == false ? .gone : .unknown
        }
        guard currentStart == processStart else { return .gone }
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return .unknown
        }
        guard let info = list.first(where: {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
        }) else { return .gone }
        guard let owner = info[kCGWindowOwnerPID as String] as? NSNumber else { return .unknown }
        return owner.int32Value == pid ? .live : .gone
    }

    private static func parentWindow(of sheet: AXUIElement) -> AXUIElement? {
        var current = sheet
        for _ in 0..<5 {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &value) == .success,
                  let value,
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let parent = value as! AXUIElement
            if stringValue(of: parent, attribute: kAXRoleAttribute) == kAXWindowRole as String {
                return parent
            }
            current = parent
        }
        return nil
    }

    private enum ServerWindowLookup {
        case found([String: Any])
        case missing
        case unavailable
    }

    private static func serverWindowLookup(
        windowID: CGWindowID,
        pid: pid_t,
        onScreenOnly: Bool
    ) -> ServerWindowLookup {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return .unavailable
        }
        guard let info = list.first(where: {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID
                && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
        }) else {
            return .missing
        }
        return .found(info)
    }

    private static func stringValue(of element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func axPoint(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    private static func axSize(_ element: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    private static func setAXPosition(_ element: AXUIElement, _ point: CGPoint) throws {
        var mutable = point
        guard let value = AXValueCreate(.cgPoint, &mutable) else {
            throw ComputerUseError.message("builtin_display could not encode the window position")
        }
        let result = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
        guard result == .success else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not move the window (AXError \(result.rawValue))"
            )
        }
    }

    private static func setAXSize(_ element: AXUIElement, _ size: CGSize) throws {
        var mutable = size
        guard let value = AXValueCreate(.cgSize, &mutable) else {
            throw ComputerUseError.message("builtin_display could not encode the window size")
        }
        let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
        guard result == .success else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not resize the window (AXError \(result.rawValue))"
            )
        }
    }
}

enum BuiltinDisplayPlacementTransaction {
    static func place(
        window: BuiltinDisplayWindowHandle,
        display: BuiltinDisplayInfo,
        owner: BuiltinDisplayOwner,
        store: BuiltinDisplayRecoveryStoring,
        displayRefresh: (() throws -> BuiltinDisplayInfo)? = nil
    ) throws -> BuiltinDisplayReceipt {
        let start = TimingLog.now()
        let visible = BuiltinDisplaySelector.visibleFrame(for: display)
        if let existing = try store.find(windowID: window.windowID) {
            try validate(existing, owner: owner, window: window)
            guard existing.phase == .placed else {
                throw failure(
                    "builtin_display found an unresolved recovery record; restore or release that exact window_id before retrying",
                    record: existing,
                    result: "recovery_required"
                )
            }
            guard existing.displayID == display.id else {
                let retained = existing.withPhase(.identityUnknown)
                try store.save(retained)
                throw failure(
                    "builtin_display retained the existing record because the built-in display identity changed",
                    record: retained,
                    result: "identity_unknown"
                )
            }
            guard window.readIdentity() == .live, let frame = window.readFrame(),
                  visible.contains(frame) else {
                let retained = existing.withPhase(.identityUnknown)
                try store.save(retained)
                throw failure(
                    "builtin_display retained the existing record because live placement could not be confirmed",
                    record: retained,
                    result: "identity_unknown"
                )
            }
            TimingLog.log("builtin_display.place.already", since: start)
            return .init(operation: "place", result: "already_placed", record: existing, observedFrame: frame)
        }

        guard window.readIdentity() == .live,
              let originalAXFrame = window.readAXFrame(),
              let originalServerFrame = window.readFrame(),
              BuiltinDisplayRect(originalAXFrame).valid,
              BuiltinDisplayRect(originalServerFrame).valid,
              AgentWindowGeometry.sameFrame(originalAXFrame, originalServerFrame) else {
            throw failure(
                "builtin_display requires one consistent live AX/WindowServer frame before any write",
                record: nil,
                result: "identity_unknown"
            )
        }
        if visible.contains(originalServerFrame) {
            let receiptRecord = BuiltinDisplayRecoveryRecord(
                owner: owner,
                pid: window.pid,
                processStart: window.processStart,
                windowID: window.windowID,
                parentWindowID: window.parentWindowID,
                requestedWindowID: window.requestedWindowID,
                phase: .placed,
                originalFrame: originalAXFrame,
                display: display
            )
            try store.save(receiptRecord)
            TimingLog.log("builtin_display.place.contained", since: start)
            return .init(
                operation: "place",
                result: "already_contained",
                record: receiptRecord,
                observedFrame: originalServerFrame
            )
        }

        let target = BuiltinDisplaySelector.fittedFrame(original: originalAXFrame, visibleFrame: visible)
        var record = BuiltinDisplayRecoveryRecord(
            owner: owner,
            pid: window.pid,
            processStart: window.processStart,
            windowID: window.windowID,
            parentWindowID: window.parentWindowID,
            requestedWindowID: window.requestedWindowID,
            phase: .prepared,
            originalFrame: originalAXFrame,
            display: display
        )
        try store.save(record)

        do {
            guard window.readPlacementIdentity() == .live else {
                throw ComputerUseError.stateUnavailable(
                    "builtin_display lost the exact requested window before the first write"
                )
            }
            let observed = try applyPlacement(
                window: window,
                target: target,
                visible: visible,
                display: display,
                displayRefresh: displayRefresh,
                record: &record,
                store: store
            )
            record.phase = .placed
            try store.save(record)
            TimingLog.log("builtin_display.place", since: start)
            return .init(operation: "place", result: "placed", record: record, observedFrame: observed)
        } catch {
            try rollbackAfterPlacementFailure(
                cause: error,
                window: window,
                record: record,
                store: store
            )
        }
    }

    static func restore(
        record: BuiltinDisplayRecoveryRecord,
        window: BuiltinDisplayWindowHandle?,
        owner: BuiltinDisplayOwner,
        store: BuiltinDisplayRecoveryStoring
    ) throws -> BuiltinDisplayReceipt {
        let start = TimingLog.now()
        try validateOwner(record, owner: owner)
        guard let window else {
            let state = BuiltinDisplayWindowHandle.processWindowIdentity(
                pid: record.pid,
                processStart: record.processStart,
                windowID: record.windowID
            )
            if state == .gone {
                let retained = record.withPhase(.identityUnknown)
                try store.save(retained)
                throw failure(
                    "builtin_display cannot restore a closed window; release the exact retained record after inspection",
                    record: retained,
                    result: "identity_unknown"
                )
            }
            let retained = record.withPhase(.identityUnknown)
            try store.save(retained)
            throw failure(
                "builtin_display could not bind the recorded live window for restore",
                record: retained,
                result: "identity_unknown"
            )
        }
        try validate(record, owner: owner, window: window)

        switch window.readIdentity() {
        case .gone, .unknown:
            let retained = record.withPhase(.identityUnknown)
            try store.save(retained)
            throw failure(
                "builtin_display could not confirm the recorded live window; recovery record retained",
                record: retained,
                result: "identity_unknown"
            )
        case .live:
            break
        }

        if let frame = window.readFrame(), AgentWindowGeometry.sameFrame(frame, record.originalFrame.cgRect) {
            let completed = record.withPhase(.restored)
            try store.remove(windowID: record.windowID)
            TimingLog.log("builtin_display.restore.already", since: start)
            return .init(operation: "restore", result: "already_restored", record: completed, observedFrame: frame)
        }

        var restoring = record.withPhase(.restoring)
        try store.save(restoring)
        do {
            let frame = try writeExactOriginal(window: window, record: restoring)
            let completed = restoring.withPhase(.restored)
            try store.remove(windowID: record.windowID)
            TimingLog.log("builtin_display.restore", since: start)
            return .init(operation: "restore", result: "restored", record: completed, observedFrame: frame)
        } catch {
            let identity = window.readIdentity()
            let phase: BuiltinDisplayPlacementPhase = identity == .live ? .restoreUncertain : .identityUnknown
            restoring.phase = phase
            try store.save(restoring)
            throw failure(
                "builtin_display could not confirm the original complete frame; recovery record retained",
                record: restoring,
                result: phase == .identityUnknown ? "identity_unknown" : "restore_uncertain"
            )
        }
    }

    static func release(
        record: BuiltinDisplayRecoveryRecord,
        window: BuiltinDisplayWindowHandle?,
        owner: BuiltinDisplayOwner,
        store: BuiltinDisplayRecoveryStoring
    ) throws -> BuiltinDisplayReceipt {
        try validateOwner(record, owner: owner)
        if let window {
            try validate(record, owner: owner, window: window)
        }
        var identity = window?.readIdentity() ?? BuiltinDisplayWindowHandle.processWindowIdentity(
            pid: record.pid,
            processStart: record.processStart,
            windowID: record.windowID
        )
        if let window, identity == .gone {
            let serverIdentity = window.readServerIdentity()
            if serverIdentity != .gone {
                identity = .unknown
            }
        }
        switch identity {
        case .live:
            throw failure(
                "builtin_display release refuses a live window; restore its original frame first",
                record: record,
                result: "release_refused"
            )
        case .unknown:
            let retained = record.withPhase(.identityUnknown)
            try store.save(retained)
            throw failure(
                "builtin_display release could not confirm window identity; recovery record retained",
                record: retained,
                result: "identity_unknown"
            )
        case .gone:
            try store.remove(windowID: record.windowID)
            return .init(operation: "release", result: "released", record: record.withPhase(.released))
        }
    }

    private static func applyPlacement(
        window: BuiltinDisplayWindowHandle,
        target: CGRect,
        visible: CGRect,
        display: BuiltinDisplayInfo,
        displayRefresh: (() throws -> BuiltinDisplayInfo)?,
        record: inout BuiltinDisplayRecoveryRecord,
        store: BuiltinDisplayRecoveryStoring
    ) throws -> CGRect {
        try validateDisplay(display, refresh: displayRefresh)
        guard window.readPlacementIdentity() == .live else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display lost the exact requested window before writing"
            )
        }
        guard let current = window.readFrame(), BuiltinDisplayRect(current).valid else {
            throw ComputerUseError.stateUnavailable("builtin_display lost the target frame before writing")
        }

        if !AgentWindowGeometry.sameSize(current, target, tolerance: 1) {
            record.phase = .writingSize
            try store.save(record)
            try validateDisplay(display, refresh: displayRefresh)
            guard window.readPlacementIdentity() == .live else {
                throw ComputerUseError.stateUnavailable(
                    "builtin_display lost the exact requested window immediately before the size write"
                )
            }
            var writeError: Error?
            do { try window.setPlacementSize(target.size) } catch { writeError = error }
            let confirmed = window.settle {
                guard window.readPlacementIdentity() == .live,
                      let frame = window.readFrame() else { return false }
                return AgentWindowGeometry.sameSize(frame, target, tolerance: 1)
                    || visible.contains(frame)
            }
            guard confirmed,
                  window.readPlacementIdentity() == .live,
                  let observed = window.readFrame() else {
                let detail = writeError.flatMap { ($0 as? LocalizedError)?.errorDescription }
                    ?? "geometry did not settle"
                throw ComputerUseError.stateUnavailable(
                    "builtin_display size write remains unconfirmed: \(detail)"
                )
            }
            if visible.contains(observed) {
                try validateDisplay(display, refresh: displayRefresh)
                return observed
            }
        }

        record.phase = .writingPosition
        try store.save(record)
        try validateDisplay(display, refresh: displayRefresh)
        guard window.readPlacementIdentity() == .live else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display lost the exact requested window immediately before the position write"
            )
        }
        var positionError: Error?
        do { try window.setPlacementPosition(target.origin) } catch { positionError = error }
        guard let observed = settleContained(window: window, visible: visible) else {
            let detail = positionError.flatMap { ($0 as? LocalizedError)?.errorDescription }
                ?? "geometry did not settle"
            throw ComputerUseError.stateUnavailable(
                "builtin_display position write remains unconfirmed: \(detail)"
            )
        }
        try validateDisplay(display, refresh: displayRefresh)
        return observed
    }

    private static func validateDisplay(
        _ expected: BuiltinDisplayInfo,
        refresh: (() throws -> BuiltinDisplayInfo)?
    ) throws {
        guard let refresh else { return }
        let current = try refresh()
        guard current == expected else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display changed topology during placement; stop before treating geometry as confirmed"
            )
        }
    }

    private static func settleContained(
        window: BuiltinDisplayWindowHandle,
        visible: CGRect
    ) -> CGRect? {
        let observed = window.settle {
            guard window.readPlacementIdentity() == .live,
                  let frame = window.readFrame(), visible.contains(frame) else {
                return false
            }
            return true
        }
        guard observed,
              window.readPlacementIdentity() == .live,
              let frame = window.readFrame(), visible.contains(frame) else {
            return nil
        }
        return frame
    }

    private static func rollbackAfterPlacementFailure(
        cause: Error,
        window: BuiltinDisplayWindowHandle,
        record: BuiltinDisplayRecoveryRecord,
        store: BuiltinDisplayRecoveryStoring
    ) throws -> Never {
        var retained = record.withPhase(.rollingBack)
        try store.save(retained)
        do {
            _ = try writeExactOriginal(window: window, record: retained)
            retained.phase = .rolledBack
            try store.save(retained)
            try store.remove(windowID: retained.windowID)
            let detail = (cause as? LocalizedError)?.errorDescription ?? String(describing: cause)
            throw failure(
                "builtin_display placement failed (\(detail)) and the original complete frame was restored",
                record: retained,
                result: "rolled_back"
            )
        } catch let placementFailure as BuiltinDisplayPlacementFailure {
            throw placementFailure
        } catch {
            let identity = window.readIdentity()
            retained.phase = identity == .live ? .restoreUncertain : .identityUnknown
            try store.save(retained)
            let detail = (cause as? LocalizedError)?.errorDescription ?? String(describing: cause)
            throw failure(
                "builtin_display placement failed (\(detail)) and rollback could not be confirmed",
                record: retained,
                result: retained.phase == .identityUnknown ? "identity_unknown" : "restore_uncertain"
            )
        }
    }

    private static func writeExactOriginal(
        window: BuiltinDisplayWindowHandle,
        record: BuiltinDisplayRecoveryRecord
    ) throws -> CGRect {
        let writer = AgentWindowGeometryWriter(
            readFrame: {
                guard window.readIdentity() == .live else { return nil }
                return window.readFrame()
            },
            setPosition: window.setPosition,
            setSize: window.setSize,
            settle: window.settle
        )
        try writer.apply(record.originalFrame.cgRect, restoring: true)
        guard window.readIdentity() == .live,
              let frame = window.readFrame(),
              AgentWindowGeometry.sameFrame(frame, record.originalFrame.cgRect) else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display could not read back the original complete frame"
            )
        }
        return frame
    }

    private static func validate(
        _ record: BuiltinDisplayRecoveryRecord,
        owner: BuiltinDisplayOwner,
        window: BuiltinDisplayWindowHandle
    ) throws {
        try validateOwner(record, owner: owner)
        guard record.pid == window.pid,
              record.processStart == window.processStart,
              record.windowID == window.windowID,
              record.parentWindowID == window.parentWindowID else {
            throw failure(
                "builtin_display refused a PID or window identity that no longer matches the recovery record",
                record: record,
                result: "identity_unknown"
            )
        }
    }

    private static func validateOwner(
        _ record: BuiltinDisplayRecoveryRecord,
        owner: BuiltinDisplayOwner
    ) throws {
        guard record.owner == owner else {
            throw failure(
                "builtin_display recovery record belongs to another task or connection",
                record: record,
                result: "foreign_owner"
            )
        }
    }

    private static func failure(
        _ message: String,
        record: BuiltinDisplayRecoveryRecord?,
        result: String
    ) -> BuiltinDisplayPlacementFailure {
        .init(
            message: message,
            receipt: record.map {
                BuiltinDisplayReceipt(operation: "inspect", result: result, record: $0, message: message)
            }
        )
    }
}

final class BuiltinDisplayPlacementRegistry: @unchecked Sendable {
    static let shared = BuiltinDisplayPlacementRegistry()

    private let lock = NSLock()
    private let store: FileBuiltinDisplayRecoveryStore?
    private let storageError: Error?

    init(store: FileBuiltinDisplayRecoveryStore) {
        self.store = store
        storageError = nil
    }

    private init() {
        do {
            store = try FileBuiltinDisplayRecoveryStore(
                directory: FileBuiltinDisplayRecoveryStore.defaultDirectory()
            )
            storageError = nil
        } catch {
            store = nil
            storageError = error
        }
    }

    func findRecord(windowID: CGWindowID, owner: BuiltinDisplayOwner) throws -> BuiltinDisplayRecoveryRecord? {
        lock.lock()
        defer { lock.unlock() }
        return try findUnlocked(windowID: windowID, owner: owner)
    }

    func hasRecords(pid: pid_t) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let store = try requireStore()
        return try store.all().contains { $0.pid == pid }
    }

    func place(
        window: BuiltinDisplayWindowHandle,
        owner: BuiltinDisplayOwner
    ) throws -> BuiltinDisplayReceipt {
        lock.lock()
        defer { lock.unlock() }
        let store = try requireStore()
        return try store.withLock(windowID: window.windowID) {
            try BuiltinDisplayPlacementTransaction.place(
                window: window,
                display: try BuiltinDisplaySelector.current(),
                owner: owner,
                store: store,
                displayRefresh: BuiltinDisplaySelector.current
            )
        }
    }

    func restore(
        windowID: CGWindowID,
        window: BuiltinDisplayWindowHandle?,
        owner: BuiltinDisplayOwner,
        expectedRecord: BuiltinDisplayRecoveryRecord? = nil
    ) throws -> BuiltinDisplayReceipt {
        lock.lock()
        defer { lock.unlock() }
        let store = try requireStore()
        guard let record = try findUnlocked(windowID: windowID, owner: owner) else {
            throw ComputerUseError.invalidArguments("builtin_display restore has no recovery record for this window_id")
        }
        return try store.withLock(windowID: record.windowID) {
            guard let persisted = try store.find(windowID: record.windowID) else {
                throw ComputerUseError.stateUnavailable("builtin_display recovery record disappeared before restore")
            }
            if let expectedRecord, persisted != expectedRecord {
                throw ComputerUseError.stateUnavailable(
                    "builtin_display recovery record changed before restore; inspect the exact window again"
                )
            }
            return try BuiltinDisplayPlacementTransaction.restore(
                record: persisted,
                window: window,
                owner: owner,
                store: store
            )
        }
    }

    func release(
        windowID: CGWindowID,
        window: BuiltinDisplayWindowHandle?,
        owner: BuiltinDisplayOwner,
        expectedRecord: BuiltinDisplayRecoveryRecord? = nil
    ) throws -> BuiltinDisplayReceipt {
        lock.lock()
        defer { lock.unlock() }
        let store = try requireStore()
        guard let record = try findUnlocked(windowID: windowID, owner: owner) else {
            throw ComputerUseError.invalidArguments("builtin_display release has no recovery record for this window_id")
        }
        return try store.withLock(windowID: record.windowID) {
            guard let persisted = try store.find(windowID: record.windowID) else {
                throw ComputerUseError.stateUnavailable("builtin_display recovery record disappeared before release")
            }
            if let expectedRecord, persisted != expectedRecord {
                throw ComputerUseError.stateUnavailable(
                    "builtin_display recovery record changed before release; inspect the exact window again"
                )
            }
            return try BuiltinDisplayPlacementTransaction.release(
                record: persisted,
                window: window,
                owner: owner,
                store: store
            )
        }
    }

    private func findUnlocked(
        windowID: CGWindowID,
        owner: BuiltinDisplayOwner
    ) throws -> BuiltinDisplayRecoveryRecord? {
        let store = try requireStore()
        guard let record = try store.find(windowID: windowID) else { return nil }
        guard record.owner == owner else {
            throw BuiltinDisplayPlacementFailure(
                message: "builtin_display recovery record belongs to another task or connection",
                receipt: .init(
                    operation: "inspect",
                    result: "foreign_owner",
                    record: record,
                    message: "builtin_display recovery record belongs to another task or connection"
                )
            )
        }
        return record
    }

    private func requireStore() throws -> FileBuiltinDisplayRecoveryStore {
        guard let store else {
            throw ComputerUseError.stateUnavailable(
                "builtin_display recovery storage is unavailable: \(storageError?.localizedDescription ?? "unknown error")"
            )
        }
        return store
    }
}
