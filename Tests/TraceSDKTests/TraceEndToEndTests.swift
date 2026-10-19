import Foundation
import Testing
@testable import TraceSDK
#if canImport(UIKit)
import UIKit
#endif
#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
#endif

/// The real ``Trace``, through its public calls, against a stub server and a fake registrar. Serialised, because
/// ``Trace`` is one per process, and this is the only suite that touches it.
@Suite(.serialized)
struct TraceEndToEndTests {

    let directory = temporaryDirectory()
    let capture = LogCapture()

    // The order is the assertion. The consent call carries the install id and goes first, or the server replays the
    // held first open under a key it minted itself; every event is GRANTED, or the server quarantines it.
    @Test func aLaunchHeldUntilAGrantSendsConsentThenTheFirstOpenThenTheOpenThenTheConversionAndNothingElse() async throws {
        let server = StubServer { path, _ in .status(path == "/v1/consent" ? 201 : 202) }
        let registrar = FakeRegistrar()

        Trace.initialise(TraceConfig(apiKey: "tk_placeholder", apiURL: server.url.absoluteString),
                         directory: directory, session: server.session, registrar: registrar, log: capture.log, grace: nil)
        Trace.conversion("purchase", value: 29.99, metadata: ["plan": "plus"])
        Trace.setConsent(analytics: true, marketing: false)
        await Trace.idleForTest()
        let id = try #require(Trace.installId)
        await Trace.resetForTest()

        let requests = server.requests
        #expect(requests.map(\.path) == ["/v1/snippet-config", "/v1/consent", "/v1/event", "/v1/event", "/v1/event"])
        let config = try #require(requests.first)
        #expect(config.request.httpMethod == "GET")
        #expect(config.request.url?.query == "key=tk_placeholder")
        let consent = requests[1]
        #expect(consent.json["anon_user_key"] as? String == id)
        #expect(consent.json["consent_analytics"] as? Bool == true)
        let events = requests.dropFirst(2).map(\.json)
        #expect(events.map { $0["event_type"] as? String } == ["FIRST_OPEN", "APP_OPEN", "PURCHASE"])
        #expect(events.map { $0["consent_status"] as? String } == ["GRANTED", "GRANTED", "GRANTED"])
        #expect(events.allSatisfy { $0["anon_user_key"] as? String == id })
        #expect(events.last?["value"] as? Double == 29.99)
        #expect(requests.dropFirst().allSatisfy { $0.header("x-trace-api-key") == "tk_placeholder" })

        // The stub has no site rule to give, which reads as gated, so Apple heard nothing until the grant. Registered
        // then, exactly once; the second update is the purchase made before it, 29.99 in band 32, coarse high.
        #expect(registrar.updates == ["0 low", "32 high"])
    }

    @Test func callsBeforeInitialiseDoNothingAndDoNotThrow() async {
        await Trace.resetForTest()

        Trace.conversion("purchase", value: 1, metadata: [:])
        Trace.setConsent(analytics: true, marketing: true)
        Trace.setConversionValue(fine: 1, coarse: .low)

        #expect(Trace.installId == nil)
    }

    @Test func aBlankApiKeyStartsNothing() async {
        await Trace.resetForTest()
        let server = StubServer()

        Trace.initialise(TraceConfig(apiKey: " "), directory: directory, session: server.session,
                         registrar: FakeRegistrar(), log: capture.log, grace: nil)
        Trace.setConsent(analytics: true, marketing: false)
        await Trace.resetForTest()

        #expect(server.requests.isEmpty)
        #expect(capture.lines.contains { $0.contains("blank api key") })
    }

    // The real launch and link, through the public calls: one open for the launch, carrying the link it was handed,
    // sent under the grant and after the first open, with the campaign the server reads.
    @Test func aLaunchHandedALinkSendsOneOpenWithTheCampaignAfterTheFirstOpen() async throws {
        let server = StubServer { path, _ in .status(path == "/v1/consent" ? 201 : 202) }
        Trace.initialise(TraceConfig(apiKey: "tk_placeholder", apiURL: server.url.absoluteString, automaticScreens: false),
                         directory: directory, session: server.session, registrar: FakeRegistrar(), log: capture.log, grace: nil)
        Trace.handleOpen(URL(string: "https://shop.example.test/sale?utm_source=news&gclid=g1&tref=ref_placeholder_1&token=tok_placeholder_1#x")!)
        Trace.screen("Home")
        Trace.setConsent(analytics: true, marketing: false)
        await Trace.idleForTest()
        let id = try #require(Trace.installId)
        await Trace.resetForTest()

        let events = server.requests.filter { $0.path == "/v1/event" }.map(\.json)
        #expect(events.map { $0["event_type"] as? String } == ["FIRST_OPEN", "APP_OPEN", "SCREEN_VIEW"])
        let open = events[1]
        #expect(open["url_full"] as? String == "https://shop.example.test/sale?utm_source=news&gclid=g1")
        #expect(open["utm_source"] as? String == "news")
        #expect(open["journey_ref"] as? String == "ref_placeholder_1")
        #expect(open["source_type"] as? String == "app")
        #expect(open["anon_user_key"] as? String == id)
        #expect(events[2]["screen_name"] as? String == "Home")
    }

    #if canImport(UIKit)
    // UIKit swizzling cannot run under `swift test` on the Mac, so these run on a simulator (CI's "test ios").

    @MainActor private func appear(_ controller: UIViewController) {
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
    }

    private func screenNames(_ server: StubServer) -> [String?] {
        server.requests.filter { $0.path == "/v1/event" && $0.json["event_type"] as? String == "SCREEN_VIEW" }
            .map { $0.json["screen_name"] as? String }
    }

    private func start(_ server: StubServer, automaticScreens: Bool = true) {
        Trace.initialise(TraceConfig(apiKey: "tk_placeholder", apiURL: server.url.absoluteString,
                                     automaticScreens: automaticScreens),
                         directory: directory, session: server.session, registrar: FakeRegistrar(), log: capture.log, grace: nil)
        Trace.setConsent(analytics: true, marketing: false)
    }

    @Test @MainActor func aControllerAppearingIsAScreenNamedFromItsClassAndItsOwnViewDidAppearStillRuns() async {
        await Trace.resetForTest()
        let server = StubServer { path, _ in .status(path == "/v1/consent" ? 201 : 202) }
        start(server)
        let controller = OrderConfirmedViewController()
        appear(controller)
        appear(controller)
        await Trace.idleForTest()
        await Trace.resetForTest()

        #expect(controller.didAppearCalls == 2, "the swizzle must call the original")
        #expect(screenNames(server) == ["Order confirmed"], "the same screen twice in a row is sent once")
    }

    @Test @MainActor func containerControllersAndAppleClassesAreNotScreens() async {
        await Trace.resetForTest()
        let server = StubServer { path, _ in .status(path == "/v1/consent" ? 201 : 202) }
        start(server)
        appear(UINavigationController(rootViewController: UIViewController()))
        appear(UITabBarController())
        appear(UIPageViewController())
        appear(MyTabBarController())
        appear(UIAlertController(title: "Title", message: nil, preferredStyle: .alert))
        appear(UIHostingController(rootView: Text("Cart")))
        appear(CartViewController())
        await Trace.idleForTest()
        await Trace.resetForTest()

        #expect(screenNames(server) == ["Cart"])
    }

    @Test @MainActor func settingUpTheHookTwiceStillHooksOnce() async {
        await Trace.resetForTest()
        ScreenHook.install() // and `initialise` installs it again below: twice in all
        let server = StubServer { path, _ in .status(path == "/v1/consent" ? 201 : 202) }
        start(server)
        appear(CartViewController())
        await Trace.idleForTest()
        await Trace.resetForTest()

        #expect(screenNames(server) == ["Cart"], "installing twice would swap the original back in and record nothing")
    }

    @Test @MainActor func withAutomaticScreensOffAControllerAppearingSendsNothing() async {
        await Trace.resetForTest()
        let server = StubServer { path, _ in .status(path == "/v1/consent" ? 201 : 202) }
        start(server, automaticScreens: false)
        appear(CartViewController())
        await Trace.idleForTest()
        await Trace.resetForTest()

        #expect(screenNames(server).isEmpty)
    }

    @Test @MainActor func aControllerAppearingBeforeInitialiseDoesNothingAndDoesNotThrow() async {
        await Trace.resetForTest()
        ScreenHook.install()
        appear(CartViewController())
        #expect(Trace.installId == nil)
    }
    #endif
}

#if canImport(UIKit)
final class OrderConfirmedViewController: UIViewController {
    var didAppearCalls = 0
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        didAppearCalls += 1
    }
}
final class CartViewController: UIViewController {}
final class MyTabBarController: UITabBarController {}
#endif
