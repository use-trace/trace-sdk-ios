import Foundation
#if canImport(UIKit)
import UIKit
import ObjectiveC
#endif

/// A view controller's class name as a screen name: the module and any generic arguments dropped, `ViewController`
/// or `Controller` stripped from the end, the rest split into words (`OrderConfirmedViewController` is
/// `Order confirmed`). Only the name of the class: nothing on the screen is read.
enum ScreenName {

    /// Nil for a class that is not the app's own screen: one from `UIKit` or `SwiftUI`, or no name at all.
    static func tidy(_ className: String) -> String? {
        var name = Substring(className)
        if let generic = name.firstIndex(of: "<") { name = name[..<generic] }
        let path = name.split(separator: ".", omittingEmptySubsequences: false)
        if let module = path.first, path.count > 1, ["UIKit", "SwiftUI"].contains(module) { return nil }
        name = path.last ?? name
        // A class that is only `ViewController`, as Xcode's template names one, keeps its name.
        for suffix in ["ViewController", "Controller"] where name != "ViewController" && name.hasSuffix(suffix) && name.count > suffix.count {
            name = name.dropLast(suffix.count)
            break
        }
        let words = words(in: String(name))
        guard let first = words.first else { return nil }
        let rest = words.dropFirst().map { isAcronym($0) ? $0 : $0.lowercased() }
        return ([isAcronym(first) ? first : first.prefix(1).uppercased() + first.dropFirst().lowercased()] + rest)
            .joined(separator: " ")
    }

    private static func isAcronym(_ word: String) -> Bool {
        word.count > 1 && word.allSatisfy { $0.isUppercase }
    }

    // A word starts at a capital after a lower case letter or digit, and at the last capital of a run before a
    // lower case letter (`URLPreview` is `URL`, `Preview`). An underscore ends a word.
    private static func words(in name: String) -> [String] {
        var words: [String] = []
        var current = ""
        let characters = Array(name)
        for (index, character) in characters.enumerated() {
            if character == "_" || character == " " {
                if !current.isEmpty { words.append(current) }
                current = ""
                continue
            }
            if character.isUppercase, let previous = characters[..<index].last, previous != "_", previous != " " {
                let startsAfterLower = previous.isLowercase || previous.isNumber
                let endsRun = previous.isUppercase && index + 1 < characters.count && characters[index + 1].isLowercase
                if (startsAfterLower || endsRun) && !current.isEmpty {
                    words.append(current)
                    current = ""
                }
            }
            current.append(character)
        }
        if !current.isEmpty { words.append(current) }
        return words
    }
}

#if canImport(UIKit)
extension ScreenName {

    /// The name for a controller that has appeared, or nil when it is not a screen: a navigation, tab or page
    /// container, or any class from UIKit itself (or the rest of the system's frameworks, such as SwiftUI's hosting
    /// controller, which a SwiftUI app names with ``Trace/screen(_:)``).
    @MainActor static func forController(_ controller: UIViewController) -> String? {
        if controller is UINavigationController || controller is UITabBarController || controller is UIPageViewController {
            return nil
        }
        let bundle = Bundle(for: type(of: controller))
        if bundle == Bundle(for: UIViewController.self) || bundle.bundlePath.contains("/System/Library/") { return nil }
        return tidy(String(describing: type(of: controller)))
    }
}

/// The one swizzle: `UIViewController.viewDidAppear(_:)`, exchanged once for a method that reports the controller and
/// then calls the original. Installing is not storing anything and sends nothing; what is reported waits for consent
/// in ``ConsentGate`` like every event. Never installed when ``TraceConfig/automaticScreens`` is off.
enum ScreenHook {

    /// Exchanges the two methods the first time it is called and does nothing after: a second exchange would put the
    /// original back and record nothing. A static initialiser runs once, whichever thread gets there first.
    static func install() { _ = swizzled }

    private static let swizzled: Void = {
        guard let original = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.viewDidAppear(_:))),
              let replacement = class_getInstanceMethod(UIViewController.self, #selector(UIViewController.trace_viewDidAppear(_:)))
        else { return }
        method_exchangeImplementations(original, replacement)
    }()
}

extension UIViewController {

    // After the exchange this is `viewDidAppear(_:)`, and the call below is the original.
    @objc fileprivate func trace_viewDidAppear(_ animated: Bool) {
        trace_viewDidAppear(animated)
        if let name = ScreenName.forController(self) { Trace.automaticScreen(name) }
    }
}
#endif
