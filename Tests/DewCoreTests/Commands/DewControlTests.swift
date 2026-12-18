import XCTest
@testable import DewCore

/// The `dew` command line tool's pieces in DewCore: arguments, key combinations, settings, and the wire format.
@MainActor
final class DewControlTests: XCTestCase {
  // MARK: Arguments

  func testOptionsWithValuesAndSwitches() throws {
    let args = try DewArguments(parsing: ["example.com", "--side", "--tab", "2", "--workspace=Research", "-o", "shot.png"])
    XCTAssertEqual(args.positionals, ["example.com"])
    XCTAssertTrue(args.has("side"))
    XCTAssertEqual(args[option: "tab"], "2")
    XCTAssertEqual(args[option: "workspace"], "Research")
    XCTAssertEqual(args[option: "output"], "shot.png")
  }

  func testNegativeNumbersDashAndDoubleDashArePositional() throws {
    XCTAssertEqual(try DewArguments(parsing: ["-400"]).positionals, ["-400"])
    XCTAssertEqual(try DewArguments(parsing: ["-"]).positionals, ["-"])
    let args = try DewArguments(parsing: ["--", "--side", "x"])
    XCTAssertEqual(args.positionals, ["--side", "x"])
    XCTAssertFalse(args.has("side"))
  }

  func testRestJoinsWords() throws {
    XCTAssertEqual(try DewArguments(parsing: ["type", "hello", "world", "--submit"]).rest(from: 1), "hello world")
    XCTAssertNil(try DewArguments(parsing: ["type"]).rest(from: 1))
  }

  func testMissingValueIsAnError() {
    XCTAssertThrowsError(try DewArguments(parsing: ["--tab"])) { error in
      XCTAssertEqual(error as? DewArguments.ParseError, .missingValue("tab"))
    }
  }

  func testUnknownOptionsAreRefusedNotDropped() throws {
    XCTAssertThrowsError(try DewArguments(parsing: ["hello", "--sumbit"])) { error in
      XCTAssertEqual(error as? DewArguments.ParseError, .unknownOption("sumbit"))
    }
    XCTAssertThrowsError(try DewArguments(parsing: ["--side=yes"]), "a switch takes no value")
    XCTAssertEqual(try DewArguments(parsing: ["--", "--sumbit"]).positionals, ["--sumbit"], "plain text after --")
  }

  func testShortHelpIsASwitch() throws {
    XCTAssertTrue(try DewArguments(parsing: ["-h"]).has("h"))
    XCTAssertEqual(try DewArguments(parsing: ["--", "-h"]).positionals, ["-h"])
  }

  func testNumbersThatWouldTrapAreRefused() {
    XCTAssertEqual(DewArguments.number("-400"), -400)
    XCTAssertEqual(DewArguments.number(" 1.5 "), 1.5)
    for bad in ["nan", "-nan", "inf", "-inf", "1e300", "-1e300", "abc", ""] { XCTAssertNil(DewArguments.number(bad), bad) }
  }

  func testCoordinates() {
    XCTAssertEqual(DewArguments.coordinates("10, 20.5"), .point(x: 10, y: 20.5))
    XCTAssertEqual(DewArguments.coordinates("nan,1"), .unusable)
    XCTAssertEqual(DewArguments.coordinates("1e300,0"), .unusable)
    XCTAssertEqual(DewArguments.coordinates("0,inf"), .unusable)
    XCTAssertEqual(DewArguments.coordinates("#main"), DewArguments.Coordinates.none)
    XCTAssertEqual(DewArguments.coordinates("a,b"), DewArguments.Coordinates.none, "a selector list")
    XCTAssertEqual(DewArguments.coordinates("1,2,3"), DewArguments.Coordinates.none)
  }

  // MARK: Keys

  func testKeyCombinations() {
    XCTAssertEqual(DewKeys.parse("cmd+t"), Shortcut("t", .command))
    XCTAssertEqual(DewKeys.parse("shift+cmd+N"), Shortcut("n", [.command, .shift]))
    XCTAssertEqual(DewKeys.parse("command shift t"), Shortcut("t", [.command, .shift]))
    XCTAssertEqual(DewKeys.parse("⇧⌘T"), Shortcut("t", [.command, .shift]))
    XCTAssertEqual(DewKeys.parse("D"), Shortcut("d", .shift))
    XCTAssertEqual(DewKeys.parse("d"), Shortcut("d"))
    XCTAssertEqual(DewKeys.parse("opt+up"), Shortcut(.upArrow, .option))
    XCTAssertEqual(DewKeys.parse("ctrl+tab"), Shortcut(.tab, .control))
    XCTAssertEqual(DewKeys.parse("enter"), Shortcut(.return))
    XCTAssertEqual(DewKeys.parse("escape"), Shortcut(.escape))
    XCTAssertEqual(DewKeys.parse("arrow.down"), Shortcut(.downArrow))
    XCTAssertEqual(DewKeys.parse("cmd++"), Shortcut("+", .command))
    XCTAssertEqual(DewKeys.parse("+"), Shortcut("+"))
    XCTAssertNil(DewKeys.parse("hyper+t"))
    XCTAssertNil(DewKeys.parse("not a key"))
    XCTAssertNil(DewKeys.parse(""))
  }

  func testDescriptionReadsBack() {
    for shortcut in [Shortcut("t", [.command, .shift]), Shortcut(.upArrow, .option), Shortcut(.return), Shortcut("/", .control)] {
      XCTAssertEqual(DewKeys.parse(shortcut.dewDescription), shortcut, shortcut.dewDescription)
    }
  }

  // MARK: Settings

  private func environment() -> (CommandEnvironment, PreviewCommandContext) {
    let context = PreviewCommandContext()
    return (CommandEnvironment(context: context, settingsPersistence: InMemorySettingsPersistence()), context)
  }

  func testSettingKeysAreUnique() {
    let keys = DewSettings.all.map(\.key)
    XCTAssertEqual(Set(keys).count, keys.count)
  }

  func testLocalAgentSettingsUseThisMacsStore() throws {
    let (env, context) = environment()
    let suite = "local-agent-settings-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    context.localAgentDefaults = defaults
    defer { defaults.removePersistentDomain(forName: suite) }

    XCTAssertEqual(try DewSettings.set("local-agents", to: "off", env: env), "false")
    XCTAssertEqual(try DewSettings.set("local-agents-default", to: "dsh", env: env), "dsh")
    XCTAssertEqual(try DewSettings.set("local-agents-thinking", to: "high", env: env), "high")
    XCTAssertEqual(try DewSettings.set("local-agents-folder", to: "/tmp/project", env: env), "/tmp/project")
    XCTAssertEqual(try DewSettings.set("local-agents-file-access", to: "read-only", env: env), "read-only")
    XCTAssertEqual(try DewSettings.set("local-agents-ask-tools", to: "off", env: env), "false")
    XCTAssertEqual(try DewSettings.set("local-agents-pi-config", to: "off", env: env), "false")
    XCTAssertEqual(try DewSettings.set("local-agents-dsh-model", to: "provider/model", env: env), "provider/model")

    let preferences = LocalAgentPreferences(defaults: defaults)
    XCTAssertFalse(preferences.isEnabled)
    XCTAssertEqual(preferences.defaultAgent, .dsh)
    XCTAssertEqual(preferences.thinking, "high")
    XCTAssertEqual(preferences.workingFolderPath, "/tmp/project")
    XCTAssertEqual(preferences.fileAccess, .readOnly)
    XCTAssertFalse(preferences.askBeforeTools)
    XCTAssertEqual(preferences.piConfigMode, .clean)
    XCTAssertEqual(preferences.model(for: .dsh), "provider/model")
    XCTAssertThrowsError(try DewSettings.set("local-agents-default", to: "other", env: env))
  }

  func testSwitchesGoThroughTheContext() throws {
    let (env, context) = environment()
    XCTAssertEqual(try DewSettings.set("third-party-cookies", to: "on", env: env), "true")
    XCTAssertEqual(context.boolPreferences[.allowThirdPartyCookies], true)
    // Stored inverted.
    XCTAssertEqual(try DewSettings.set("always-show-top-bar", to: "yes", env: env), "true")
    XCTAssertEqual(context.boolPreferences[.enableAutoHideTopbar], false)
    // With the sidebar at the top the bar goes with the sidebar: the switch doesn't apply, and its value is kept for the
    // other placements.
    context.sidebarPlacement = .top
    XCTAssertTrue(DewSettings.isHidden("always-show-top-bar", env: env))
    XCTAssertThrowsError(try DewSettings.set("always-show-top-bar", to: "off", env: env)) {
      guard case .unavailable = $0 as? DewSettingError else { return XCTFail("\($0)") }
    }
    XCTAssertEqual(context.boolPreferences[.enableAutoHideTopbar], false)
    // Stoplight island applies only with the address in a right sidebar.
    for (placement, inSidebar, hidden) in [(SidebarPlacement.right, true, false), (.right, false, true), (.left, true, true)] {
      context.sidebarPlacement = placement
      context.boolPreferences[.addressBarInSidebar] = inSidebar
      XCTAssertEqual(DewSettings.isHidden("stoplight-island", env: env), hidden, "\(placement) in sidebar: \(inSidebar)")
      // Dew Agent and `dew settings set` say what it needs, not that it's for the accounts trying it.
      XCTAssertEqual(DewSettings.unavailableReason("stoplight-island", env: env),
                     hidden ? "it only works with the address bar in a sidebar on the right." : nil)
    }
    context.sidebarPlacement = .right
    context.boolPreferences[.addressBarInSidebar] = true
    XCTAssertEqual(try DewSettings.set("stoplight-island", to: "on", env: env), "true")
    XCTAssertEqual(context.boolPreferences[.stoplightIsland], true)
    context.sidebarPlacement = .left
    XCTAssertEqual(try DewSettings.set("quit-protection", to: "off", env: env), "false")
    XCTAssertTrue(env.settings.settings.blockAccidentalQuitProtection)
  }

  /// "Ask before using Keep loaded": `dew settings set` (an agent, a script; the command's own path) reads it and may
  /// turn Keep loaded's warning back on, but never off: the person does, in Settings or the warning's ⌄.
  func testOnlyThePersonTurnsOffKeepLoadedsWarning() throws {
    let (env, context) = environment()
    context.boolPreferences[.askBeforeKeepingLoaded] = true
    XCTAssertThrowsError(try DewSettings.set("ask-before-keep-loaded", to: "off", env: env)) { error in
      XCTAssertEqual(error as? DewSettingError, .unavailable(key: "ask-before-keep-loaded", reason: DewSettings.askBeforeKeepLoadedRefusal))
    }
    XCTAssertEqual(context.boolPreferences[.askBeforeKeepingLoaded], true, "still asks")
    context.boolPreferences[.askBeforeKeepingLoaded] = false
    XCTAssertEqual(DewSettings.setting("ask-before-keep-loaded")?.get(env), "false", "read by anyone")
    XCTAssertEqual(try DewSettings.set("ask-before-keep-loaded", to: "on", env: env), "true", "back on: anyone")
  }

  /// Nightly updates (General › Basics) is set as its Settings row sets it: the person's choice, so the server's channel
  /// stops moving the Mac, and `didChange` tells the updater and an open Settings page. In a copy without a beta feed
  /// it's hidden, and setting it says why.
  func testNightlyUpdatesSetLikeTheSettingsRowAndOnlyWhereTheCopyHasThem() throws {
    let (env, context) = environment()
    XCTAssertTrue(DewSettings.isHidden("nightly-updates", env: env))
    XCTAssertThrowsError(try DewSettings.set("nightly-updates", to: "on", env: env)) { error in
      XCTAssertEqual(error as? DewSettingError, .unavailable(key: "nightly-updates", reason: DewSettings.nightlyUnavailable))
    }
    let defaults = UserDefaults(suiteName: "nightly-\(UUID())")!
    context.nightlyUpdatesDefaults = defaults
    XCTAssertFalse(DewSettings.isHidden("nightly-updates", env: env))
    XCTAssertEqual(DewSettings.setting("nightly-updates")?.get(env), "false", "off unless set otherwise")
    let changed = expectation(forNotification: NightlyUpdates.didChange, object: nil)
    XCTAssertEqual(try DewSettings.set("nightly-updates", to: "on", env: env), "true")
    wait(for: [changed], timeout: 0)
    XCTAssertTrue(NightlyUpdates.isChosen(defaults: defaults), "the person's own choice")
    XCTAssertFalse(NightlyUpdates.applyServerChannel("stable", defaults: defaults), "the server's channel no longer moves it")
    XCTAssertEqual(DewSettings.setting("nightly-updates")?.get(env), "true")
    XCTAssertFalse(DewSettings.syncs("nightly-updates"), "this Mac's own")
  }

  func testChoicesAndText() throws {
    let (env, context) = environment()
    XCTAssertEqual(try DewSettings.set("theme", to: "Dark", env: env), "dark")
    XCTAssertEqual(context.colorScheme, .dark)
    XCTAssertEqual(try DewSettings.set("shortcut-mapping", to: "classic", env: env), "classic")
    XCTAssertEqual(env.settings.settings.shortcutMappingMode, .classic)
    // Classic's old name still sets it (a person or Dew Agent may say it), and the answer is the new one.
    XCTAssertEqual(try DewSettings.set("shortcut-mapping", to: "modern", env: env), "modern")
    XCTAssertEqual(try DewSettings.check("shortcut-mapping", "Traditional").1, "classic")
    XCTAssertEqual(try DewSettings.set("shortcut-mapping", to: "traditional", env: env), "classic")
    XCTAssertEqual(env.settings.settings.shortcutMappingMode, .classic)
    XCTAssertEqual(DewSettings.setting("shortcut-mapping")?.kind, .choice(["modern", "classic"]))
    XCTAssertEqual(try DewSettings.set("shortcut-conflicts", to: "website", env: env), "website")
    XCTAssertEqual(env.settings.settings.shortcutPreference, .preferWebsite)
    XCTAssertEqual(try DewSettings.set("downloads-folder", to: "ask", env: env), "ask")
    XCTAssertNil(context.downloadsFolder)
    // The mini-window preview by the picker's words (Always, Links without a rule, Never).
    XCTAssertEqual(try DewSettings.set("link-preview", to: "Without-Rule", env: env), "without-rule")
    XCTAssertEqual(context.linkPreviewMode, .withoutRule)
    XCTAssertEqual(try DewSettings.set("link-preview", to: "never", env: env), "never")
    XCTAssertEqual(context.linkPreviewMode, .never)
    XCTAssertEqual(try DewSettings.set("sidebar-position", to: "Right", env: env), "right")
    XCTAssertEqual(context.sidebarPlacement, .right)
    XCTAssertThrowsError(try DewSettings.set("sidebar-position", to: "middle", env: env))
    XCTAssertEqual(try DewSettings.set("sidebar-spacing", to: "Spacious", env: env), "spacious")
    XCTAssertEqual(context.sidebarSpacing, .spacious)
    XCTAssertEqual(try DewSettings.set("sidebar-spacing", to: "default", env: env), "default")
    XCTAssertEqual(context.sidebarSpacing, .default)
    XCTAssertThrowsError(try DewSettings.set("sidebar-spacing", to: "cozy", env: env))
    XCTAssertFalse(DewSettings.syncs("sidebar-spacing"), "this Mac's own")
    // Text size by the slider's stop names; this Mac's own, as the sidebar's side.
    XCTAssertEqual(try DewSettings.set("text-size", to: "Larger", env: env), "larger")
    XCTAssertEqual(context.textSize, .larger)
    XCTAssertThrowsError(try DewSettings.set("text-size", to: "huge", env: env))
    XCTAssertFalse(DewSettings.syncs("text-size"), "this Mac's own")
    // The Dock's icon, by its id or its card's name, through the app's controller (`CommandContext.appIcon`).
    XCTAssertEqual(try DewSettings.set("app-icon", to: "Luna", env: env), "luna")
    XCTAssertEqual(context.appIcon, .luna)
    XCTAssertThrowsError(try DewSettings.set("app-icon", to: "saturn", env: env))
    XCTAssertFalse(DewSettings.syncs("app-icon"), "this Mac's own")
    XCTAssertEqual(try DewSettings.set("search_engine", to: "duckDuckGo", env: env), "duckDuckGo")
  }

  /// High refresh rate is Settings' three choices, set through `setHighRefreshRate` as the row's menu is; a switch's
  /// words still set it (on: Always, off: Off), so scripts that wrote true and false keep working.
  func testHighRefreshRateIsTheRowsThreeChoicesAndTakesASwitchsWords() throws {
    let (env, context) = environment()
    XCTAssertEqual(DewSettings.setting("high-refresh-rate")?.kind, .choice(["off", "always", "plugged-in"]))
    XCTAssertEqual(DewSettings.setting("high-refresh-rate")?.get(env), "plugged-in", "the default for anyone who never chose")
    let table: [(said: String, set: String, mode: HighRefreshRate)] = [
      ("Always", "always", .on), ("off", "off", .off), ("When plugged in", "plugged-in", .pluggedIn), ("true", "always", .on),
      ("false", "off", .off), ("on", "always", .on), ("plugged-in", "plugged-in", .pluggedIn), ("no", "off", .off),
    ]
    for row in table {
      XCTAssertEqual(try DewSettings.set("high-refresh-rate", to: row.said, env: env), row.set, row.said)
      XCTAssertEqual(context.highRefreshRate, row.mode, row.said)
    }
    XCTAssertTrue(context.log.contains("setHighRefreshRate(pluggedIn)"), "the row's path, not the switch's preference")
    XCTAssertThrowsError(try DewSettings.set("high-refresh-rate", to: "sometimes", env: env))
    XCTAssertNil(env.modals.modal, "followed at once: no restart")
    // An engine that can't follow it live asks to restart, as the row does.
    context.highRefreshRateIsLive = false
    XCTAssertEqual(try DewSettings.set("high-refresh-rate", to: "always", env: env), "always")
    guard case .modalAlert(let alert, _) = env.modals.modal else { return XCTFail("asks to restart: \(String(describing: env.modals.modal))") }
    XCTAssertEqual(alert.title, "Preferences changed")
    XCTAssertFalse(DewSettings.syncs("high-refresh-rate"), "this Mac's own")
  }

  /// Unload after is Settings' menu (3 minutes to 12 hours), 12 hours for anyone who never picked (the wait before there
  /// was a choice); Settings' titles and short forms set it too. This Mac's own, as Unload unused pages is.
  func testUnloadAfterIsTheMenusChoicesAndTakesItsTitles() throws {
    let (env, context) = environment()
    XCTAssertEqual(DewSettings.setting("unload-after")?.kind, .choice(["3m", "5m", "10m", "15m", "30m", "1h", "2h", "6h", "12h"]))
    XCTAssertEqual(DewSettings.setting("unload-after")?.get(env), "12h", "the preview context's default (a Mac over 8 GB)")
    let table: [(said: String, set: String, delay: PageUnloadDelay)] = [
      ("3m", "3m", .threeMinutes), ("3 minutes", "3m", .threeMinutes), ("5 min", "5m", .fiveMinutes), ("10min", "10m", .tenMinutes),
      ("1 hour", "1h", .oneHour), ("60m", "1h", .oneHour), ("2 hours", "2h", .twoHours), ("6H", "6h", .sixHours),
      ("12 hr", "12h", .twelveHours),
    ]
    for row in table {
      XCTAssertEqual(try DewSettings.set("unload-after", to: row.said, env: env), row.set, row.said)
      XCTAssertEqual(context.pageUnloadDelay, row.delay, row.said)
    }
    XCTAssertThrowsError(try DewSettings.set("unload-after", to: "4 minutes", env: env), "only the menu's choices")
    XCTAssertThrowsError(try DewSettings.set("unload-after", to: "5", env: env), "a bare number is no unit")
    XCTAssertFalse(DewSettings.syncs("unload-after"), "this Mac's own")
    XCTAssertEqual(HelpSettingChange.word("30m", key: "unload-after"), "30 minutes", "a card says it as Settings does")
  }

  /// "Favorite rows" takes 2 to 10 (a count of favorites or the number in words too), defaults to 2, syncs, says rows and
  /// favorites on a card, goes up one row at a time with a line a step, and has no control: no Show me where, no Lazy
  /// Search row.
  func testFavoriteRowsSettingChoicesSyncAndOnlyDewAgent() throws {
    let (env, context) = environment()
    XCTAssertEqual(DewSettings.setting("favorite-rows")?.kind, .choice((2...10).map(String.init)))
    XCTAssertEqual(DewSettings.setting("favorite-rows")?.get(env), "2")
    for (said, rows) in [("3", 3), ("nine", 9), ("12 favorites", 4), ("30 favorites", 10), ("ten", 10), ("2 rows", 2), ("6", 6)] {
      XCTAssertEqual(try DewSettings.set("favorite-rows", to: said, env: env), String(rows), said)
      XCTAssertEqual(context.favoriteRows, rows, said)
    }
    XCTAssertThrowsError(try DewSettings.set("favorite-rows", to: "11", env: env), "at most ten rows")
    XCTAssertThrowsError(try DewSettings.set("favorite-rows", to: "12", env: env), "a bare count isn't rows")
    XCTAssertThrowsError(try DewSettings.set("favorite-rows", to: "1", env: env), "never fewer than today's two")
    XCTAssertEqual(BrowserLibrary.favoriteCeiling, 30)
    // Up one row at a time, down any number at once (what `dew` refuses; Dew Agent's card offers the next row).
    XCTAssertNil(DewSettings.favoriteRowsStepRefusal(now: 2, to: 3))
    XCTAssertNil(DewSettings.favoriteRowsStepRefusal(now: 9, to: 2))
    XCTAssertTrue(DewSettings.favoriteRowsStepRefusal(now: 2, to: 4)?.contains("3 is next") == true, "names the next row")
    // A line for every step up, and none at the default; a card's step up has it (its title), going down none.
    XCTAssertNil(DewSettings.favoriteRowsLine(2))
    for rows in 3...10 { XCTAssertNotNil(DewSettings.favoriteRowsLine(rows), "\(rows)") }
    // The shrug as written: one backslash, the arm.
    XCTAssertTrue(DewSettings.favoriteRowsLine(9)?.hasSuffix(" ¯\\_(ツ)_/¯") == true)
    XCTAssertEqual(DewSettings.favoriteRowsLine(9)?.filter { $0 == "\\" }.count, 1)
    func step(_ from: Int, _ to: Int) -> HelpSettingChange {
      HelpSettingChange(key: "favorite-rows", section: "Favorites", title: "Favorite rows", from: String(from), to: String(to))
    }
    XCTAssertEqual(step(2, 3).stepLine, DewSettings.favoriteRowsLine(3))
    XCTAssertNil(step(5, 2).stepLine, "down: no line")
    // The steps toward a goal: one row at a time, never past it or ten; none once there.
    XCTAssertEqual(DewSettings.favoriteRowsNext(now: 2, goal: 6), 3)
    XCTAssertEqual(DewSettings.favoriteRowsNext(now: 5, goal: 6), 6)
    XCTAssertNil(DewSettings.favoriteRowsNext(now: 6, goal: 6))
    XCTAssertNil(DewSettings.favoriteRowsNext(now: 10, goal: 12))
    XCTAssertTrue(DewSettings.syncs("favorite-rows"))
    XCTAssertEqual(DewSettings.helpAccess("favorite-rows"), .card)
    XCTAssertEqual(HelpSettingChange.word("3", key: "favorite-rows"), "3 rows (9 favorites)")
    XCTAssertEqual(HelpSettingChange.word("10", key: "favorite-rows"), "10 rows (30 favorites)")
    XCTAssertFalse(UIAnchors.isInSettings("favorite-rows"), "no Show me where")
    XCTAssertTrue(LazySearchSettings.rows(for: "favorite rows", env: env, limit: 5).isEmpty, "no Lazy Search row")
    // Settings › Shortcuts lists Go to favorite up to the rows (the context's: here 2, then 3).
    func listed() -> [Int] { env.shortcutSettingsCommands().compactMap { Commands.favoritePlace(of: $0.id) } }
    _ = try DewSettings.set("favorite-rows", to: "2", env: env)
    XCTAssertEqual(listed(), Array(0..<6))
    XCTAssertFalse(env.showsCommand(.goToFavorite(6)))
    _ = try DewSettings.set("favorite-rows", to: "3", env: env)
    XCTAssertEqual(listed(), Array(0..<9))
  }

  /// "Open new pages at" takes top or bottom, defaults to top, syncs across Macs, and formats as Settings' labels.
  func testNewPagePositionSettingChoicesAndSync() throws {
    let (env, context) = environment()
    XCTAssertEqual(DewSettings.setting("new-page-position")?.kind, .choice(["top", "bottom"]))
    XCTAssertEqual(DewSettings.setting("new-page-position")?.get(env), "top")
    XCTAssertEqual(try DewSettings.set("new-page-position", to: "bottom", env: env), "bottom")
    XCTAssertEqual(context.newPagePosition, .bottom)
    XCTAssertEqual(try DewSettings.set("new-page-position", to: "TOP", env: env), "top")
    XCTAssertEqual(context.newPagePosition, .top)
    XCTAssertThrowsError(try DewSettings.set("new-page-position", to: "middle", env: env))
    XCTAssertTrue(DewSettings.syncs("new-page-position"))
    XCTAssertEqual(HelpSettingChange.word("bottom", key: "new-page-position"), "Bottom")
    XCTAssertEqual(HelpSettingChange.word("top", key: "new-page-position"), "Top")
    context.setBoolPreference(.classicSidebar, true)
    XCTAssertNotNil(DewSettings.unavailableReason("new-page-position", env: env))
    XCTAssertThrowsError(try DewSettings.set("new-page-position", to: "bottom", env: env))
  }

  /// "When switching workspaces" takes last-visited or new-page, defaults to last-visited, syncs, and formats nicely.
  func testWorkspaceSwitchLandingSettingChoicesAndSync() throws {
    let (env, context) = environment()
    XCTAssertEqual(DewSettings.setting("workspace-switch-landing")?.kind, .choice(["last-visited", "new-page"]))
    XCTAssertEqual(DewSettings.setting("workspace-switch-landing")?.get(env), "last-visited")
    XCTAssertEqual(try DewSettings.set("workspace-switch-landing", to: "new-page", env: env), "new-page")
    XCTAssertEqual(context.workspaceSwitchLanding, .newPage)
    XCTAssertEqual(try DewSettings.set("workspace-switch-landing", to: "LAST-VISITED", env: env), "last-visited")
    XCTAssertEqual(context.workspaceSwitchLanding, .lastVisited)
    XCTAssertThrowsError(try DewSettings.set("workspace-switch-landing", to: "home", env: env))
    XCTAssertTrue(DewSettings.syncs("workspace-switch-landing"))
    XCTAssertEqual(HelpSettingChange.word("new-page", key: "workspace-switch-landing"), "New page")
    XCTAssertEqual(HelpSettingChange.word("last-visited", key: "workspace-switch-landing"), "Last visited page")
  }

  func testSearchEngineMustBeAnEngineOrATemplate() throws {
    let (env, _) = environment()
    XCTAssertEqual(try DewSettings.set("search-engine", to: "Google", env: env), "google", "a name in any case")
    XCTAssertEqual(try DewSettings.set("search-engine", to: "kagi", env: env), SearchEngine.kagi.rawValue, "the name Dew shows, for one saved as its address")
    XCTAssertEqual(try DewSettings.set("search-engine", to: "https://kagi.com/search?q=%s", env: env), SearchEngine.kagi.rawValue, "Kagi's own address is Kagi")
    let template = "https://example.com/s?q=%s"
    XCTAssertEqual(try DewSettings.set("search-engine", to: template, env: env), template, "saved with %s, as other browsers write it")
    XCTAssertEqual(try DewSettings.set("search-engine", to: "https://example.com/s?q=", env: env), template, "added after a trailing =")
    XCTAssertEqual(try DewSettings.set("search-engine", to: "https://example.com/s?q=[searchTerms]", env: env), template, "[searchTerms] read as %s")
    XCTAssertEqual(try DewSettings.set("search-engine", to: "https://example.com/s?q=[searchTerms]&hl=en", env: env), "https://example.com/s?q=%s&hl=en")
    _ = try DewSettings.set("search-engine", to: template, env: env)
    for bad in ["Goggle", "https://example.com/", "https://example.com/s?q=x", "example.com/s?q=[searchTerms]", "file:///x?q=[searchTerms]"] {
      XCTAssertThrowsError(try DewSettings.set("search-engine", to: bad, env: env), bad)
    }
    XCTAssertEqual(env.settings.settings.preferredSearchEngine.rawValue, template, "a refused value changes nothing")
  }

  /// `dew settings` changes Site Search's keywords one at a time (`set site-search <keyword> <address>`, `remove`), as
  /// Settings › Site Search does: its checks and its words, and the store it saves. A list has no whole value to set.
  func testSiteSearchKeywordsAreAListChangedAnItemAtATime() throws {
    let (env, _) = environment()
    XCTAssertEqual(try DewSettings.setItem("site-search", " HN ", to: "hn.algolia.com/?q=%s", env: env), "https://hn.algolia.com/?q=%s")
    XCTAssertEqual(env.settings.settings.siteSearchShortcuts, ["hn": "https://hn.algolia.com/?q=%s"])
    XCTAssertEqual(try DewSettings.item("site-search", "HN", env: env), "https://hn.algolia.com/?q=%s")
    XCTAssertEqual(DewSettings.setting("site-search")?.get(env), "hn")
    XCTAssertThrowsError(try DewSettings.setItem("site-search", "hn", to: "https://hn.algolia.com/", env: env)) { error in
      XCTAssertEqual(error as? DewSettingError, .invalidItem(key: "site-search", item: "hn", reason: SiteSearchKeywords.Problem.addressWithoutSearchTerms.message))
    }
    XCTAssertThrowsError(try DewSettings.set("site-search", to: "hn", env: env), "a list has no whole value")
    XCTAssertThrowsError(try DewSettings.setItem("theme", "x", to: "dark", env: env), "only a list has items")
    XCTAssertEqual(try DewSettings.setItem("site-search", "hn", to: "", env: env), "", "nothing removes it")
    XCTAssertEqual(env.settings.settings.siteSearchShortcuts, [:])
  }

  /// `dew settings` turns Dew's own keywords off and on (`site-search-built-in`): its list is the ones turned off, and an
  /// item with no value is on.
  func testBuiltInSiteSearchKeywordsTurnOffAndOn() throws {
    let (env, _) = environment()
    XCTAssertEqual(try DewSettings.setItem("site-search-built-in", "YT", to: "off", env: env), "off")
    XCTAssertEqual(try DewSettings.setItem("site-search-built-in", "gh", to: "false", env: env), "off")
    XCTAssertEqual(env.settings.settings.siteSearchOff, ["yt", "gh"])
    XCTAssertEqual(DewSettings.setting("site-search-built-in")?.list?.items(env).map(\.name), ["yt", "gh"], "in Settings' order")
    XCTAssertEqual(try DewSettings.item("site-search-built-in", "gh", env: env), "off")
    XCTAssertEqual(try DewSettings.setItem("site-search-built-in", "gh", to: "on", env: env), "", "on: no longer in the list")
    XCTAssertEqual(try DewSettings.setItem("site-search-built-in", "yt", to: "", env: env), "")
    XCTAssertEqual(env.settings.settings.siteSearchOff, [])
    XCTAssertThrowsError(try DewSettings.setItem("site-search-built-in", "hn", to: "off", env: env)) { error in
      XCTAssertEqual(error as? DewSettingError, .invalidItem(key: "site-search-built-in", item: "hn", reason: "Dew has no built-in keyword hn."))
    }
    XCTAssertThrowsError(try DewSettings.setItem("site-search-built-in", "gh", to: "sometimes", env: env))
  }

  // MARK: What a page or workspace named on the command line means

  private let home = UUID(uuidString: "A1B2C3D4-0000-4000-8000-000000000001")!
  private let alpha = UUID(uuidString: "726BF918-0000-4000-8000-000000000002")!
  private let beta = UUID(uuidString: "12345678-0000-4000-8000-000000000003")!
  private let archived = UUID(uuidString: "726C0000-0000-4000-8000-000000000004")!

  private func find(_ text: String, partialTitles: Bool = false) -> DewReference.Match {
    DewReference.find(text, numbered: [home, alpha, beta], among: [.init(id: home, title: "Home"), .init(id: alpha, title: "Alpha"), .init(id: beta, title: "Beta"),
                                                                  .init(id: archived, title: "Old beta")], partialTitles: partialTitles)
  }

  func testNothingNamesNothing() {
    XCTAssertEqual(find(""), .empty, "every id starts with an empty string")
    XCTAssertEqual(find("  "), .empty)
    XCTAssertEqual(DewReference.find("", numbered: [home], among: [.init(id: home)]), .empty, "even with only one to match")
  }

  func testANumberIsAPlaceInTheListNotTheStartOfAnID() {
    XCTAssertEqual(find("2"), .found(alpha))
    XCTAssertEqual(find("7"), .none, "out of range, though an id starts with a 7")
    XCTAssertEqual(find("0"), .none)
    XCTAssertEqual(find("-1"), .none)
    XCTAssertEqual(find("1234"), .none, "not the start of an all-digit id")
    XCTAssertEqual(find("12345678"), .found(beta), "a whole short id can be all digits")
  }

  func testANumberThatIsAlsoATitleIsNotGuessedAt() {
    let titled = [DewReference.Candidate(id: home, title: "Home"), .init(id: alpha, title: "1"), .init(id: beta, title: "2024")]
    XCTAssertEqual(DewReference.find("1", numbered: [home, alpha, beta], among: titled), .ambiguous(2), "number 1, and another titled 1")
    XCTAssertEqual(DewReference.find("2024", numbered: [home, alpha, beta], among: titled), .found(beta))
  }

  func testTitlesComeBeforeIDs() {
    let titled = [DewReference.Candidate(id: home, title: "726b"), .init(id: alpha, title: "Alpha")]
    XCTAssertEqual(DewReference.find("726B", numbered: [], among: titled), .found(home))
    XCTAssertEqual(find("ALPHA"), .found(alpha))
    let twins = [DewReference.Candidate(id: home, title: "Same"), .init(id: alpha, title: "same")]
    XCTAssertEqual(DewReference.find("same", numbered: [], among: twins), .ambiguous(2))
  }

  func testAnIDPrefixIsLongEnoughAndMatchesOne() {
    XCTAssertEqual(find("a"), .none, "one character matches by luck")
    XCTAssertEqual(find("a1b"), .none)
    XCTAssertEqual(find("a1b2"), .found(home))
    XCTAssertEqual(find("726B"), .found(alpha), "any case; 726c isn't 726b")
    XCTAssertEqual(find("726bf918-0000-4000-8000-000000000002"), .found(alpha), "the whole id")
    let close = [DewReference.Candidate(id: alpha), .init(id: UUID(uuidString: "726BF918-1111-4000-8000-000000000005")!)]
    XCTAssertEqual(DewReference.find("726bf918", numbered: [], among: close), .ambiguous(2), "more than one is never the first of them")
  }

  func testPartOfATitleOnlyWhenAllowed() {
    XCTAssertEqual(find("alp"), .none)
    XCTAssertEqual(find("alp", partialTitles: true), .found(alpha))
    XCTAssertEqual(find("beta", partialTitles: true), .found(beta), "an exact title beats part of another")
    XCTAssertEqual(find("a", partialTitles: true), .ambiguous(3), "the titles with an a in them, not the id that starts with one")
  }

  func testTranslationLanguageIsANameFromTheList() throws {
    let (env, context) = environment()
    XCTAssertEqual(try DewSettings.set("translation-language", to: "french", env: env), "French")
    XCTAssertEqual(context.preferredLanguage, "French")
    XCTAssertThrowsError(try DewSettings.set("translation-language", to: "fr", env: env))
  }

  func testDownloadsFolderMustExist() throws {
    let (env, context) = environment()
    let dir = try scratch()
    XCTAssertEqual(try DewSettings.set("downloads-folder", to: dir.path, env: env), dir.path)
    XCTAssertEqual(context.downloadsFolder?.path, dir.path)
    XCTAssertThrowsError(try DewSettings.set("downloads-folder", to: "relative/folder", env: env))
    XCTAssertThrowsError(try DewSettings.set("downloads-folder", to: dir.appendingPathComponent("missing").path, env: env))
  }

  func testThemeColorsIsJSONAndBadJSONIsRefused() throws {
    let (env, context) = environment()
    XCTAssertThrowsError(try DewSettings.set("theme-colors", to: "{not json", env: env))
    XCTAssertEqual(context.colorScheme, .magic, "a refused value changes nothing")
    XCTAssertEqual(context.customTheme, .default)
    _ = try DewSettings.set("theme-colors", to: #"{"dots":[{"hue":200,"chroma":0.6}]}"#, env: env)
    XCTAssertEqual(context.colorScheme, .magic, "only the colors: Theme is its own setting (`dew settings set theme custom`)")
    XCTAssertEqual(context.customTheme.dots.first?.hue ?? 0, 200, accuracy: 0.001)
  }

  func testBadValuesAndKeysAreRefused() {
    let (env, _) = environment()
    XCTAssertThrowsError(try DewSettings.set("animations", to: "maybe", env: env)) { error in
      XCTAssertEqual(error as? DewSettingError, .invalidValue(key: "animations", value: "maybe", expected: "on or off"))
    }
    XCTAssertThrowsError(try DewSettings.set("theme", to: "purple", env: env))
    XCTAssertThrowsError(try DewSettings.set("no-such-setting", to: "on", env: env)) { error in
      XCTAssertEqual(error as? DewSettingError, .unknownKey("no-such-setting"))
    }
  }

  // MARK: Wire

  /// A Dew restarting to update leaves a mark that holds until its time, never longer than a mark can, and goes when
  /// taken down; `dew` waits for the new Dew while it holds.
  func testTheUpdatingMarkHoldsUntilItsTime() throws {
    let profile = FileManager.default.temporaryDirectory.appendingPathComponent("dew-updating-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: profile) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    XCTAssertNil(DewWire.updatingUntil(profile: profile, now: now), "no mark")
    DewWire.markUpdating(profile: profile, until: now.addingTimeInterval(60))
    XCTAssertEqual(DewWire.updatingUntil(profile: profile, now: now)?.timeIntervalSince1970, now.addingTimeInterval(60).timeIntervalSince1970)
    XCTAssertNil(DewWire.updatingUntil(profile: profile, now: now.addingTimeInterval(61)), "its time passed")
    DewWire.markUpdating(profile: profile, until: now.addingTimeInterval(3600))
    XCTAssertNil(DewWire.updatingUntil(profile: profile, now: now), "further off than a mark can be (a clock set back since): holds nothing")
    let mine = now.addingTimeInterval(90), later = now.addingTimeInterval(100)
    DewWire.markUpdating(profile: profile, until: later)
    DewWire.clearUpdating(profile: profile, onlyUntil: mine)
    XCTAssertEqual(DewWire.updatingUntil(profile: profile, now: now), later, "an earlier attempt's clean-up leaves a later one's mark")
    DewWire.clearUpdating(profile: profile, onlyUntil: later)
    XCTAssertNil(DewWire.updatingUntil(profile: profile, now: now), "its own attempt takes it down")
    DewWire.markUpdating(profile: profile, until: later)
    DewWire.clearUpdating(profile: profile)
    XCTAssertNil(DewWire.updatingUntil(profile: profile, now: now), "the new Dew takes any down")
  }

  func testSocketPathFitsAUnixSocket() {
    let short = URL(fileURLWithPath: "/Users/someone/Library/Application Support/Dew")
    XCTAssertEqual(DewWire.socketPath(forProfile: short), short.path + "/dew.sock")
    let long = URL(fileURLWithPath: "/tmp/" + String(repeating: "deep/", count: 30))
    let path = DewWire.socketPath(forProfile: long)
    XCTAssertLessThanOrEqual(path.utf8.count, 103)
    XCTAssertEqual(path, DewWire.socketPath(forProfile: long), "both sides find the same one")
  }

  func testALongProfileFindsTheSameSocketBeforeAndAfterItsFolderExists() throws {
    // /private/tmp is what makes this a test: Foundation shortens it to /tmp only for a path that exists.
    let deep = "dew-socket-" + UUID().uuidString + "/" + String(repeating: "long-folder-name/", count: 6)
    let spelled = URL(fileURLWithPath: "/private/tmp/" + deep)
    addTeardownBlock { try? FileManager.default.removeItem(atPath: "/private/tmp/" + deep.prefix(while: { $0 != "/" })) }
    let before = DewWire.socketPath(forProfile: spelled)
    XCTAssertTrue(before.contains("/dew-"), "long enough to be hashed")
    try FileManager.default.createDirectory(at: spelled, withIntermediateDirectories: true)
    XCTAssertEqual(DewWire.socketPath(forProfile: spelled), before)
    XCTAssertEqual(DewWire.socketPath(forProfile: URL(fileURLWithPath: "/tmp/" + deep)), before, "either spelling")
  }

  func testDewsBundleIdsAreTheRealAppsAndItsCopies() {
    for id in ["com.dewbrowser.macos", "com.dewbrowser.macos.dev", "com.dewbrowser.macos.dev.permission-trial.20261118-120000",
               "com.dewbrowser.macos.updatetest"] {
      XCTAssertTrue(DewWire.isDew(bundleIdentifier: id), id)
    }
    for id in ["com.google.Chrome", "com.dewbrowser.macosx", "com.example.browser", ""] {
      XCTAssertFalse(DewWire.isDew(bundleIdentifier: id), id)
    }
    XCTAssertFalse(DewWire.isDew(bundleIdentifier: nil))
  }

  func testTheSwitchIsOffUntilTurnedOnWhateverTheBundleID() {
    XCTAssertFalse(DewWire.commandLineControlIsOn(stored: nil), "off with nothing saved, a copy with another id too")
    XCTAssertTrue(DewWire.commandLineControlIsOn(stored: true))
    XCTAssertFalse(DewWire.commandLineControlIsOn(stored: false))
  }

  // MARK: Install

  private func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("dew-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
  }

  private let tool = DewInstaller.tool(inApp: URL(fileURLWithPath: "/Applications/Dew.app"))

  private func target(of link: URL) throws -> String { try FileManager.default.destinationOfSymbolicLink(atPath: link.path) }

  func testInstallLinksInTheFirstFolderItCanWriteAndMakesIt() throws {
    let dir = try scratch().appendingPathComponent("not/yet")
    let link = try DewInstaller.install(tool, into: [dir])
    XCTAssertEqual(link.lastPathComponent, "dew")
    XCTAssertEqual(try target(of: link), tool.path)
    XCTAssertEqual(DewInstaller.installedLink(to: tool, in: [dir])?.path, link.path)
  }

  func testInstallFallsThroughAFolderItCantWrite() throws {
    let root = try scratch()
    let file = root.appendingPathComponent("a-file")
    try Data().write(to: file)
    let second = root.appendingPathComponent("second")
    let link = try DewInstaller.install(tool, into: [file.appendingPathComponent("bin"), second])
    XCTAssertEqual(link.deletingLastPathComponent().lastPathComponent, "second")
    XCTAssertThrowsError(try DewInstaller.install(tool, into: [file.appendingPathComponent("bin")])) { error in
      XCTAssertEqual(error as? DewInstaller.Failure, .notWritable(paths: [file.appendingPathComponent("bin").path]))
    }
  }

  func testInstallReplacesOnlyDewsOwnLink() throws {
    let root = try scratch()
    // Another Dew.app's tool, gone since: replaced.
    let link = root.appendingPathComponent("dew")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Old/Dew.app/Contents/Helpers/dew")
    try DewInstaller.install(tool, into: [root])
    XCTAssertEqual(try target(of: link), tool.path)
    // Already installed: left as it is.
    XCTAssertEqual(try DewInstaller.install(tool, into: [root]).path, link.path)
    // A link to where the tool was before Contents/Helpers: Dew's, replaced.
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/Applications/Dew.app/Contents/MacOS/dew")
    try DewInstaller.install(tool, into: [root])
    XCTAssertEqual(try target(of: link), tool.path)
  }

  func testTheToolIsntInContentsMacOS() {
    // On a case-insensitive disk Contents/MacOS/dew is the app's executable, Dew.
    XCTAssertEqual(tool.path, "/Applications/Dew.app/Contents/Helpers/dew")
    XCTAssertEqual(DewInstaller.oldTool(inApp: URL(fileURLWithPath: "/Applications/Dew.app")).path, "/Applications/Dew.app/Contents/MacOS/dew")
  }

  func testALinkFromBeforeTheMoveIsRepointedWhereItsFolderCanBeWritten() throws {
    let app = URL(fileURLWithPath: "/Applications/Dew.app")
    let root = try scratch(), writable = root.appendingPathComponent("bin"), locked = root.appendingPathComponent("locked")
    for folder in [writable, locked] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("dew").path, withDestinationPath: DewInstaller.oldTool(inApp: app).path)
    }
    let other = root.appendingPathComponent("other")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: other.appendingPathComponent("dew").path, withDestinationPath: "/Elsewhere/Dew.app/Contents/MacOS/dew")
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
    addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

    XCTAssertEqual(DewInstaller.repointOldLinks(app: app, in: [writable, locked, other]).map(\.path), [writable.appendingPathComponent("dew").path])
    XCTAssertEqual(try target(of: writable.appendingPathComponent("dew")), tool.path)
    XCTAssertEqual(try target(of: locked.appendingPathComponent("dew")), DewInstaller.oldTool(inApp: app).path, "can't be written: left")
    XCTAssertEqual(try target(of: other.appendingPathComponent("dew")), "/Elsewhere/Dew.app/Contents/MacOS/dew", "another app's: left")
    XCTAssertTrue(DewInstaller.repointOldLinks(app: app, in: [writable]).isEmpty, "once")

    // Started through the link that's left, the app says how to fix it and starts nothing.
    let answer = DewInstaller.answerOldTool(app: app, path: "\(writable.path):\(locked.path)")
    XCTAssertTrue(answer.contains("sudo ln -sf \"\(tool.path)\" \"\(locked.appendingPathComponent("dew").path)\""), answer)
    XCTAssertFalse(answer.contains(writable.path), "the fixed one isn't mentioned again")
    XCTAssertTrue(DewInstaller.answerOldTool(app: app, path: "/usr/bin").contains("\"\(tool.path)\" install"))
  }

  func testOnlyTheLowercaseNameIsTheOldTool() {
    XCTAssertTrue(DewInstaller.startedAsOldTool(arguments: ["dew", "status"]))
    XCTAssertTrue(DewInstaller.startedAsOldTool(arguments: ["/usr/local/bin/dew"]))
    XCTAssertFalse(DewInstaller.startedAsOldTool(arguments: ["/Applications/Dew.app/Contents/MacOS/Dew"]))
    XCTAssertFalse(DewInstaller.startedAsOldTool(arguments: ["/Applications/Dew.app/Contents/MacOS/Dew", "dew"]))
    XCTAssertFalse(DewInstaller.startedAsOldTool(arguments: []))
  }

  func testInstallRefusesADewThatIsntDews() throws {
    let root = try scratch()
    let link = root.appendingPathComponent("dew")
    try Data("#!/bin/sh\n".utf8).write(to: link)
    XCTAssertThrowsError(try DewInstaller.install(tool, into: [root, root.appendingPathComponent("other")])) { error in
      XCTAssertEqual(error as? DewInstaller.Failure, .notDews(path: link.path))
    }
    XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "#!/bin/sh\n", "left alone")
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("other").path), "not installed behind it")

    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/opt/other/bin/dew")
    XCTAssertThrowsError(try DewInstaller.install(tool, into: [root]), "a link to another tool, even a broken one")

    try DewInstaller.install(tool, into: [root], force: true)
    XCTAssertEqual(try target(of: link), tool.path)
  }

  func testOnThePATHHoweverItIsSpelled() throws {
    let root = try scratch()
    let dir = root.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let link = root.appendingPathComponent("linked")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)

    XCTAssertTrue(DewInstaller.isOnPATH(dir, path: "/usr/bin:\(dir.path)"))
    XCTAssertTrue(DewInstaller.isOnPATH(dir, path: "/usr/bin:\(dir.path)/"), "a trailing slash")
    XCTAssertTrue(DewInstaller.isOnPATH(dir, path: "\(root.path)/./bin:/usr/bin"), "not normalized")
    XCTAssertTrue(DewInstaller.isOnPATH(dir, path: link.path), "through a link")
    XCTAssertTrue(DewInstaller.isOnPATH(link, path: dir.path), "the folder itself reached through a link")

    XCTAssertFalse(DewInstaller.isOnPATH(dir, path: "/usr/bin:/bin"))
    XCTAssertFalse(DewInstaller.isOnPATH(dir, path: "\(dir.path)-other:\(root.path)"), "a neighbor, or its parent")
    XCTAssertFalse(DewInstaller.isOnPATH(dir, path: ""))
    XCTAssertFalse(DewInstaller.isOnPATH(URL(fileURLWithPath: FileManager.default.currentDirectoryPath), path: ":."), "relative entries don't count")
  }

  func testPathLine() {
    let home = URL(fileURLWithPath: "/Users/someone")
    XCTAssertEqual(DewInstaller.pathLine(for: home.appendingPathComponent(".local/bin"), home: home), "export PATH=\"$HOME/.local/bin:$PATH\"")
    XCTAssertEqual(DewInstaller.pathLine(for: URL(fileURLWithPath: "/opt/bin"), home: home), "export PATH=\"/opt/bin:$PATH\"")
  }

  func testLoginShellVariablesAreFoundAmongWhatAProfilePrints() {
    XCTAssertEqual(DewCommandInstall.parseVariables("hello from zshrc\n__DEW_PATH__/usr/bin:/bin__DEW_PATH__", count: 1), ["/usr/bin:/bin"])
    XCTAssertEqual(DewCommandInstall.parseVariables("__DEW_PATH__/usr/bin__DEW_PATH____DEW_PATH__ bye", count: 2), ["/usr/bin", ""])
    XCTAssertNil(DewCommandInstall.parseVariables("no markers", count: 1))
  }

  func testDataFolders() {
    XCTAssertEqual(DewWire.defaultDataFolderName(bundleIdentifier: "com.dewbrowser.macos"), "Dew")
    XCTAssertEqual(DewWire.defaultDataFolderName(bundleIdentifier: "com.dewbrowser.macos.dev"), "Dew (com.dewbrowser.macos.dev)")
  }

  // MARK: Native list menus

  func testANativeListOpenedDuringDewInputIsClosedUnlessThePersonOpenedIt() {
    let now: TimeInterval = 1000
    func closes(buttons: Int = 0, person: TimeInterval? = nil, _ event: (NSEvent.EventType, Int, TimeInterval)?) -> Bool {
      DewNativeLists.closes(pressedMouseButtons: buttons, personInputAt: person, currentEvent: event.map { ($0.0, $0.1, $0.2) }, now: now)
    }
    XCTAssertTrue(closes(nil), "no event: dew's input opened it")
    XCTAssertTrue(closes((.leftMouseDown, 0, now - 0.1)), "a press with no window (DevTools keys)")
    XCTAssertTrue(closes((.leftMouseDown, 42, now - 5)), "the person's press long ago")
    XCTAssertTrue(closes(person: now - 5, nil), "the person's input seen long ago")
    XCTAssertTrue(closes((.mouseMoved, 42, now)), "not a press or release")
    XCTAssertFalse(closes(buttons: 1, nil), "a mouse button is down")
    XCTAssertFalse(closes((.leftMouseDown, 42, now - 0.2)), "the person's click")
    XCTAssertFalse(closes((.leftMouseUp, 42, now - 0.2)), "the release of a quick click")
    XCTAssertFalse(closes((.keyDown, 42, now - 0.2)), "the person's key (Space, an arrow)")
    XCTAssertFalse(closes((.keyUp, 42, now - 0.2)), "its release")
    XCTAssertFalse(closes(person: now - 0.3, (.mouseMoved, 42, now)), "the person's press seen by the monitor, whatever is current")
  }
}
