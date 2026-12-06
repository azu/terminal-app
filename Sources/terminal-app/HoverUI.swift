import ApplicationServices
import CoreGraphics

/// Some controls expose the same alternate appearance used for pointer hover through AX.
final class HoverUI {
    private var hoverElement: AXUIElement?
    private var alternateUI: AXUIElement?

    func leave() { update(nil) }

    func move(to point: CGPoint, in app: AXUIElement, window: CGWindowID) {
        var element: AXUIElement?
        var wid: CGWindowID = 0
        if AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success,
           let element, _AXUIElementGetWindow(element, &wid) == .success, wid == window {
            update(element)
        } else { update(nil) }
    }

    private func update(_ element: AXUIElement?) {
        if let old = hoverElement, let element, CFEqual(old, element) { return }
        if let alternateUI {
            AXUIElementPerformAction(alternateUI, kAXShowDefaultUIAction as CFString)
            self.alternateUI = nil
        }
        hoverElement = element
        guard let element else { return }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element, &actions) == .success,
              let names = actions as? [String], names.contains(kAXShowAlternateUIAction),
              AXUIElementPerformAction(element, kAXShowAlternateUIAction as CFString) == .success else { return }
        alternateUI = element
    }
}
