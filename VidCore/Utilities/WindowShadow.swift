// macOS 26 draws a light inner rim around each window as part of its shadow. It is drawn
// by the window server, so it does not appear in screenshots, and looks harsh around the
// system video layer's dark content. Clear only the inner rim, keeping the outer rim and
// the drop shadow.

import AppKit
import ObjectiveC

@MainActor
enum WindowShadow {
    private static var didInstall = false

    static func removeInnerRim() {
        guard !didInstall else { return }
        didInstall = true
        guard #available(macOS 26.0, *) else { return }

        let selector = NSSelectorFromString("shadowParameters")
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        typealias ParametersGetter = @convention(c) (AnyObject, Selector) -> NSDictionary?
        let original = unsafeBitCast(method_getImplementation(method), to: ParametersGetter.self)
        let replacement: @convention(block) (AnyObject) -> NSDictionary? = { window in
            let raw = original(window, selector)
            guard var parameters = raw as? [String: Any] else {
                return raw
            }
            for key in parameters.keys where key.contains("InnerRim") {
                if key.contains("Density") || key.contains("Radius") {
                    parameters[key] = NSNumber(value: 0.0)
                } else if key.contains("Style") {
                    parameters[key] = NSNumber(value: false)
                }
            }
            return parameters as NSDictionary
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
