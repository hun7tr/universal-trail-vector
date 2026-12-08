import Dispatch
import Foundation

/// Where the tool writes. Results go to `out`; progress notes, warnings and
/// errors go to `err`, so that `--json` output can be piped. Safe to use from
/// several threads at once.
public final class Console {
    private let lock = NSLock()
    private let writeOut: (String) -> Void
    private let writeErr: (String) -> Void

    /// Each closure receives one line without the line break.
    public init(out: @escaping (String) -> Void, err: @escaping (String) -> Void) {
        writeOut = out
        writeErr = err
    }

    /// Standard output and standard error.
    public static let standard = Console(
        out: { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) },
        err: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    )

    func print(_ text: String = "") {
        lock.lock()
        defer { lock.unlock() }
        writeOut(text)
    }

    func error(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        writeErr(text)
    }
}

/// Number and table formatting for the text output.
enum Text {
    static func fixed(_ value: Double, _ digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }

    /// 1234567 -> "1,234,567"
    static func grouped(_ n: Int) -> String {
        let digits = String(n.magnitude)
        var out = ""
        for (i, c) in digits.enumerated() {
            if i > 0, (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(c)
        }
        return n < 0 ? "-" + out : out
    }

    static func bytes(_ n: Int) -> String {
        if n >= 1_000_000 { return "\(fixed(Double(n) / 1e6, 2)) MB" }
        if n >= 1000 { return "\(fixed(Double(n) / 1e3, 1)) KB" }
        return "\(n) B"
    }

    static func distance(_ meters: Double) -> String {
        if meters >= 100_000 { return "\(grouped(Int((meters / 1000).rounded()))) km" }
        if meters >= 1000 { return "\(fixed(meters / 1000, 2)) km" }
        return "\(Int(meters.rounded())) m"
    }

    /// A length in meters for small values such as tolerances and spacing.
    static func meters(_ m: Double) -> String {
        if m >= 1000 { return "\(grouped(Int(m.rounded()))) m" }
        if m >= 10 || m == m.rounded() { return "\(Int(m.rounded())) m" }
        return m >= 1 ? "\(fixed(m, 1)) m" : "\(fixed(m, 2)) m"
    }

    static func duration(milliseconds ms: Double) -> String {
        if ms >= 10_000 { return "\(fixed(ms / 1000, 0)) s" }
        if ms >= 1000 { return "\(fixed(ms / 1000, 1)) s" }
        if ms >= 10 { return "\(fixed(ms, 0)) ms" }
        return "\(fixed(ms, 1)) ms"
    }

    static func percent(_ part: Double, of whole: Double) -> String {
        guard whole > 0 else { return "-" }
        let p = 100 * part / whole
        return p >= 10 || p == 0 ? "\(fixed(p, 0))%" : "\(fixed(p, 1))%"
    }

    /// "43.54809, -110.93199" (latitude first, as map apps expect).
    static func position(longitude: Double, latitude: Double) -> String {
        "\(fixed(latitude, 5)), \(fixed(longitude, 5))"
    }

    static func plural(_ n: Int, _ singular: String, _ pluralForm: String? = nil) -> String {
        "\(grouped(n)) \(n == 1 ? singular : pluralForm ?? singular + "s")"
    }

    enum Align { case left, right }

    /// Aligned columns. The first row is usually the heading.
    static func table(_ rows: [[String]], _ align: [Align], indent: String = "  ") -> [String] {
        let columns = rows.map(\.count).max() ?? 0
        var widths = [Int](repeating: 0, count: columns)
        for row in rows {
            for (i, cell) in row.enumerated() { widths[i] = max(widths[i], cell.count) }
        }
        return rows.map { row in
            var cells: [String] = []
            for (i, cell) in row.enumerated() {
                let pad = String(repeating: " ", count: widths[i] - cell.count)
                let right = i < align.count && align[i] == .right
                cells.append(right ? pad + cell : (i == row.count - 1 ? cell : cell + pad))
            }
            var line = indent + cells.joined(separator: "  ")
            while line.hasSuffix(" ") { line.removeLast() }
            return line
        }
    }
}

/// Path handling on the strings the user typed, so that messages show paths
/// the way they were given.
enum Path {
    static func join(_ directory: String, _ name: String) -> String {
        if directory.isEmpty || directory == "." { return name }
        return directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    static func lastComponent(_ path: String) -> String {
        String(path.split(separator: "/").last ?? "")
    }

    /// The lowercased extension without the dot, or "".
    static func fileExtension(_ path: String) -> String {
        let name = lastComponent(path)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return name[name.index(after: dot)...].lowercased()
    }

    /// The file name without folder and extension: "a/b/trail.gpx" -> "trail".
    static func stem(_ path: String) -> String {
        let name = lastComponent(path)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        return String(name[..<dot])
    }

    static func replacingExtension(_ path: String, with newExtension: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        let name = lastComponent(trimmed)
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            trimmed.removeLast(name.distance(from: dot, to: name.endIndex))
        }
        return trimmed + "." + newExtension
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    static func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    /// Absolute, normalized form for comparing two paths.
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// Files below `directory` with one of the extensions, as paths relative
    /// to it, sorted. Hidden files and folders (name starting with ".", such
    /// as the "._" files macOS leaves on USB drives) are skipped.
    static func files(in directory: String, extensions: Set<String>) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: directory) else { return [] }
        var found: [String] = []
        while let relative = walker.nextObject() as? String {
            if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
            if extensions.contains(fileExtension(relative)), !isDirectory(join(directory, relative)) {
                found.append(relative)
            }
        }
        return found.sorted()
    }
}

/// Milliseconds spent in `body`.
func milliseconds(_ body: () throws -> Void) rethrows -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    try body()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
}
