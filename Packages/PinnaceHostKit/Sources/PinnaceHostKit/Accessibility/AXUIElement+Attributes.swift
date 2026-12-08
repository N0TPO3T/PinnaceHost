import ApplicationServices
import CoreGraphics
import Darwin

/// Accessibility attributes read and written the same way everywhere in the host. Each call is a synchronous round trip
/// to the element's app, which stalls while that app is busy, so callers run them off the main actor.
extension AXUIElement {
  /// Root Accessibility element of a targetable guest app; `nil` for the host process itself, whose AX calls bypass
  /// Mach IPC and would execute inside `AppKit` on the caller's background thread.
  static func guestApplication(_ pid: pid_t, timeout: Float? = nil) -> AXUIElement? {
    guard TargetApp.allows(pid: pid) else { return nil }
    let app = AXUIElementCreateApplication(pid)
    if let timeout { AXUIElementSetMessagingTimeout(app, timeout) }
    return app
  }

  /// Whether this element belongs to a guest process rather than the host itself (local check, zero IPC).
  var isGuestElement: Bool {
    var id: pid_t = 0
    return AXUIElementGetPid(self, &id) == .success && TargetApp.allows(pid: id)
  }

  /// The attribute's value, or nil when the element has none or its app didn't answer.
  func value(_ name: String) -> CFTypeRef? {
    var raw: CFTypeRef?
    return AXUIElementCopyAttributeValue(self, name as CFString, &raw) == .success ? raw : nil
  }

  /// The attribute's value when it is another element, such as a window's close button.
  func element(_ name: String) -> AXUIElement? {
    guard let raw = value(name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
    return (raw as! AXUIElement)
  }

  /// Values of the named attributes that the element has, in one round trip; missing ones are left out.
  func values(_ names: [String]) -> [String: AnyObject] {
    var raw: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(self, names as CFArray, [], &raw) == .success,
          let values = raw as? [AnyObject]
    else { return [:] }
    // Missing attributes come back as AXValues wrapping an AXError.
    let present = zip(names, values).filter { _, value in
      CFGetTypeID(value) != AXValueGetTypeID() || AXValueGetType(value as! AXValue) != .axError
    }
    return Dictionary(present, uniquingKeysWith: { first, _ in first })
  }

  @discardableResult
  func set(_ name: String, _ value: CFTypeRef) -> AXError {
    AXUIElementSetAttributeValue(self, name as CFString, value)
  }

  /// Nil when the app didn't answer, which is not the same as refusing.
  func isSettable(_ name: String) -> Bool? {
    var settable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(self, name as CFString, &settable) == .success else { return nil }
    return settable.boolValue
  }

  var actions: [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(self, &names) == .success else { return [] }
    return names as? [String] ?? []
  }

  /// The element's frame in global points with a top-left origin, when it tells both where and how large it is.
  var frame: CGRect? {
    guard let position = value(kAXPositionAttribute), let size = value(kAXSizeAttribute) else { return nil }
    var origin = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent)
    else { return nil }
    return CGRect(origin: origin, size: extent)
  }

  /// The CGWindowID behind a window element; nil for anything else, and for windows the window server gave none.
  var windowID: CGWindowID? {
    var id = CGWindowID(0)
    return axWindowID(self, &id) == .success && id != 0 ? id : nil
  }
}
