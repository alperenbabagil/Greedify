import Foundation

/// Runs the bundled `greedify-token` with librespot's system cache folder and returns what it prints: one line of
/// JSON with a session token (`SessionTokenProvider` reads it). Exit 3 means no saved login (set up the speaker
/// again); anything else is Spotify being unreachable or refusing.
public struct SessionTokenTool: Sendable {
    public let executable: URL
    public let cacheDir: URL

    public init(executable: URL, cacheDir: URL) { self.executable = executable; self.cacheDir = cacheDir }

    public func run() async throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = [cacheDir.path]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out; process.standardError = err
        // Process.terminationHandler runs on a background queue: hop nowhere, just resume.
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { @Sendable p in continuation.resume(returning: p.terminationStatus) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: SpotifyError.transport("greedify-token: \(error.localizedDescription)"))
            }
        }
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case 0: return output
        case 3:
            ErrorLog.shared.record("greedify-token: \(message)", category: "api")
            throw SpotifyError.notAuthenticated
        default:
            let text = message.hasPrefix("greedify-token: ") ? message : "greedify-token: \(message)"
            ErrorLog.shared.record(text, category: "api")
            throw SpotifyError.transport(text)
        }
    }
}
