import Foundation

/// Both processes resolve the same installed pair. Signature and profile entitlements only rank
/// candidates: a shared signing certificate authorizes app groups that no configured value can
/// predict, so the OS container plus a write probe is the only authority.
enum SharedContainer {
    /// What one installed binary claims. A nil set means that source could not be read.
    struct Grants: Sendable, Equatable {
        let bundleID: String
        let team: String?
        let signatureGroups: Set<String>?
        let profileGroups: Set<String>?

        init(bundleID: String, team: String? = nil, signatureGroups: Set<String>? = nil,
             profileGroups: Set<String>? = nil) {
            self.bundleID = bundleID
            self.team = team
            self.signatureGroups = signatureGroups
            self.profileGroups = profileGroups
        }

        /// Both sources state the same authorization, as a correctly signed pair does.
        init(bundleID: String, team: String, groups: Set<String>) {
            self.init(bundleID: bundleID, team: team, signatureGroups: groups, profileGroups: groups)
        }

        var claimedGroups: Set<String> { (signatureGroups ?? []).union(profileGroups ?? []) }
    }

    /// Resolution failed, but the report still explains which candidates the system refused.
    struct Failure: Error, Equatable, Sendable {
        let reason: StorageError
        let report: ContainerReport
    }

    struct SignatureEntitlements: Sendable, Equatable {
        let groups: Set<String>
        let team: String?
    }

    /// Shared containers are the only writable state the OS grants; every file lives under this
    /// directory so another app signed with the same shared certificate cannot overwrite it.
    static let namespace = "GwmIbeacon"
    static let probeName = ".gwm-group-probe"
    private static let maximumImageBytes = 134_217_728

    static func resolve(configured: String, main: Bundle, role: AppBootstrap.Role? = nil) throws -> StorageLayout {
        let current = main.bundleURL.standardizedFileURL
        let isWidget = current.pathExtension == "appex"
        guard role == nil || role == (isWidget ? .widget : .app) else { throw StorageError.noCommonGroup }
        let hostURL = isWidget ? current.deletingLastPathComponent().deletingLastPathComponent() : current
        let widgetURL = hostURL.appendingPathComponent("PlugIns/CarKeyWidget.appex", isDirectory: true)
        // The pair is structural: this app must contain that WidgetKit extension.
        guard hostURL.pathExtension == "app", !isWidget || current.path == widgetURL.path,
              let host = Bundle(url: hostURL), let widget = Bundle(url: widgetURL),
              let extensionInfo = widget.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
              extensionInfo["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension" else {
            throw StorageError.noCommonGroup
        }
        let packageDate = try hostURL.resourceValues(forKeys: [.creationDateKey]).creationDate
        return try resolve(configured: configured, host: grants(for: host), widget: grants(for: widget),
                           packageDate: packageDate) { identifier in
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
        }
    }

    /// The configured name is a preference and a hint, not a requirement: a re-signing tool
    /// replaces both the entitlements and the profile, so the installed pair decides instead.
    static func resolve(configured: String, host: Grants, widget: Grants, packageDate: Date? = nil,
                        container: (String) throws -> URL?) throws -> StorageLayout {
        guard isValidGroupName(configured) else {
            throw Failure(reason: .noCommonGroup, report: ContainerReport(notes: ["configured group name invalid"]))
        }
        var notes = unresolvedSources(host: host, widget: widget)
        let comparable = !(host.team != nil && widget.team != nil && host.team != widget.team)
        if !comparable { notes.append("signing teams differ") }
        let candidates = orderedCandidates(configured: configured, host: host, widget: widget, evidence: comparable)
        let names = candidates.map(\.group)
        var attempts: [ContainerReport.Attempt] = []
        var containers: [String: URL?] = [:]

        /// One OS lookup per candidate: the existing-data pass and the ordered pass share it.
        func containerURL(_ group: String) throws -> URL? {
            if let cached = containers[group] { return cached }
            let url = try container(group)
            containers.updateValue(url, forKey: group)
            return url
        }

        func attempt(_ candidate: (group: String, source: GroupSource), existingOnly: Bool) throws -> StorageLayout? {
            guard let root = try containerURL(candidate.group) else {
                if !existingOnly {
                    attempts.append(.init(group: candidate.group, source: candidate.source, container: false, writable: false))
                }
                return nil
            }
            let namespaced = root.appendingPathComponent(namespace, isDirectory: true)
            if existingOnly,
               !FileManager.default.fileExists(atPath: namespaced.appendingPathComponent(StorageSelection.installation).path) {
                return nil
            }
            guard try writable(root) else {
                attempts.append(.init(group: candidate.group, source: candidate.source, container: true, writable: false))
                return nil
            }
            attempts.append(.init(group: candidate.group, source: candidate.source, container: true, writable: true))
            return StorageLayout(root: namespaced, location: .shared, packageDate: packageDate,
                                 group: candidate.group, groupSource: candidate.source,
                                 report: ContainerReport(chosen: candidate.group, source: candidate.source,
                                                         candidates: names, attempts: attempts, notes: notes))
        }

        // A container that already holds this app's data wins, so a resigning tool that newly
        // authorizes the group it used before cannot silently strand the migration.
        for existingOnly in [true, false] {
            for candidate in candidates {
                if let layout = try attempt(candidate, existingOnly: existingOnly) { return layout }
            }
        }
        throw Failure(reason: .missingContainer,
                      report: ContainerReport(candidates: names, attempts: attempts, notes: notes))
    }

    /// Ordered so both processes reach the same name from the same installed pair.
    private static func orderedCandidates(configured: String, host: Grants, widget: Grants,
                                          evidence: Bool) -> [(group: String, source: GroupSource)] {
        var ordered: [(String, GroupSource)] = [(configured, .configured)]
        if evidence {
            for group in intersection(host.signatureGroups, widget.signatureGroups) {
                ordered.append((group, .signature))
            }
            for group in intersection(host.profileGroups, widget.profileGroups) {
                ordered.append((group, .profile))
            }
            for group in intersection(host.claimedGroups, widget.claimedGroups) {
                ordered.append((group, .mixed))
            }
            // One readable side still names a real authorization, for example an extension whose
            // profile was stripped while the host kept it.
            for group in host.claimedGroups.union(widget.claimedGroups).sorted() {
                ordered.append((group, .derived))
            }
        }
        ordered.append(("group." + host.bundleID, .derived))
        if let team = host.team ?? widget.team {
            ordered.append(("group." + host.bundleID + "." + team, .derived))
        }
        var seen = Set<String>()
        return ordered.filter { isValidGroupName($0.0) && seen.insert($0.0).inserted }
    }

    private static func intersection(_ lhs: Set<String>?, _ rhs: Set<String>?) -> [String] {
        guard let lhs, let rhs else { return [] }
        return lhs.intersection(rhs).sorted()
    }

    private static func unresolvedSources(host: Grants, widget: Grants) -> [String] {
        var notes: [String] = []
        if host.signatureGroups == nil { notes.append("app code signature entitlements unreadable") }
        if widget.signatureGroups == nil { notes.append("widget code signature entitlements unreadable") }
        if host.profileGroups == nil { notes.append("app embedded profile unreadable") }
        if widget.profileGroups == nil { notes.append("widget embedded profile unreadable") }
        return notes
    }

    /// The OS creates the container only for an entitlement it granted; a write verifies it.
    private static func writable(_ container: URL) throws -> Bool {
        let probe = container.appendingPathComponent(probeName, isDirectory: false)
        do {
            try Data("ok".utf8).write(to: probe, options: .atomic)
            try? FileManager.default.removeItem(at: probe)
            return true
        } catch let error as CocoaError where [.fileWriteNoPermission, .fileReadNoPermission].contains(error.code) {
            throw StorageError.protectedData
        } catch let error as POSIXError where [.EACCES, .EPERM].contains(error.code) {
            throw StorageError.protectedData
        } catch {
            return false
        }
    }

    static func isValidGroupName(_ name: String) -> Bool {
        let prefix = "group."
        guard name.hasPrefix(prefix), name.utf8.count > prefix.utf8.count + 1, name.utf8.count <= 255,
              !name.contains(".."), !name.hasSuffix(".") else { return false }
        return name.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) ||
                byte == 45 || byte == 46
        }
    }

    private static func grants(for bundle: Bundle) -> Grants {
        let signature = bundle.executableURL.flatMap { signatureEntitlements(at: $0) }
        let profile = ProvisioningProfile.read(at: bundle.bundleURL.appendingPathComponent(ProvisioningProfile.embeddedName))
        return Grants(bundleID: bundle.bundleIdentifier ?? "",
                      team: signature?.team ?? profile?.teamIdentifier,
                      signatureGroups: signature?.groups,
                      profileGroups: profile?.groups)
    }

    /// iOS has no public SecStaticCode API. Read only the load-command headers, the entitlements
    /// slot of the embedded signature and the XML list inside it. Never a guess on failure.
    static func signatureEntitlements(at url: URL) -> SignatureEntitlements? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= 32, data.count <= maximumImageBytes else { return nil }
        func little(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            return Int(UInt32(littleEndian: value))
        }
        func big(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 4 <= data.count else { return nil }
            let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            return Int(UInt32(bigEndian: value))
        }
        guard little(0) == 0xfeedfacf, little(12) == 2, // MH_MAGIC_64, MH_EXECUTE
              let commands = little(16), let commandBytes = little(20) else { return nil }
        let end = 32 + commandBytes
        guard commands <= 4096, end <= data.count else { return nil }
        var cursor = 32
        var signature: (offset: Int, size: Int)?
        for _ in 0..<commands {
            guard let command = little(cursor), let size = little(cursor + 4) else { return nil }
            guard size >= 8, size.isMultiple(of: 8), cursor + size <= end else { return nil }
            if command == 0x1d { // LC_CODE_SIGNATURE
                guard signature == nil, size == 16,
                      let offset = little(cursor + 8), let length = little(cursor + 12) else { return nil }
                signature = (offset, length)
            }
            cursor += size
        }
        guard cursor == end, let signature, signature.size >= 12,
              signature.offset >= end, signature.offset + signature.size <= data.count else { return nil }
        let start = signature.offset
        guard big(start) == 0xfade0cc0, let blobSize = big(start + 4), let count = big(start + 8),
              count <= 128, 12 + count * 8 <= blobSize, blobSize <= signature.size else { return nil }
        var slot: Int?
        for index in 0..<count {
            guard let type = big(start + 12 + index * 8),
                  let offset = big(start + 16 + index * 8) else { return nil }
            if type == 5 { // CSSLOT_ENTITLEMENTS
                guard slot == nil else { return nil }
                slot = offset
            }
        }
        guard let slot, slot >= 12 + count * 8, slot + 8 <= blobSize,
              big(start + slot) == 0xfade7171, let length = big(start + slot + 4),
              length > 8, slot + length <= blobSize else { return nil }
        let list = Data(data[(start + slot + 8)..<(start + slot + length)])
        guard let object = try? PropertyListSerialization.propertyList(from: list, options: [], format: nil),
              let values = object as? [String: Any] else { return nil }
        let groups = values["com.apple.security.application-groups"] as? [String] ?? []
        return SignatureEntitlements(groups: Set(groups.filter(isValidGroupName)),
                                     team: values["com.apple.developer.team-identifier"] as? String)
    }
}
