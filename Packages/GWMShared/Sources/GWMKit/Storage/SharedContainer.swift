import Foundation

/// Both processes resolve the same installed pair. Never enumerate other extensions,
/// provisioning profiles or containers to discover a group.
enum SharedContainer {
    struct Grants: Sendable {
        let bundleID: String
        let team: String
        let groups: Set<String>
    }

    static func resolve(configured: String, main: Bundle, role: AppBootstrap.Role? = nil) throws -> StorageLayout {
        let current = main.bundleURL.standardizedFileURL
        let isWidget = current.pathExtension == "appex"
        guard role == nil || role == (isWidget ? .widget : .app) else { throw StorageError.noCommonGroup }
        let hostURL = isWidget ? current.deletingLastPathComponent().deletingLastPathComponent() : current
        let widgetURL = hostURL.appendingPathComponent("PlugIns/CarKeyWidget.appex", isDirectory: true)
        guard hostURL.pathExtension == "app", !isWidget || current.path == widgetURL.path,
              let host = Bundle(url: hostURL), let widget = Bundle(url: widgetURL),
              let hostID = host.bundleIdentifier, let widgetID = widget.bundleIdentifier,
              widgetID == hostID + ".CarKeyWidget",
              let info = widget.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
              info["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension",
              [host, widget].allSatisfy({ bundle in
                  let group = bundle.object(forInfoDictionaryKey: "GWMGroupID") as? String
                  return group?.trimmingCharacters(in: .whitespacesAndNewlines) == configured
              }),
              let hostExecutable = host.executableURL, let widgetExecutable = widget.executableURL,
              hostExecutable.lastPathComponent == "GwmIbeacon", widgetExecutable.lastPathComponent == "CarKeyWidget",
              hostExecutable.resolvingSymlinksInPath().path == hostURL.resolvingSymlinksInPath().path + "/GwmIbeacon",
              widgetExecutable.resolvingSymlinksInPath().path == hostURL.resolvingSymlinksInPath().path +
                  "/PlugIns/CarKeyWidget.appex/CarKeyWidget" else {
            throw StorageError.noCommonGroup
        }
        let packageDate = try hostURL.resourceValues(forKeys: [.creationDateKey]).creationDate
        return try resolve(configured: configured, host: signedGrants(at: hostExecutable, bundleID: hostID),
                           widget: signedGrants(at: widgetExecutable, bundleID: widgetID), packageDate: packageDate) {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    }

    /// Missing signature metadata can never authorize a guessed name. In particular,
    /// a simulator build may only use the explicitly configured group via the OS.
    static func resolve(configured: String, host: Grants?, widget: Grants?, packageDate: Date? = nil,
                        container: (String) throws -> URL?) throws -> StorageLayout {
        guard configured.hasPrefix("group."), validIdentifier(configured) else { throw StorageError.noCommonGroup }
        let selected: String
        if let host, let widget {
            guard validIdentifier(host.bundleID), widget.bundleID == host.bundleID + ".CarKeyWidget",
                  host.team == widget.team, host.team.utf8.count == 10,
                  host.team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
                throw StorageError.noCommonGroup
            }
            let common = host.groups.intersection(widget.groups)
            if common.contains(configured) {
                selected = configured
            } else {
                // Only exact bundle or signing-team derivations. Prefix matches are not ownership.
                let owned = "group." + host.bundleID
                let candidates = common.intersection([owned, owned + "." + host.team, configured + "." + host.team])
                guard candidates.count == 1, let candidate = candidates.first, validIdentifier(candidate) else {
                    throw StorageError.noCommonGroup
                }
                selected = candidate
            }
        } else {
            guard host == nil, widget == nil else { throw StorageError.noCommonGroup }
            selected = configured
        }
        guard let url = try container(selected) else { throw StorageError.missingContainer }
        return StorageLayout(root: url, location: .shared, packageDate: packageDate)
    }

    private static func validIdentifier(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") && !name.hasSuffix(".") && !name.contains("..") &&
            name.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }
    }

    /// iOS has no public SecStaticCode API. Read only the load-command headers
    /// and the XML entitlement slot of the installed, thin 64-bit executable.
    /// This narrows the allowed name. The OS still enforces container access.
    static func signedGrants(at url: URL, bundleID: String) throws -> Grants? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        func read(_ offset: Int, _ count: Int) throws -> Data {
            guard offset >= 0, count > 0, count <= 1_048_576, UInt64(offset + count) <= length else {
                throw StorageError.noCommonGroup
            }
            try file.seek(toOffset: UInt64(offset))
            guard let data = try file.read(upToCount: count), data.count == count else { throw StorageError.noCommonGroup }
            return data
        }
        let header = try read(0, 32)
        guard header.little(0) == 0xfeedfacf, header.little(12) == 2 else { return nil }
        let commands = header.little(16)
        let end = 32 + header.little(20)
        guard commands <= 2048, end <= 1_048_576, UInt64(end) <= length else { throw StorageError.noCommonGroup }
        var cursor = 32
        var signature: (offset: Int, size: Int)?
        for _ in 0..<commands {
            guard cursor + 8 <= end else { throw StorageError.noCommonGroup }
            let command = try read(cursor, 8)
            let size = command.little(4)
            guard size >= 8, size.isMultiple(of: 8), cursor + size <= end else { throw StorageError.noCommonGroup }
            if command.little(0) == 0x1d { // LC_CODE_SIGNATURE
                guard signature == nil, size == 16 else { throw StorageError.noCommonGroup }
                let range = try read(cursor + 8, 8)
                signature = (range.little(0), range.little(4))
            }
            cursor += size
        }
        guard cursor == end else { throw StorageError.noCommonGroup }
        guard let signature else { return nil }
        let start = signature.offset
        guard start >= end, signature.size >= 12, UInt64(start + signature.size) <= length else {
            throw StorageError.noCommonGroup
        }
        let blob = try read(start, 12)
        let size = blob.big(4)
        let count = blob.big(8)
        guard blob.big(0) == 0xfade0cc0, count <= 128, 12 + count * 8 <= size, size <= signature.size else {
            throw StorageError.noCommonGroup
        }
        var slot: Int?
        for index in 0..<count {
            let item = try read(start + 12 + index * 8, 8)
            if item.big(0) == 5 { // CSSLOT_ENTITLEMENTS
                guard slot == nil else { throw StorageError.noCommonGroup }
                slot = item.big(4)
            }
        }
        guard let slot else { return nil }
        guard slot >= 12 + count * 8, slot + 8 <= size else { throw StorageError.noCommonGroup }
        let entitlement = try read(start + slot, 8)
        let bytes = entitlement.big(4)
        guard entitlement.big(0) == 0xfade7171, bytes > 8, slot + bytes <= size else { throw StorageError.noCommonGroup }
        let data = try read(start + slot + 8, bytes - 8)
        guard let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw StorageError.noCommonGroup
        }
        guard let team = values["com.apple.developer.team-identifier"] as? String else { return nil }
        guard let app = values["application-identifier"] as? String, let separator = app.firstIndex(of: "."),
              separator != app.startIndex, app[app.index(after: separator)...] == bundleID else {
            throw StorageError.noCommonGroup
        }
        return Grants(bundleID: bundleID, team: team,
                      groups: Set(values["com.apple.security.application-groups"] as? [String] ?? []))
    }
}

private extension Data {
    func little(_ offset: Int) -> Int {
        Int(UInt32(littleEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }))
    }

    func big(_ offset: Int) -> Int {
        Int(UInt32(bigEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }))
    }
}
