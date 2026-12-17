import DewCore
import Foundation

/// Connects an `InAppMCPEndpoint`'s synchronous MCP backend to Dew's main-actor `DewCommands` and the running local
/// agent service. Every request is executed in-process under the run's identity; no `dew` helper or socket is involved.
@MainActor
final class LocalAgentMCPBridge {
  private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var response: DewResponse?
    private var failure: Error?
    func set(_ result: Result<DewResponse, Error>) {
      lock.lock()
      if case .success(let value) = result { response = value }
      if case .failure(let error) = result { failure = error }
      lock.unlock()
    }
    func take() -> Result<DewResponse, Error> {
      lock.lock(); defer { lock.unlock() }
      if let failure { return .failure(failure) }
      return .success(response ?? DewResponse(exitCode: 1, stderr: "Dew didn't answer"))
    }
  }

  weak var service: LocalAgentService?

  init(service: LocalAgentService? = nil) {
    self.service = service
  }

  func backend(runID: UUID, cwd: URL) -> DewMCPServer.Backend {
    let catalog: @Sendable (DewMCPServer.CatalogWay) throws -> DewCatalog = { _ in
      try Self.onMain {
        guard self.service != nil else { throw DewToolFailure("Dew is still starting", code: 3) }
        return DewCommands.catalog()
      }
    }
    let run: @Sendable (DewRequest, TimeInterval, DewMCPCancellation, @escaping @Sendable (DewLine) -> Void) throws -> DewResponse = {
      [weak self] request, timeout, cancel, heard in
      if cancel.isCancelled { throw DewToolFailure("canceled", code: 1) }
      let box = ResultBox()
      let semaphore = DispatchSemaphore(value: 0)
      let task = Task { @MainActor [weak self] in
        if Task.isCancelled || cancel.isCancelled {
          box.set(.failure(DewToolFailure("canceled", code: 1)))
          semaphore.signal()
          return
        }
        guard let self, let service = self.service else {
          box.set(.failure(DewToolFailure("Dew is still starting", code: 3)))
          semaphore.signal()
          return
        }
        let response = await service.handleMCPRequest(request, runID: runID, stream: { heard(.stream($0)) },
                                                      notice: { heard(.notice($0)) })
        box.set(.success(response))
        semaphore.signal()
      }
      let deadline = Date().addingTimeInterval(max(1, timeout))
      while true {
        if semaphore.wait(timeout: .now() + .milliseconds(10)) == .success { break }
        if cancel.isCancelled {
          task.cancel()
          throw DewToolFailure("canceled", code: 1)
        }
        if Date() >= deadline {
          task.cancel()
          throw DewToolFailure("timed out", code: 6)
        }
      }
      switch box.take() {
      case .success(let response): return response
      case .failure(let error): throw error
      }
    }
    return DewMCPServer.Backend(catalog: catalog, run: run, cwd: cwd.path, timeout: 120)
  }

  nonisolated private static func onMain<T: Sendable>(_ body: @escaping @MainActor @Sendable () throws -> T) throws -> T {
    if Thread.isMainThread {
      return try MainActor.assumeIsolated(body)
    }
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox2<T>()
    Task { @MainActor in
      box.set(Result { try body() })
      semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + 15) == .success else {
      throw DewToolFailure("Dew is busy; try again", code: 1)
    }
    return try box.take().get()
  }

  private final class ResultBox2<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    func set(_ value: Result<T, Error>) { lock.lock(); result = value; lock.unlock() }
    func take() -> Result<T, Error> {
      lock.lock(); defer { lock.unlock() }
      return result ?? .failure(DewToolFailure("Dew didn't answer", code: 1))
    }
  }
}
