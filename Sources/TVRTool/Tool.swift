import Foundation
import UniversalTrailVector

/// The `tvr` command-line tool.
public enum TVRTool {
    public static let version = "0.2"

    static let overview = """
    tvr: tool for Universal Trail Vector (.tvr) trail files

      tvr convert INPUT... [options]   GPX to .tvr or .tvr to GPX, one file or many
      tvr inspect FILE... [--json]     check .tvr or GPX files and describe them
      tvr map FILE.tvr MANIFEST.json   add map layers: elevation, forest, water, ...
      tvr bench FILE.tvr               measure reading speed
      tvr synth IN.gpx OUT.tvr         build a long synthetic test trail
      tvr help COMMAND                 options of a command
      tvr --version

    Examples:
      tvr convert trail.gpx                   writes trail.tvr next to trail.gpx
      tvr convert gpx/ --out-dir tvr/         converts every GPX file in a folder
      tvr convert trail.tvr --level 2         writes trail.gpx with less detail
      tvr inspect trail.tvr                   routes, junctions, levels, sizes
      tvr inspect trail.tvr --json            the same for scripts
      tvr map trail.tvr map.json -o out.tvr   adds the map that map.json describes
    """

    static let helps: [String: String] = [
        "convert": Convert.help, "togpx": Convert.help,
        "inspect": Inspect.help, "info": Inspect.help, "map": MapCommand.help,
        "bench": Bench.help, "synth": Bench.synthHelp,
    ]

    /// Runs the tool with the arguments after the program name and returns
    /// the exit status: 0 success, 1 a file failed or is invalid, 2 the
    /// arguments are wrong.
    public static func run(_ arguments: [String], console: Console = .standard) -> Int32 {
        guard let command = arguments.first else {
            console.error(overview)
            return 2
        }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "help", "--help", "-h":
            if let topic = rest.first {
                guard let text = helps[topic] else {
                    console.error("tvr: unknown command \"\(topic)\"\n\n\(overview)")
                    return 2
                }
                console.print(text)
            } else {
                console.print(overview)
            }
            return 0
        case "version", "--version":
            console.print("tvr \(version) (file format \(TVRFormat.versionMajor).\(TVRFormat.versionMinor))")
            return 0
        default:
            break
        }
        guard let text = helps[command] else {
            console.error("tvr: unknown command \"\(command)\"\n\n\(overview)")
            return 2
        }
        if rest.contains("--help") || rest.contains("-h") {
            console.print(text)
            return 0
        }
        do {
            switch command {
            case "convert", "togpx": return try Convert.run(rest, console)
            case "inspect", "info": return try Inspect.run(rest, console)
            case "map": return try MapCommand.run(rest, console)
            case "bench": return try Bench.bench(rest, console)
            case "synth": return try Bench.synth(rest, console)
            default: return 2
            }
        } catch let error as UsageError {
            console.error("tvr \(command): \(error.description)\nRun \"tvr help \(command)\" for the options.")
            return 2
        } catch let error as TVRError {
            console.error("INVALID: \(error)")
            return 1
        } catch {
            console.error("error: \(error)")
            return 1
        }
    }
}
