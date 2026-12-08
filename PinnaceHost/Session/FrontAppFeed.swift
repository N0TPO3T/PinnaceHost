import AppKit
import Foundation
import OSLog
import PinnaceHostKit
import PinnaceProtocol

private let log = Logger.host("FrontAppFeed")

/// What follows the frontmost app to the phones: its menu bar, its Touch Bar, and the text input focus is in.
final class FrontAppFeed {
  /// Nil while idle or when this macOS has no Touch Bar simulator.
  private var touchBarReader: TouchBarReader?
  private var isActive = false
  private var generation = 0
  private let menuReader = MenuBarReader()
  /// The stage's area, while there is a stage; only an input on it is told to the phone.
  private let stageArea: () -> CGRect?
  private let hasSessions: () -> Bool
  /// Sends to every session.
  private let broadcast: Reply
  /// Sends to the session operating the Mac.
  private let tellController: (ControlResponse) -> Void

  /// The app last seen in front, other than the host itself.
  private var target: NSRunningApplication?
  /// Previews of the tabs in Touch Bar tab scrubbers, by title, captured as each tab is shown.
  private var tabPreviews: [String: Data] = [:]
  /// Coalesces in-app UI, focus, and title changes before reading and diffing the Touch Bar.
  private var touchBarSync: Task<Void, Never>?
  /// The last Touch Bar broadcast or replied, so unchanged snapshots are not re-sent.
  private var lastSentTouchBar: (pid: pid_t, items: [TouchBarItem])?
  /// Where focus is sent to the phone once it settles: an app coming forward can report it in a text field, then in
  /// the window, within milliseconds.
  private var focusFollow: Task<Void, Never>?
  /// The text input focus is in, while it is in one.
  private var focusedText: FocusedText?
  /// Where `focusedText` was last sent, so a notification that moved nothing sends nothing.
  private var focusedTextLocation: FocusedText.Location?
  /// Coalesces the burst of value and selection notifications one keystroke sets off.
  private var caretFollow: Task<Void, Never>?

  init(
    stageArea: @escaping () -> CGRect?, hasSessions: @escaping () -> Bool,
    broadcast: Reply, tellController: @escaping (ControlResponse) -> Void
  ) {
    self.stageArea = stageArea
    self.hasSessions = hasSessions
    self.broadcast = broadcast
    self.tellController = tellController
  }

  func setActive(_ active: Bool) {
    guard isActive != active else { return }
    isActive = active
    generation &+= 1
    if active {
      touchBarReader = TouchBarReader()
    } else {
      touchBarSync?.cancel()
      touchBarSync = nil
      focusFollow?.cancel()
      focusFollow = nil
      caretFollow?.cancel()
      caretFollow = nil
      touchBarReader?.invalidate()
      touchBarReader = nil
      target = nil
      lastSentTouchBar = nil
      focusedText = nil
      focusedTextLocation = nil
      tabPreviews.removeAll()
    }
  }

  private func isCurrent(_ generation: Int) -> Bool {
    !Task.isCancelled && hasSessions() && self.generation == generation
  }

  /// Answers `fetchTouchBar` with the frontmost app's Touch Bar and every tab preview kept for it.
  func fetchTouchBar(reply: Reply) async {
    guard hasSessions(), let app = target ?? TargetApp.frontmost else { return }
    let generation = self.generation
    let snapshot = await touchBar(of: app, withEveryPreview: true, capturePreview: true)
    guard isCurrent(generation) else { return }
    lastSentTouchBar = (app.processIdentifier, snapshot.items)
    reply(.touchBar(pid: app.processIdentifier, items: snapshot.items))
    snapshot.previews.forEach(reply.blob)
  }

  /// Presses the Touch Bar item at `path`, replies fast (~35ms) for snappy toggle/popover feedback, then schedules a
  /// settle check (220ms) for animated transitions and tab previews.
  func pressTouchBarItem(at path: [Int], in processIdentifier: pid_t, reply: Reply) async {
    guard hasSessions(), let touchBarReader,
          let app = NSRunningApplication(processIdentifier: processIdentifier) else { return }
    let generation = self.generation
    do throws(TouchBarReadError) {
      try await touchBarReader.press(path, in: processIdentifier)
    } catch {
      guard isCurrent(generation) else { return }
      return reply(.touchBarFailed(failure: Failure(error)))
    }
    guard isCurrent(generation) else { return }
    try? await Task.sleep(for: .milliseconds(35))
    guard isCurrent(generation) else { return }
    let snapshot = await touchBar(of: app, withEveryPreview: false, capturePreview: false)
    guard isCurrent(generation) else { return }
    lastSentTouchBar = (app.processIdentifier, snapshot.items)
    reply(.touchBar(pid: app.processIdentifier, items: snapshot.items))
    scheduleTouchBarSync(delay: .milliseconds(220), capturePreview: true)
  }

  /// Sets the normalized `0...1` value of a Touch Bar slider at `path`, then coalesces a state sync.
  func setTouchBarValue(_ value: Double, at path: [Int], in processIdentifier: pid_t, reply: Reply) async {
    guard hasSessions(), let touchBarReader, NSRunningApplication(processIdentifier: processIdentifier) != nil
    else { return }
    let generation = self.generation
    do throws(TouchBarReadError) {
      try await touchBarReader.setValue(value, at: path, in: processIdentifier)
    } catch {
      guard isCurrent(generation) else { return }
      return reply(.touchBarFailed(failure: Failure(error)))
    }
    guard isCurrent(generation) else { return }
    scheduleTouchBarSync(delay: .milliseconds(90), capturePreview: false)
  }

  /// Takes keyboard focus out of the text input it is in, as the phone puts its keyboard away.
  func leaveTextInput() async {
    await focusedText?.leave()
  }

  /// The text or value of `element` changed: follow the caret if typing in `focusedText`, otherwise sync Touch Bar state
  /// (e.g. a segment, checkbox, color well, or slider value changed in the app).
  func textChanged(in element: AXUIElement) {
    guard hasSessions() else { return }
    if let focusedText, CFEqual(focusedText.element, element) {
      followCaret()
    } else {
      scheduleTouchBarSync(delay: .milliseconds(90))
    }
  }

  /// Answers the phone's menu requests. Presses reply only when they fail.
  func menuResponse(to request: ControlRequest) async -> ControlResponse? {
    guard hasSessions() else { return nil }
    let generation = self.generation
    do throws(MenuBarError) {
      switch request {
      case .fetchMenuBar:
        guard let app = target ?? TargetApp.frontmost else { return nil }
        let bar = try await menuBar(of: app)
        return isCurrent(generation) ? .menuBar(bar) : nil
      case .fetchMenu(let processIdentifier, let index):
        let items = try await menuReader.items(ofMenu: index, in: processIdentifier)
        guard isCurrent(generation) else { return nil }
        return .menu(pid: processIdentifier, index: index, items: items)
      case .pressMenuItem(let processIdentifier, let path):
        try await menuReader.press(path, in: processIdentifier)
        guard isCurrent(generation) else { return nil }
        scheduleTouchBarSync(delay: .milliseconds(120), capturePreview: true)
        return nil
      default:
        return nil
      }
    } catch {
      guard isCurrent(generation) else { return nil }
      return .menuFailed(failure: Failure(error))
    }
  }

  func followFrontmostApp() async {
    guard hasSessions(), !Task.isCancelled, let app = TargetApp.frontmost else { return }
    let generation = self.generation
    target = app
    touchBarSync?.cancel()
    try? await Task.sleep(for: .milliseconds(80))
    guard isCurrent(generation), target == app else { return }
    touchBarSync?.cancel()
    let menuBar = (try? await menuBar(of: app))
      ?? MenuBar(pid: app.processIdentifier, appName: app.localizedName, titles: [])
    guard isCurrent(generation), target == app else { return }
    broadcast(.menuBar(menuBar))
    let snapshot = await touchBar(of: app, withEveryPreview: true, capturePreview: false)
    guard isCurrent(generation), target == app else { return }
    lastSentTouchBar = (app.processIdentifier, snapshot.items)
    broadcast(.touchBar(pid: app.processIdentifier, items: snapshot.items))
    snapshot.previews.forEach(broadcast.blob)
    // Cold-launched or heavy apps finish populating their Touch Bar and window content shortly after activation.
    scheduleTouchBarSync(delay: .milliseconds(380), capturePreview: true)
  }

  /// Debounces Touch Bar reads across focus, UI, and title notifications, broadcasting only when items or previews change.
  func scheduleTouchBarSync(delay: Duration = .milliseconds(80), capturePreview: Bool = false) {
    guard hasSessions() else { return }
    touchBarSync?.cancel()
    touchBarSync = Task {
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled, hasSessions(), let app = TargetApp.frontmost else { return }
      target = app
      let snapshot = await touchBar(of: app, withEveryPreview: false, capturePreview: capturePreview)
      guard !Task.isCancelled, hasSessions() else { return }
      let changed = lastSentTouchBar?.pid != app.processIdentifier || lastSentTouchBar?.items != snapshot.items
      if changed {
        lastSentTouchBar = (app.processIdentifier, snapshot.items)
        broadcast(.touchBar(pid: app.processIdentifier, items: snapshot.items))
      }
      snapshot.previews.forEach(broadcast.blob)
    }
  }

  private func touchBar(
    of app: NSRunningApplication, withEveryPreview: Bool, capturePreview: Bool
  ) async -> (items: [TouchBarItem], previews: [Blob]) {
    let generation = self.generation
    guard isCurrent(generation) else { return ([], []) }
    let items = await readTouchBar(of: app)
    guard isCurrent(generation) else { return ([], []) }
    let captured = capturePreview ? await touchBarReader?.selectedTabPreview(of: app.processIdentifier, in: items) : nil
    guard isCurrent(generation) else { return ([], []) }
    let titles = items.tabScrubberTitles
    if tabPreviews.count > 100 { tabPreviews = tabPreviews.filter { titles.contains($0.key) } }
    if let captured { tabPreviews[captured.title] = captured.jpeg }
    let previews = withEveryPreview
      ? titles.compactMap { title in tabPreviews[title].map { (title, $0) } }
      : [captured].compactMap { $0 }
    return (items, previews.map { Blob.touchBarPreview(title: $0.0, jpeg: $0.1) })
  }

  private func readTouchBar(of app: NSRunningApplication) async -> [TouchBarItem] {
    guard let touchBarReader else { return [] }
    do throws(TouchBarReadError) {
      return try await touchBarReader.items(of: app.processIdentifier)
    } catch {
      log.error("Touch Bar of \(app.localizedName ?? "?", privacy: .public) unreadable: \(String(describing: error), privacy: .public)")
      return []
    }
  }

  private func menuBar(of app: NSRunningApplication) async throws(MenuBarError) -> MenuBar {
    MenuBar(
      pid: app.processIdentifier,
      appName: app.localizedName,
      titles: try await menuReader.titles(of: app.processIdentifier)
    )
  }

  /// Sends the operating phone the text input focus moved into once focus settles, or nil when it left one.
  func followFocus() {
    guard hasSessions() else { return }
    focusFollow?.cancel()
    focusFollow = Task {
      try? await Task.sleep(for: .milliseconds(150))
      guard !Task.isCancelled, hasSessions() else { return }
      let text = await FocusedText.current()
      guard !Task.isCancelled, hasSessions() else { return }
      let location = await text?.locate()
      guard !Task.isCancelled, hasSessions() else { return }
      focusedText = text
      focusedTextLocation = location
      tellController(.textInputFocus(state: focusedTextLocation.flatMap(state(of:))))
    }
  }

  /// Sends the operating phone where the focused input's insertion point went once it settles after a keystroke or a click.
  private func followCaret() {
    caretFollow?.cancel()
    caretFollow = Task {
      try? await Task.sleep(for: .milliseconds(30))
      guard !Task.isCancelled, hasSessions(), let location = await focusedText?.locate(),
            !Task.isCancelled, hasSessions() else { return }
      guard location != focusedTextLocation else { return }
      focusedTextLocation = location
      guard let state = state(of: location) else { return }
      tellController(.textInputMoved(state: state))
    }
  }

  private func state(of location: FocusedText.Location) -> TextInputState? {
    guard let bounds = stageArea(), bounds.contains(CGPoint(x: location.frame.midX, y: location.frame.midY))
    else { return nil }
    let fraction = { (rect: CGRect) in
      CGRect(
        x: (rect.minX - bounds.minX) / bounds.width, y: (rect.minY - bounds.minY) / bounds.height,
        width: rect.width / bounds.width, height: rect.height / bounds.height
      )
    }
    return TextInputState(frame: fraction(location.frame), caret: location.caret.map(fraction))
  }
}

extension [TouchBarItem] {
  fileprivate var tabScrubberTitles: Set<String> {
    reduce(into: []) { titles, item in
      guard case .scrubber(_, let buttons) = item, buttons.allSatisfy({ $0.color == nil }) else { return }
      for title in buttons.compactMap(\.title) { titles.insert(title) }
    }
  }
}
