import Foundation

/// Reads the entitlements of the profile that the re-signing tool embedded next to a binary.
/// A profile is a CMS envelope around an XML property list; only that list is parsed, and a
/// profile is evidence about the signature, never authority to open a container.
enum ProvisioningProfile {
    struct Entitlements: Sendable, Equatable {
        let teamIdentifier: String?
        let groups: Set<String>
    }

    static let embeddedName = "embedded.mobileprovision"
    private static let maximumBytes = 1_048_576

    static func read(at url: URL) -> Entitlements? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty,
              data.count <= maximumBytes,
              let list = propertyList(in: data),
              let object = try? PropertyListSerialization.propertyList(from: list, options: [], format: nil),
              let values = object as? [String: Any],
              let entitlements = values["Entitlements"] as? [String: Any] else { return nil }
        let groups = entitlements["com.apple.security.application-groups"] as? [String] ?? []
        return Entitlements(
            teamIdentifier: entitlements["com.apple.developer.team-identifier"] as? String,
            groups: Set(groups.filter(SharedContainer.isValidGroupName))
        )
    }

    /// The envelope keeps the plist verbatim, so the bounded `<?xml` … `</plist>` slice is the list.
    private static func propertyList(in data: Data) -> Data? {
        let start = Data("<?xml".utf8)
        let end = Data("</plist>".utf8)
        guard let opening = data.range(of: start)?.lowerBound,
              let closing = data.range(of: end, in: opening..<data.endIndex)?.upperBound else { return nil }
        return data[opening..<closing]
    }
}
