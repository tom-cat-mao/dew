import DewCore
import Foundation

/// Reads and writes a local chat's versioned transcript in its `AgentThread.transcript`. Corrupt or newer-version raw
/// data is backed up before anything overwrites it; an unreadable backup leaves the original untouched.
@MainActor
enum LocalAgentTranscriptStore {
  struct Loaded {
    var transcript: LocalChatTranscript?
    var backupURL: URL?
    var problem: String?
  }

  static func load(thread: AgentThread, backupDirectory: URL, now: Date = Date()) -> Loaded {
    switch LocalChatTranscript.decodeResult(thread.transcript) {
    case .empty:
      return Loaded(transcript: nil)
    case .decoded(let transcript):
      return Loaded(transcript: transcript)
    case .unknownVersion(let raw, let version):
      let backup = backup(raw, threadID: thread.id, directory: backupDirectory, now: now)
      return Loaded(transcript: nil, backupURL: backup,
                    problem: "This chat was saved by a newer Dew (format \(version)). The original transcript was kept read-only"
                      + (backup == nil ? " in place." : " and copied before a new chat replaces it."))
    case .corrupt(let raw, let message):
      let backup = backup(raw, threadID: thread.id, directory: backupDirectory, now: now)
      return Loaded(transcript: nil, backupURL: backup,
                    problem: "The saved chat couldn't be read (\(message)). "
                      + (backup == nil ? "The original was kept read-only." : "A backup was made before a new chat replaces it."))
    }
  }

  /// Writes `raw` beside other backups, owner-only; returns the file URL only when the backup was written.
  @discardableResult
  static func backup(_ raw: String, threadID: UUID, directory: URL, now: Date = Date()) -> URL? {
    let fm = FileManager.default
    do {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let name = "\(threadID.uuidString)-\(Int(now.timeIntervalSince1970)).json"
      let url = directory.appendingPathComponent(name)
      try Data(raw.utf8).write(to: url, options: .atomic)
      try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
      return url
    } catch {
      NSLog("Dew: local transcript backup not written: %@", String(describing: error))
      return nil
    }
  }

  /// Saves the transcript to the thread and updates its recovery/session fields. `transcript` is trimmed to the size
  /// budget first.
  @discardableResult
  static func save(_ transcript: inout LocalChatTranscript, threadID: UUID, library: BrowserLibrary,
                   state: LocalAgentRunState? = nil, runID: UUID? = nil,
                   pendingRequest: AgentThread.PendingRequest? = nil,
                   touchActivity: Bool = true, now: Date = Date()) -> Bool {
    transcript.enforceLimits()
    transcript.meta.updatedAt = now
    guard let json = try? transcript.encodedString() else { return false }
    library.updateAgentThread(threadID) { thread in
      thread.transcript = json
      if let session = transcript.meta.session {
        thread.sessionID = session.identifier
      }
      if let state {
        thread.state = switch state {
        case .starting, .running, .stopping: .working
        case .waitingForApproval, .waitingForPerson: .needsYou
        case .idle, .suspended, .canceled, .failed: .idle
        }
      }
      thread.runID = runID
      thread.pendingRequest = pendingRequest
      if touchActivity {
        thread.lastActivityAt = now
        if state == .idle { thread.lastMessageAt = now }
      }
    }
    return true
  }
}
