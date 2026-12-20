import AppKit

/// Which Space each display is showing, keyed by a stable Space UUID.
/// macOS has no public API for this; SkyLight's CGSCopyManagedDisplaySpaces is what every Spaces-aware
/// utility uses. It's looked up at runtime, so if a future macOS removes it Veneer falls back to
/// "Same on All Spaces" instead of crashing.
enum Spaces {
    private typealias MainConn = @convention(c) () -> Int32
    private typealias CopySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let fns: (MainConn, CopySpaces)? = {
        let h = dlopen(nil, RTLD_NOW)
        guard let a = dlsym(h, "CGSMainConnectionID"), let b = dlsym(h, "CGSCopyManagedDisplaySpaces") else { return nil }
        return (unsafeBitCast(a, to: MainConn.self), unsafeBitCast(b, to: CopySpaces.self))
    }()

    static var available: Bool { fns != nil }

    /// screen uuid -> current Space id. With "Displays have separate Spaces" off, every screen shares one Space.
    static func current() -> [String: String] {
        guard let (conn, copy) = fns, let arr = copy(conn())?.takeRetainedValue() as? [[String: Any]] else { return [:] }
        var out: [String: String] = [:]
        var shared: String?
        for disp in arr {
            guard let cur = disp["Current Space"] as? [String: Any] else { continue }
            var id = cur["uuid"] as? String ?? ""
            if id.isEmpty { id = "managed-\(cur["ManagedSpaceID"] as? Int ?? 0)" }   // the first desktop has no uuid
            let display = disp["Display Identifier"] as? String ?? "Main"
            if display == "Main" { shared = id } else { out[display.uppercased()] = id }
        }
        if let shared { for s in NSScreen.screens where out[s.uuid.uppercased()] == nil { out[s.uuid.uppercased()] = shared } }
        return out
    }

    static func current(for screen: NSScreen) -> String? { current()[screen.uuid.uppercased()] }
}
