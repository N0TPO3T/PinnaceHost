import AppKit
import ApplicationServices
import CoreFoundation
import Darwin
import Dispatch
import Synchronization
import Testing
@testable import PinnaceHostKit

@MainActor
@Test func touchBarSimulatorInvalidatedOnRelease() {
  let simulator = NSObject()
  let identity = ObjectIdentifier(simulator)
  let invalidations = Mutex(0)
  var reader: TouchBarReader? = TouchBarReader(simulator: simulator, invalidate: { invalidated in
    #expect(ObjectIdentifier(invalidated) == identity)
    invalidations.withLock { $0 += 1 }
  })
  #expect(reader != nil)
  #expect(invalidations.withLock { $0 } == 0)
  reader = nil
  #expect(invalidations.withLock { $0 } == 1)
}

@MainActor
@Test func invalidatingReaderWhileRootReadIsBlocked() async throws {
  let invalidations = Mutex(0)
  let childReads = Mutex(0)
  let rootReturned = Mutex(false)
  let (started, signal) = AsyncStream<Void>.makeStream()
  let release = DispatchSemaphore(value: 0)
  var reader: TouchBarReader? = TouchBarReader(simulator: NSObject(), invalidate: { _ in
    invalidations.withLock { $0 += 1 }
  }, readAttribute: { _, name in
    if name == "AXFunctionRowTopLevelElements" {
      signal.yield(())
      // Simulates an AX root read already in IPC when teardown begins.
      guard release.wait(timeout: .now() + .seconds(5)) == .success else { return (.cannotComplete, nil) }
      rootReturned.withLock { $0 = true }
      return (.success, [AXUIElementCreateApplication(getpid())] as CFArray)
    }
    childReads.withLock { $0 += 1 }
    return (.noValue, nil)
  })
  weak var weakReader = reader
  let reading = Task.detached { [reader] in
    defer { signal.finish() }
    return try reader!.items(from: AXUIElementCreateApplication(getpid()))
  }
  var rootStarted = false
  for await _ in started { rootStarted = true; break }
  #expect(rootStarted)
  reader?.invalidate()
  reader?.invalidate()
  #expect(invalidations.withLock { $0 } == 1)
  reader = nil
  release.signal()
  let items = try await reading.value
  #expect(items.isEmpty)
  #expect(childReads.withLock { $0 } == 0)
  #expect(rootReturned.withLock { $0 })
  #expect(weakReader == nil)
  #expect(invalidations.withLock { $0 } == 1)
}

@MainActor
@Test func stoppedWatcherDiscardsLateObserver() async throws {
  var events = 0
  let (started, signal) = AsyncStream<Void>.makeStream()
  var release: CheckedContinuation<Void, Never>?
  var created: AXObserver?
  var wasCancelled = false
  let watcher = FocusWatcher(watchWorkspace: false, pid: getpid(), onEvent: { _ in events += 1 }) { pid, callback, _ in
    defer { signal.finish() }
    guard !Task.isCancelled else { return nil }
    _ = AXObserverCreate(pid, callback, &created)
    await withCheckedContinuation { continuation in
      release = continuation
      signal.yield(())
    }
    wasCancelled = Task.isCancelled
    return created
  }
  let pending = try #require(watcher.registration)
  let deadline = Task {
    do { try await Task.sleep(for: .seconds(5)) } catch { return }
    signal.finish()
  }
  defer {
    deadline.cancel()
    watcher.stop()
    release?.resume()
    signal.finish()
  }
  var registrationStarted = false
  for await _ in started { registrationStarted = true; break }
  try #require(registrationStarted)
  deadline.cancel()
  watcher.stop()
  watcher.stop()
  release?.resume()
  release = nil
  await pending.value
  let observer = try #require(created)
  #expect(wasCancelled)
  #expect(watcher.registration == nil)
  #expect(watcher.observer == nil)
  #expect(!CFRunLoopContainsSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode))
  #expect(events == 1)
}

@MainActor
@Test func stoppingWatcherDuringChromiumDetection() async throws {
  let (started, signal) = AsyncStream<Void>.makeStream()
  let (resumed, resume) = AsyncStream<Void>.makeStream()
  let enhancedWrites = Mutex(0)
  var detectionStarted = false
  let watcher = FocusWatcher(watchWorkspace: false, pid: getpid(), onEvent: { _ in }) { pid, callback, context in
    defer { signal.finish() }
    nonisolated(unsafe) let callback = callback
    return await makeObserver(of: pid, callback: callback, context: context, detectChromium: { _ in
      signal.yield(())
      for await _ in resumed { break }
      return true
    }, enableEnhanced: { _ in
      enhancedWrites.withLock { $0 += 1 }
    })
  }
  let pending = try #require(watcher.registration)
  let deadline = Task {
    do { try await Task.sleep(for: .seconds(5)) } catch { return }
    signal.finish()
  }
  defer {
    deadline.cancel()
    watcher.stop()
    resume.finish()
    signal.finish()
  }
  for await _ in started { detectionStarted = true; break }
  try #require(detectionStarted)
  deadline.cancel()
  watcher.stop()
  resume.finish()
  await pending.value
  #expect(enhancedWrites.withLock { $0 } == 0)
  #expect(watcher.observer == nil)
}
