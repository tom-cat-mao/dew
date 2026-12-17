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
    /// The thread's existing raw data is corrupt or from a newer Dew: never replace it automatically.
    var readOnly: Bool = false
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
                    problem: "This chat was saved by a newer Dew (format \(version)). The original transcript is kept read-only"
                      + (backup == nil ? " in place." : " and backed up."), readOnly: true)
    case .corrupt(let raw, let message):
      let backup = backup(raw, threadID: thread.id, directory: backupDirectory, now: now)
      return Loaded(transcript: nil, backupURL: backup,
                    problem: "The saved chat couldn't be read (\(message)). The original is kept read-only"
                      + (backup == nil ? " in place." : " and backed up."), readOnly: true)
    }
  }

  /// Writes `raw` beside other backups, owner-only, under a name that never overwrites an earlier backup; returns the
  /// file URL only when the backup was written.
  @discardableResult
  static func backup(_ raw: String, threadID: UUID, directory: URL, now: Date = Date()) -> URL? {
    let fm = FileManager.default
    do {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let stamp = Int(now.timeIntervalSince1970)
      var url = directory.appendingPathComponent("\(threadID.uuidString)-\(stamp).json")
      var suffix = 2
      while fm.fileExists(atPath: url.path) {
        url = directory.appendingPathComponent("\(threadID.uuidString)-\(stamp)-\(suffix).json")
        suffix += 1
      }
      try Data(raw.utf8).write(to: url, options: .withoutOverwriting)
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
    guard let existing = library.agentThread(threadID), existing.kind == .local else { return false }
    // A corrupt or newer transcript stays read-only until the person deletes the chat; never overwrite it here.
    switch LocalChatTranscript.decodeResult(existing.transcript) {
    case .corrupt, .unknownVersion:
      return false
    case .empty, .decoded:
      break
    }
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
