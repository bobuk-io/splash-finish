import BobukCore
import Foundation

/// `splash-finish.mcpb`: an MCP Bundle (manifest 0.3) that adds the `ask_choice` server to
/// Claude Desktop.
///
/// MCPB 0.3 expects the entry point inside the bundle, so the bundle carries a small wrapper
/// script that runs `<executable> mcp` from the installed app. Opening the file shows Claude's
/// install dialog; the extension is removed in Claude → Settings → Extensions.
public enum MCPBundle {
    public static let fileName = "splash-finish.mcpb"
    public static let manifestVersion = "0.3"
    public static let entryPoint = "server/splash-finish-mcp"
    public static let wrapperMarker = "# Managed by Splash Finish"

    public static func manifest(version: String) -> [String: Any] {
        [
            "manifest_version": manifestVersion,
            "name": "splash-finish",
            "display_name": "Splash Finish",
            "version": semver(version),
            "description": "Ask the person a question with choices in Splash Finish and get the answer back.",
            "long_description": """
                Adds the ask_choice tool. Claude shows a question with choices as a card in Splash Finish, \
                the native macOS inbox for AI agents, and gets the chosen labels back. Requires Splash Finish.app.
                """,
            "author": ["name": "bobuk.io", "url": "https://bobuk.io"],
            "homepage": "https://bobuk.io/apps/splash-finish/",
            "support": "https://bobuk.io/apps/splash-finish/support/",
            "repository": ["type": "git", "url": "https://github.com/bobuk-io/splash-finish"],
            "license": "0BSD",
            "server": [
                "type": "binary",
                "entry_point": entryPoint,
                "mcp_config": ["command": "${__dirname}/" + entryPoint, "args": [String](), "env": [String: String]()] as [String: Any]
            ] as [String: Any],
            "tools": [["name": MCP.toolName, "description": "Ask the person a question with choices and wait for the answer."]],
            "compatibility": ["platforms": ["darwin"]],
            "keywords": ["questions", "choices", "macos", "inbox"]
        ]
    }

    /// Runs `splash-finish mcp` from the app at `executable`.
    public static func wrapper(executable: String) -> String {
        let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
            #!/bin/sh
            \(wrapperMarker). Runs `splash-finish mcp` from the installed app.
            exec \(quoted) mcp "$@"

            """
    }

    /// MCPB versions are semver; a version such as `0.3` becomes `0.3.0`.
    static func semver(_ version: String) -> String {
        let parts = version.split(separator: "-", maxSplits: 1)
        var numbers = parts.first.map { $0.split(separator: ".").map(String.init) } ?? []
        guard !numbers.isEmpty, numbers.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return "0.0.0" }
        while numbers.count < 3 { numbers.append("0") }
        return numbers.prefix(3).joined(separator: ".") + (parts.count == 2 ? "-" + parts[1] : "")
    }

    /// The bundle's bytes: `manifest.json` and the wrapper, in a zip archive.
    public static func archive(executable: String, version: String) throws -> Data {
        let manifest = try JSONSerialization.data(withJSONObject: manifest(version: version),
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([10])
        return Zip.archive([
            .init(path: "manifest.json", data: manifest, mode: 0o100644),
            .init(path: "server/", data: Data(), mode: 0o040755),
            .init(path: entryPoint, data: Data(wrapper(executable: executable).utf8), mode: 0o100755)
        ])
    }

    /// Writes the bundle to `url` (mode 0600).
    public static func build(executable: String, version: String, to url: URL) throws {
        try SafeFile.write(try archive(executable: executable, version: version), to: url)
    }
}

/// A minimal zip writer: stored entries, Unix modes, UTF-8 names, fixed timestamps.
enum Zip {
    struct Entry {
        var path: String
        var data: Data
        var mode: UInt32
    }

    static func archive(_ entries: [Entry]) -> Data {
        var output = Data(), central = Data()
        func u16(_ value: Int, into data: inout Data) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32, into data: inout Data) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let dosTime = 0, dosDate = (1 << 5) | 1 // 1980-01-01 00:00
        for entry in entries {
            let name = Data(entry.path.utf8)
            let crc = crc32(entry.data)
            let offset = UInt32(output.count)
            u32(0x04034b50, into: &output)
            u16(20, into: &output); u16(0x0800, into: &output); u16(0, into: &output)
            u16(dosTime, into: &output); u16(dosDate, into: &output)
            u32(crc, into: &output); u32(UInt32(entry.data.count), into: &output); u32(UInt32(entry.data.count), into: &output)
            u16(name.count, into: &output); u16(0, into: &output)
            output.append(name); output.append(entry.data)

            u32(0x02014b50, into: &central)
            u16((3 << 8) | 20, into: &central); u16(20, into: &central); u16(0x0800, into: &central); u16(0, into: &central)
            u16(dosTime, into: &central); u16(dosDate, into: &central)
            u32(crc, into: &central); u32(UInt32(entry.data.count), into: &central); u32(UInt32(entry.data.count), into: &central)
            u16(name.count, into: &central); u16(0, into: &central); u16(0, into: &central)
            u16(0, into: &central); u16(0, into: &central)
            u32(entry.mode << 16, into: &central)
            u32(offset, into: &central)
            central.append(name)
        }
        let centralOffset = UInt32(output.count)
        output.append(central)
        u32(0x06054b50, into: &output)
        u16(0, into: &output); u16(0, into: &output)
        u16(entries.count, into: &output); u16(entries.count, into: &output)
        u32(UInt32(central.count), into: &output); u32(centralOffset, into: &output)
        u16(0, into: &output)
        return output
    }

    private static let table: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 != 0 ? 0xEDB88320 ^ (value >> 1) : value >> 1 }
        return value
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}
