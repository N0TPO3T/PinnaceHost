import AppKit

/// Tells its owner what changes in the frontmost app, as Accessibility reports it. Nothing is polled.
@MainActor
public final class FocusWatcher {
  public enum Event {
    /// The focused window may have changed: an app came forward, or a window of the frontmost app opened or took focus.
    case window
    /// A title changed, as a browser's window does when another tab is shown.
    case title
    /// Focus moved, or is somewhere new because its app came forward. Apps report passing states on the way, such as
    /// Safari focusing its window right after its address field, so where it ended up is for the owner to ask.
    case focus
    /// The text or the selection of `element` changed.
    case text(AXUIElement)
    /// In-app UI structure, selection, or popovers changed, which often updates the Touch Bar.
    case uiChanged
  }

  private let onEvent: @MainActor (Event) -> Void
  private(set) var observer: AXObserver?
  private let createObserver: @MainActor (pid_t, AXObserverCallback, WatcherContext) async -> AXObserver?
  private var isStopped = false
  /// Making the observer of the app now in front, which waits for that app, until another app comes forward.
  private(set) var registration: Task<Void, Never>?
  private var notifications: [Task<Void, Never>] = []

  public convenience init(onEvent: @escaping @MainActor (Event) -> Void) {
    self.init(watchWorkspace: true, pid: TargetApp.frontmost?.processIdentifier, onEvent: onEvent) { pid, callback, context in
      nonisolated(unsafe) let callback = callback
      return await makeObserver(of: pid, callback: callback, context: context)
    }
  }

  init(
    watchWorkspace: Bool, pid: pid_t?, onEvent: @escaping @MainActor (Event) -> Void,
    createObserver: @escaping @MainActor (pid_t, AXObserverCallback, WatcherContext) async -> AXObserver?
  ) {
    self.onEvent = onEvent
    self.createObserver = createObserver
    if watchWorkspace {
      // An app comes forward before it has finished launching, when Accessibility can't observe it yet and its first
      // window may not be open. Its finished launch counts as coming forward again.
      notifications = [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification].map { name in
        Task { [weak self] in
          for await _ in NSWorkspace.shared.notificationCenter.notifications(named: name) {
            guard let self, !isStopped, !Task.isCancelled else { return }
            watch(TargetApp.frontmost?.processIdentifier)
            if !isStopped { onEvent(.window) }
          }
        }
      }
    }
    watch(pid)
  }

  isolated deinit {
    stop()
  }

  public func stop() {
    guard !isStopped else { return }
    isStopped = true
    notifications.forEach { $0.cancel() }
    notifications.removeAll()
    stopObserving()
  }

  /// Follows `processIdentifier`, the app now in front, instead of the one before. Registering with it waits for the app,
  /// so that runs off the main actor, and the observer joins the main run loop, where its callbacks come, once it is made.
  private func watch(_ processIdentifier: pid_t?) {
    guard !isStopped else { return }
    stopObserving()
    guard let processIdentifier else { return }
    // Focus moving within the app is reported from now on, but where it already is when the app comes forward is not.
    onEvent(.focus)
    guard !isStopped else { return }
    // A C function pointer that captures nothing, which the main run loop calls, where `assumeIsolated` checks it is.
    nonisolated(unsafe) let callback: AXObserverCallback = { _, element, notification, context in
      guard let context else { return }
      MainActor.assumeIsolated {
        let watcher = Unmanaged<FocusWatcher>.fromOpaque(context).takeUnretainedValue()
        guard !watcher.isStopped else { return }
        switch notification as String {
        case kAXTitleChangedNotification:
          watcher.onEvent(.title)
        case kAXFocusedUIElementChangedNotification:
          watcher.onEvent(.focus)
        case kAXValueChangedNotification, kAXSelectedTextChangedNotification:
          watcher.onEvent(.text(element))
        case kAXLayoutChangedNotification, kAXSelectedChildrenChangedNotification, kAXUIElementDestroyedNotification:
          watcher.onEvent(.uiChanged)
        default:
          watcher.onEvent(.window)
        }
      }
    }
    let context = WatcherContext(watcher: self)
    registration = Task { [weak self, createObserver] in
      guard !Task.isCancelled,
            let created = await createObserver(processIdentifier, callback, context),
            let self, !isStopped, !Task.isCancelled
      else { return }
      observer = created
      CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
    }
  }

  private func stopObserving() {
    registration?.cancel()
    registration = nil
    guard let observer else { return }
    CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    self.observer = nil
  }
}

/// The watcher's address is used only by observers attached to the main run loop while it is alive.
struct WatcherContext: @unchecked Sendable {
  let pointer: UnsafeMutableRawPointer

  init(watcher: FocusWatcher) {
    pointer = Unmanaged.passUnretained(watcher).toOpaque()
  }
}

/// Creates `processIdentifier`'s observer and registers the notifications FocusWatcher reports, each call waiting for the app.
@concurrent
func makeObserver(
  of processIdentifier: pid_t, callback: AXObserverCallback, context: WatcherContext,
  detectChromium: @Sendable (pid_t) async -> Bool = { NSRunningApplication(processIdentifier: $0)?.isChromium == true },
  enableEnhanced: @Sendable (AXUIElement) -> Void = { $0.set("AXEnhancedUserInterface", kCFBooleanTrue) }
) async -> AXObserver? {
  guard !Task.isCancelled else { return nil }
  var created: AXObserver?
  guard AXObserverCreate(processIdentifier, callback, &created) == .success, let created else { return nil }
  guard !Task.isCancelled else { return nil }
  let app = AXUIElementCreateApplication(processIdentifier)
  // A Chromium app builds only as much of its Accessibility tree as clients have lately asked for; ChatGPT, while only
  // the phone operated it, reported no focus moving and nothing focused. Asked as a screen reader asks, it keeps the whole
  // tree, text inputs included, until it quits, and answers with an error even as it complies. Other apps aren't asked:
  // the attribute can change how they animate window moves, which the host makes.
  let isChromium = await detectChromium(processIdentifier)
  guard !Task.isCancelled else { return nil }
  if isChromium {
    enableEnhanced(app)
  }
  // A cold-launched app's first window may arrive already focused, so its creation counts too.
  [
    kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification, kAXTitleChangedNotification,
    kAXFocusedUIElementChangedNotification, kAXValueChangedNotification, kAXSelectedTextChangedNotification,
    kAXLayoutChangedNotification, kAXSelectedChildrenChangedNotification, kAXUIElementDestroyedNotification,
  ].forEach {
    if !Task.isCancelled { AXObserverAddNotification(created, app, $0 as CFString, context.pointer) }
  }
  return created
}

extension NSRunningApplication {
  /// Whether the app runs on Chromium, as Chrome, Electron apps and ChatGPT do: each ships a renderer helper app, in its
  /// Frameworks folder or in the Helpers of a framework there.
  fileprivate var isChromium: Bool {
    guard let frameworks = bundleURL?.appending(path: "Contents/Frameworks") else { return false }
    let names = { (folder: URL) in
      (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
    }
    let isRenderer = { (name: String) in name.hasSuffix(" (Renderer).app") }
    let entries = names(frameworks)
    return entries.contains(where: isRenderer)
      || entries.filter { $0.hasSuffix(".framework") }.contains {
        names(frameworks.appending(path: "\($0)/Helpers")).contains(where: isRenderer)
      }
  }
}
