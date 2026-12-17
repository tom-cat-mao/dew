import AppKit
import DewCore

/// The task-local context of one in-app agent tool call. It is set only by Dew's bridge, never from a request's JSON,
/// session field, environment or argv: identity always comes from the run record and its spawned process.
struct LocalAgentCommandContext: Sendable {
  var runID: UUID
  var threadID: UUID
  var title: String
  var identity: AgentIdentity
}

extension DewCommands {
  @TaskLocal static var localAgentContext: LocalAgentCommandContext?

  /// Runs one MCP tool call in-process as `run`. The outside-agent switch and `client == "mcp"` classification don't
  /// apply; the per-site cards, person-only policy, Full access checks, markers, Stop, takeover and ask-human all run
  /// through the ordinary command path under the run's identity.
  func handleInApp(_ request: DewRequest, run: InAppAgentRun, process: AgentSession,
                   threadPages: DewCommands.ThreadPages?,
                   stream: @escaping @Sendable (String) -> Void,
                   notice: @escaping @Sendable (String) -> Void) async -> DewResponse {
    let identity = run.identity(session: process, title: run.title)
    let context = LocalAgentCommandContext(runID: run.runID, threadID: run.threadID ?? run.chatID,
                                           title: run.title, identity: identity)
    var request = request
    // Never trust anything a client can put in the request to change who it is.
    request.client = nil
    request.session = nil
    request.sessionFromEnvironment = nil
    request.environment = nil
    return await Self.$localAgentContext.withValue(context) {
      await Self.$caller.withValue(identity) {
        await Self.$threadPages.withValue(threadPages) {
          await Self.$pageSites.withValue(PageSites()) {
            await Self.$forAgentTool.withValue(false) {
              await Self.$stream.withValue(stream) {
                await Self.$notice.withValue(notice) {
                  if identity.key != AgentIdentity.dewAgentKey {
                    Analytics.capture(.agentActiveDay(agent: identity.analyticsName))
                  }
                  return await handle(request)
                }
              }
            }
          }
        }
      }
    }
  }
}
