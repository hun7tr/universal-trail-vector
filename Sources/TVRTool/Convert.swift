import Dispatch
import Foundation
import UniversalTrailVector

/// `tvr convert`: GPX to .tvr and .tvr to GPX, for one file or many.
enum Convert {
    static let help = """
    tvr convert INPUT... [options]

    Converts GPX files to .tvr and .tvr files to GPX; the file extension
    decides the direction. A folder converts every GPX file in it and its
    sub-folders (with --to gpx: every .tvr file). Each output gets the name of
    its input with the other extension and is written next to the input, or
    into --out-dir. Several files are converted at the same time.

      -o, --output FILE    output file, for a single input. The older form
                           "tvr convert IN.gpx OUT.tvr" works too.
      --out-dir DIR        write all outputs into DIR. Sub-folders of a folder
                           input are kept.
      --to tvr|gpx         direction for folder inputs (default: tvr)
      -j, --jobs N         files converted at the same time
                           (default: number of processor cores)
      -q, --quiet          only report problems and the total

    GPX to .tvr:
      --precision 5        coordinate grid of 10^-5 degrees, about 1.1 m (5 to 7)
      --elevation-precision 0
                           elevation in steps of 10^-0 m = 1 m (0 to 2)
      --simplify 1         leave out points that lie within 1 m of the line
                           (0 keeps every point)
      --snap 10            join tracks that touch, so side trails and
                           alternates get junctions: a track end within 10 m
                           of another track is moved onto it; tracks that
                           cross get a junction there; where a track runs
                           within 10 m of another (or comes back the way it
                           went) for 50 m or more, that stretch is stored once
                           and the junction goes where they part.
                           0 joins only track ends on exactly the same point.
      --levels 10,40,160,640,2560
                           levels of detail: how far each may deviate from full
                           detail, in meters ("none": full detail only)
      --chunk 1024         vertices per chunk
      --generator TEXT     text for the file's generator tag

    .tvr to GPX:
      --level 0            level of detail to export (0: full detail)
      --tolerance METERS   export the coarsest level that deviates at most
                           METERS from full detail

    A GPX file without a name gets its file name as the trail name. Every .tvr
    file is read back and checked against the specification before it is
    written. Exit status: 0 when every file was converted, 1 otherwise.
    """

    /// Tracks this close to each other are joined (`--snap`).
    static let defaultSnapMeters = 10.0

    enum Direction: String {
        case toTVR = "tvr", toGPX = "gpx"

        var sourceExtension: String { self == .toTVR ? "gpx" : "tvr" }
    }

    struct Job: Equatable {
        var input: String
        var output: String
        var direction: Direction
    }

    struct Settings {
        var gpx = GPXConversionOptions()
        var level: Int?
        var tolerance: Double?

        init() {}

        init(_ args: Arguments) throws {
            gpx.coordinatePrecision = try args.int("precision", default: 5, in: 5 ... 7)
            gpx.elevationPrecision = try args.int("elevation-precision", default: 0, in: 0 ... 2)
            gpx.simplifyMeters = try args.double("simplify", default: 1)
            gpx.write.simplifyMeters = gpx.simplifyMeters
            gpx.snapMeters = try args.double("snap", default: Convert.defaultSnapMeters)
            guard gpx.snapMeters <= 1000 else { throw UsageError("--snap must be at most 1000 meters") }
            if let text = args.string("levels") {
                let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.isEmpty || parts == ["none"] {
                    gpx.write.levelTolerances = []
                } else {
                    var levels: [Double] = []
                    for p in parts {
                        guard let v = Double(p), v.isFinite, v > (levels.last ?? 0) else {
                            throw UsageError("--levels needs increasing numbers of meters such as 10,40,160, not \"\(text)\"")
                        }
                        levels.append(v)
                    }
                    gpx.write.levelTolerances = levels
                }
            }
            gpx.write.maxChunkVertices = try args.int("chunk", default: 1024, in: 2 ... TVRFormat.maxChunkVertices)
            if let g = args.string("generator") { gpx.generator = g }
            level = try args.optionalInt("level", in: 0 ... 255)
            tolerance = try args.optionalDouble("tolerance")
            if level != nil, tolerance != nil { throw UsageError("use either --level or --tolerance, not both") }
        }
    }

    static func run(_ argv: [String], _ console: Console) throws -> Int32 {
        let args = try Arguments(
            argv,
            values: ["output", "out-dir", "to", "jobs", "precision", "elevation-precision", "simplify", "snap",
                     "levels", "chunk", "generator", "level", "tolerance"],
            flags: ["quiet"],
            aliases: ["o": "output", "j": "jobs", "q": "quiet"]
        )
        let settings = try Settings(args)
        var direction: Direction?
        if let to = args.string("to") {
            guard let d = Direction(rawValue: to.lowercased()) else { throw UsageError("--to must be tvr or gpx, not \"\(to)\"") }
            direction = d
        }
        let jobs = try plan(args.positional, output: args.string("output"), outDir: args.string("out-dir"),
                            direction: direction, console: console)
        let workers = try args.int("jobs", default: ProcessInfo.processInfo.activeProcessorCount, in: 1 ... 256)
        return execute(jobs, settings: settings, workers: workers, quiet: args.flag("quiet"), console: console)
    }

    // MARK: Planning

    /// Turns the arguments into a list of conversions. Throws `UsageError` for
    /// anything that should stop the tool before it writes a file.
    static func plan(_ inputs: [String], output: String?, outDir: String?, direction: Direction?,
                     console: Console) throws -> [Job]
    {
        guard !inputs.isEmpty else { throw UsageError("name at least one GPX or .tvr file, or a folder") }
        var inputs = inputs
        var output = output
        if output != nil, outDir != nil { throw UsageError("use either --output or --out-dir, not both") }

        // Older form: tvr convert IN.gpx OUT.tvr (or IN.tvr OUT.gpx).
        if output == nil, outDir == nil, inputs.count == 2, !Path.isDirectory(inputs[0]), !Path.isDirectory(inputs[1]),
           let d = self.direction(of: inputs[0]), Path.fileExtension(inputs[1]) == d.rawValue
        {
            output = inputs.removeLast()
        }

        var jobs: [Job] = []
        for input in inputs {
            if Path.isDirectory(input) {
                let d = direction ?? .toTVR
                let found = Path.files(in: input, extensions: [d.sourceExtension])
                if found.isEmpty { console.error("\(input): no .\(d.sourceExtension) files in this folder") }
                for relative in found {
                    let target = Path.replacingExtension(relative, with: d.rawValue)
                    jobs.append(Job(input: Path.join(input, relative),
                                    output: Path.join(outDir ?? input, target), direction: d))
                }
                continue
            }
            guard Path.exists(input) else { throw UsageError("\(input): no such file or folder") }
            guard let d = self.direction(of: input) else {
                throw UsageError("\(input): unknown file type; expected a .gpx or .tvr file")
            }
            if let direction, direction != d {
                throw UsageError("\(input) is already a .\(direction.rawValue) file (--to \(direction.rawValue))")
            }
            let name = Path.replacingExtension(input, with: d.rawValue)
            let target = outDir.map { Path.join($0, Path.lastComponent(name)) } ?? name
            jobs.append(Job(input: input, output: target, direction: d))
        }
        guard !jobs.isEmpty else { throw UsageError("found nothing to convert") }

        if let output {
            guard jobs.count == 1 else {
                throw UsageError("--output names one file, but there are \(jobs.count) inputs; use --out-dir")
            }
            jobs[0].output = output
        }

        // Never write over an input, and never write two results to one file.
        let inputPaths = Set(jobs.map { Path.canonical($0.input) })
        var outputs: [String: String] = [:]
        for job in jobs {
            let key = Path.canonical(job.output)
            if inputPaths.contains(key) { throw UsageError("\(job.output) is also an input; it would be overwritten") }
            if let other = outputs.updateValue(job.input, forKey: key) {
                throw UsageError("\(other) and \(job.input) would both be written to \(job.output)")
            }
        }
        return jobs
    }

    static func direction(of path: String) -> Direction? {
        switch Path.fileExtension(path) {
        case "gpx": return .toTVR
        case "tvr": return .toGPX
        default: return nil
        }
    }

    // MARK: Converting

    struct Outcome {
        var inputBytes = 0
        var outputBytes = 0
        var milliseconds = 0.0
        /// What was written, for the progress line.
        var summary = ""
        var warnings: [String] = []
        var error: String?
    }

    static func execute(_ jobs: [Job], settings: Settings, workers: Int, quiet: Bool, console: Console) -> Int32 {
        let state = SharedProgress(count: jobs.count)
        let start = DispatchTime.now().uptimeNanoseconds
        let prefixWidth = String(jobs.count).count

        DispatchQueue.concurrentPerform(iterations: min(workers, jobs.count)) { _ in
            while let i = state.nextJob() {
                let job = jobs[i]
                let outcome = convert(job, settings: settings)
                let done = state.finish(i, outcome)
                let counter = jobs.count > 1
                    ? "[\(String(repeating: " ", count: prefixWidth - String(done).count))\(done)/\(jobs.count)] " : ""
                if let error = outcome.error {
                    console.error("\(counter)\(job.input): FAILED: \(error)")
                } else {
                    if !quiet { console.print("\(counter)\(job.input) → \(job.output): \(outcome.summary)") }
                    for w in outcome.warnings { console.error("\(job.input): warning: \(w)") }
                }
            }
        }

        let outcomes = state.outcomes.compactMap { $0 }
        let failed = outcomes.filter { $0.error != nil }.count
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        if jobs.count > 1 || failed > 0 || quiet {
            var line = "Converted \(jobs.count - failed) of \(Text.plural(jobs.count, "file"))"
            if failed > 0 { line += " (\(failed) failed)" }
            line += " in \(Text.duration(milliseconds: elapsed))"
            var sizes: [String] = []
            for d in [Direction.toTVR, .toGPX] {
                let done = zip(jobs, outcomes).filter { $0.0.direction == d && $0.1.error == nil }.map(\.1)
                guard !done.isEmpty else { continue }
                let a = done.reduce(0) { $0 + $1.inputBytes }, b = done.reduce(0) { $0 + $1.outputBytes }
                sizes.append(d == .toTVR
                    ? "GPX \(Text.bytes(a)) → .tvr \(Text.bytes(b)) (\(Text.percent(Double(b), of: Double(a))))"
                    : ".tvr \(Text.bytes(a)) → GPX \(Text.bytes(b))")
            }
            if !sizes.isEmpty { line += ": " + sizes.joined(separator: ", ") }
            console.print(line)
        }
        return failed == 0 ? 0 : 1
    }

    /// Converts one file. Never throws: problems end up in `Outcome.error`.
    static func convert(_ job: Job, settings: Settings) -> Outcome {
        var outcome = Outcome()
        do {
            var result = Outcome()
            let ms = try milliseconds {
                switch job.direction {
                case .toTVR: try gpxToTVR(job, settings, &result)
                case .toGPX: try tvrToGPX(job, settings, &result)
                }
            }
            outcome = result
            outcome.milliseconds = ms
            outcome.summary += ", \(Text.duration(milliseconds: ms))"
        } catch {
            outcome.error = "\(error)"
        }
        return outcome
    }

    private static func gpxToTVR(_ job: Job, _ settings: Settings, _ outcome: inout Outcome) throws {
        let source = try Data(contentsOf: URL(fileURLWithPath: job.input), options: .mappedIfSafe)
        let gpx = try GPXDocument(data: source).namedAfterFile(job.input)
        let (net, warnings) = try TrailNetwork.fromGPX(gpx, options: settings.gpx)
        let data = try net.serialize(options: settings.gpx.write)
        // Read the result back before writing it, so that no invalid file is left behind.
        let file = try TVRFile(data: data)
        try file.validate()
        try write(data, to: job.output)
        let points = gpx.lines.reduce(0) { $0 + $1.points.count }
        let meters = Double(file.edges.reduce(UInt64(0)) { $0 + $1.lengthMM }) / 1000
        let junctions = NetworkAnalysis(file).junctions.count
        outcome.inputBytes = source.count
        outcome.outputBytes = data.count
        outcome.warnings = warnings + file.warnings
        outcome.summary = "\(Text.bytes(source.count)) → \(Text.bytes(data.count)) "
            + "(\(Text.percent(Double(data.count), of: Double(source.count)))), "
            + "\(Text.plural(points, "point")) → \(Text.plural(file.summary(level: 0).vertices, "vertex", "vertices")), "
            + "\(Text.distance(meters)), \(Text.plural(file.edges.count, "edge")), \(Text.plural(file.routes.count, "route"))"
            + (junctions > 0 ? ", \(Text.plural(junctions, "junction"))" : "")
    }

    private static func tvrToGPX(_ job: Job, _ settings: Settings, _ outcome: inout Outcome) throws {
        let file = try TVRFile(contentsOf: URL(fileURLWithPath: job.input))
        try file.validate()
        var level = 0
        if let tolerance = settings.tolerance {
            level = file.level(forTolerance: tolerance)
        } else if let l = settings.level {
            guard l < file.levels.count else {
                throw TVRError("level \(l) does not exist; the file has levels 0 to \(file.levels.count - 1)")
            }
            level = l
        }
        let text = try file.gpx(level: level)
        let data = Data(text.utf8)
        try write(data, to: job.output)
        // Where edges of a route meet, the shared point is written once.
        let points = text.split(separator: "\n").lazy.filter { $0.hasPrefix("    <trkpt ") }.count
        outcome.inputBytes = file.data.count
        outcome.outputBytes = data.count
        outcome.warnings = file.warnings
        outcome.summary = "\(Text.bytes(file.data.count)) → \(Text.bytes(data.count)), "
            + "level \(level) (\(Text.meters(file.summary(level: level).tolerance))), \(Text.plural(points, "point"))"
    }

    private static func write(_ data: Data, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        let folder = url.deletingLastPathComponent()
        if !Path.isDirectory(folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try data.write(to: url, options: .atomic)
    }
}

/// Hands out jobs to the worker threads and collects their results.
private final class SharedProgress {
    private let lock = NSLock()
    private var next = 0
    private var done = 0
    private let count: Int
    private(set) var outcomes: [Convert.Outcome?]

    init(count: Int) {
        self.count = count
        outcomes = Array(repeating: nil, count: count)
    }

    func nextJob() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard next < count else { return nil }
        next += 1
        return next - 1
    }

    /// Stores a result and returns how many jobs are done.
    func finish(_ index: Int, _ outcome: Convert.Outcome) -> Int {
        lock.lock()
        defer { lock.unlock() }
        outcomes[index] = outcome
        done += 1
        return done
    }
}

extension GPXDocument {
    /// The document, named after its file if the GPX itself has no name, so
    /// that a trail of several unnamed or day-by-day tracks is not called
    /// after its first track.
    func namedAfterFile(_ path: String) -> GPXDocument {
        guard (name ?? "").trimmingCharacters(in: .whitespaces).isEmpty else { return self }
        var named = self
        named.name = Path.stem(path)
        return named
    }
}
