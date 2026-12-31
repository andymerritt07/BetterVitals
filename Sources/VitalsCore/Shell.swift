import Foundation

/// Runs a system tool with an argument array. Nothing passes through a shell.
public enum Shell {
    public struct Result: Sendable { public var output: String; public var status: Int32 }

    public static func run(_ path: String, _ args: [String], timeout: Double = 20) async -> Result {
        await Prober.offload {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(filePath: path)
            p.arguments = args
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            p.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            do { try p.run() } catch { return Result(output: "", status: -1) }
            let pid = p.processIdentifier
            let killer = DispatchWorkItem { kill(pid, SIGTERM) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            return Result(output: String(decoding: data, as: UTF8.self), status: p.terminationStatus)
        }
    }
}
