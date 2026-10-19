import Foundation
import Testing
@testable import TraceSDK

/// App opens and screen views (0.4.0), the parts that run anywhere: the opening link, the 30 minute rule, the screen
/// name and the client's handling of both. The UIKit hook itself is in `TraceEndToEndTests`, which runs on a simulator.
struct OpensAndScreensTests {

    let directory = temporaryDirectory()
    let capture = LogCapture()

    // MARK: The opening link

    @Test func theLinkKeepsItsSchemeHostAndPathAndOnlyTheCampaignParametersAndSendsTheReferenceApart() {
        let link = OpenLink(URL(string: "https://shop.example.test/sale?utm_source=news&gclid=g1&tref=ref_placeholder_1&x=1#top")!)!
        #expect(link.urlFull == "https://shop.example.test/sale?utm_source=news&gclid=g1")
        #expect(link.journeyRef == "ref_placeholder_1")
    }

    // A link into an app can carry anything: a reset token, an email address, an order number. None of it leaves.
    @Test func aLinkWithAResetTokenAndAnEmailSendsNeither() {
        let link = OpenLink(URL(string: "https://user:secret@shop.example.test:8443/reset/abc?token=tok_placeholder_1&email=ann%40example.test&utm_source=news&order=1234567#frag")!)!
        #expect(link.urlFull == "https://shop.example.test:8443/reset/abc?utm_source=news")
        for leaked in ["tok_placeholder_1", "ann", "secret", "user", "1234567", "frag"] {
            #expect(!link.urlFull.contains(leaked), "\(leaked) must not be in url_full")
        }
    }

    @Test func aLinkNeverCarriesItsUserNameOrPassword() {
        let link = OpenLink(URL(string: "https://user:pw@example.com/path?gclid=x")!)!
        #expect(link.urlFull == "https://example.com/path?gclid=x")
    }

    // A link that cannot be read is an open without a link: there is no guessing where a user name ends.
    @Test func aLinkThatCannotBeReadAsComponentsIsNoLink() {
        #expect(OpenLink(nil as URLComponents?) == nil)
    }

    // Whatever this Foundation makes of these strings (some versions refuse them, some read them leniently), a user
    // name, a password or a token never reaches the wire, and a link it cannot read sends an open with no link fields.
    @Test(arguments: ["https://user:pw/x@example.com/path", "not a url", "https://[::1/x?gclid=g", "https://exa mple.com/?token=t"])
    func anUnparseableLinkSendsAnOpenWithNoLinkFieldsOrNothingThatLeaks(link: String) async {
        let sender = RecordingSender()
        let client = client(sender)
        client.setConsent(analytics: true, marketing: false)
        if let url = URL(string: link) { client.handleOpen(url) } else { client.handleOpen(URL(string: "https://x.test/")!) }
        await client.idle()
        let open = opens(sender).first
        #expect(open != nil)
        for field in [open?.urlFull, open?.journeyRef].compactMap({ $0 }) {
            #expect(!field.contains("pw") && !field.contains("@") && !field.contains("token"), "sent: \(field)")
        }
        if let parsed = OpenLink(URLComponents(string: link)) {
            #expect(!parsed.urlFull.contains("pw") && !parsed.urlFull.contains("@") && !parsed.urlFull.contains("token"))
        }
    }

    @Test func aLinkWithNoCampaignParameterKeepsNoQuery() {
        let link = OpenLink(URL(string: "myapp://item/42?email=ann@example.test&id=1234567")!)!
        #expect(link.urlFull == "myapp://item/42")
    }

    @Test func theClickIdsAndTheCampaignParametersStayInTheLinkAndNothingElseDoes() {
        let kept = ["utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
                    "gclid", "gbraid", "wbraid", "fbclid", "msclkid", "ttclid", "li_fat_id"]
        let query = (kept + ["token", "email", "tref"]).map { "\($0)=\($0)_placeholder" }.joined(separator: "&")
        let link = OpenLink(URL(string: "https://shop.example.test/?\(query)")!)!
        #expect(link.urlFull == "https://shop.example.test/?" + kept.map { "\($0)=\($0)_placeholder" }.joined(separator: "&"))
    }

    @Test func theFiveCampaignFieldsAreParsedOutOfTheQuery() {
        let link = OpenLink(URL(string: "myapp://offer/1?utm_source=google&utm_medium=cpc&utm_campaign=spring%20sale&utm_term=red+shoes&utm_content=ad_2")!)!
        #expect(link.utmSource == "google")
        #expect(link.utmMedium == "cpc")
        #expect(link.utmCampaign == "spring sale")
        #expect(link.utmTerm == "red shoes", "a plus is a space in a query, as the web reads it")
        #expect(link.utmContent == "ad_2")
        #expect(link.urlFull.hasPrefix("myapp://offer/1?"))
    }

    @Test func aLinkWithNothingToSayLeavesEveryCampaignFieldEmpty() {
        let link = OpenLink(URL(string: "https://shop.example.test/sale?utm_source=&other=1")!)!
        #expect(link.urlFull == "https://shop.example.test/sale?utm_source=")
        #expect(link.utmSource == nil)
        #expect(link.utmMedium == nil && link.utmCampaign == nil && link.utmTerm == nil && link.utmContent == nil)
        #expect(link.journeyRef == nil)
    }

    @Test func aLinkThatOnlyCarriesTheReferenceLosesItsQuestionMark() {
        let link = OpenLink(URL(string: "https://shop.example.test/sale?tref=ref_placeholder_1#frag")!)!
        #expect(link.urlFull == "https://shop.example.test/sale")
        #expect(link.journeyRef == "ref_placeholder_1")
    }

    @Test func theReferenceIsReadWhateverItsCaseAndIsNeverInTheLink() {
        let link = OpenLink(URL(string: "https://shop.example.test/?TREF=ref_placeholder_1&gclid=g&tref=ref_placeholder_2")!)!
        #expect(link.urlFull == "https://shop.example.test/?gclid=g")
        #expect(link.journeyRef == "ref_placeholder_1")
    }

    // MARK: The 30 minute rule

    @Test func aReturnAfterThirtyMinutesIsANewOpenAndAnEarlierOneIsNot() {
        let start = ContinuousClock.now
        var gap = ForegroundGap()
        gap.left(at: start)
        #expect(gap.returned(at: start.advanced(by: .seconds(1799))) == false)
        gap.left(at: start)
        #expect(gap.returned(at: start.advanced(by: .seconds(1800))) == true)
    }

    @Test func aReturnWithNoRecordedDepartureIsNotAnOpenAndOneDepartureCountsOnce() {
        let start = ContinuousClock.now
        var gap = ForegroundGap()
        #expect(gap.returned(at: start) == false)
        gap.left(at: start)
        #expect(gap.returned(at: start.advanced(by: .seconds(4000))) == true)
        #expect(gap.returned(at: start.advanced(by: .seconds(8000))) == false, "the departure was used up by the first return")
    }

    // MARK: Screen names

    @Test(arguments: [
        ("OrderConfirmedViewController", "Order confirmed"),
        ("CheckoutController", "Checkout"),
        ("HomeViewController", "Home"),
        ("URLPreviewViewController", "URL preview"),
        ("ProfileV2ViewController", "Profile v2"),
        ("MyApp.Settings.AccountViewController", "Account"),
        ("GalleryViewController<Photo>", "Gallery"),
        ("order_confirmed_ViewController", "Order confirmed"),
        ("Welcome", "Welcome"),
        ("ViewController", "View controller"),
    ])
    func aClassNameBecomesWordsWithoutItsControllerSuffix(className: String, name: String) {
        #expect(ScreenName.tidy(className) == name)
    }

    @Test func aClassFromAppleIsNotAScreen() {
        #expect(ScreenName.tidy("SwiftUI.UIHostingController<MyApp.ContentView>") == nil)
        #expect(ScreenName.tidy("UIKit.UIAlertController") == nil)
        #expect(ScreenName.tidy("") == nil)
    }

    // MARK: The client

    private func client(_ sender: RecordingSender, automaticScreens: Bool = true) -> TraceClient {
        TraceClient(directory: directory, sender: sender, registrar: FakeRegistrar(), log: capture.log,
                    automaticScreens: automaticScreens)
    }

    private func screens(_ sender: RecordingSender) -> [String?] {
        sender.events.filter { $0.type == .screenView }.map(\.screenName)
    }

    private func opens(_ sender: RecordingSender) -> [Event] {
        sender.events.filter { $0.type == .appOpen }
    }

    @Test func theSameScreenTwiceInARowIsSentOnceAndAnotherThenTheFirstAgainIsSentAgain() async {
        let sender = RecordingSender()
        let client = client(sender)
        client.setConsent(analytics: true, marketing: false)
        for name in ["Home", "Home", "Detail", "Home"] { client.automaticScreen(name) }
        client.screen("Home")
        await client.idle()

        #expect(screens(sender) == ["Home", "Detail", "Home"])
    }

    @Test func aManualScreenRenamesTheCurrentOneSoTheAutomaticNameDoesNotSendItAgain() async {
        let sender = RecordingSender()
        let client = client(sender)
        client.setConsent(analytics: true, marketing: false)
        client.automaticScreen("Checkout")
        client.screen("Checkout payment")
        client.automaticScreen("Checkout payment")
        client.automaticScreen("Checkout")
        await client.idle()

        #expect(screens(sender) == ["Checkout", "Checkout payment", "Checkout"])
    }

    @Test func withAutomaticScreensOffOnlyTheManualCallSends() async {
        let sender = RecordingSender()
        let client = client(sender, automaticScreens: false)
        client.setConsent(analytics: true, marketing: false)
        client.automaticScreen("Home")
        client.screen("Checkout")
        await client.idle()

        #expect(screens(sender) == ["Checkout"])
    }

    @Test func aBlankScreenNameSendsNothing() async {
        let sender = RecordingSender()
        let client = client(sender)
        client.setConsent(analytics: true, marketing: false)
        client.screen("  \n")
        await client.idle()

        #expect(screens(sender).isEmpty)
    }

    // The server drops a name with an "@" or a run of six digits, and the log says so without printing the name.
    @Test func aManualNameTheServerWouldDropIsReportedWithoutBeingPrinted() async {
        let client = client(RecordingSender())
        client.screen("Profile ann@example.test")
        client.screen("Order 1234567")
        await client.idle()

        #expect(capture.lines.filter { $0.contains("will drop") }.count == 2)
        #expect(capture.lines.allSatisfy { !$0.contains("ann@example") && !$0.contains("1234567") })
    }

    @Test func aScreenIsHeldUntilTheAnswerAndSentInOrderAfterTheFirstOpen() async throws {
        let sender = RecordingSender()
        let client = client(sender)
        client.launch()
        client.automaticScreen("Home")
        await client.idle()
        #expect(sender.calls.isEmpty, "nothing is sent before an answer")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)

        client.setConsent(analytics: true, marketing: false)
        await client.idle()

        #expect(sender.calls == ["consent analytics=true marketing=false", "event FIRST_OPEN", "event APP_OPEN", "event SCREEN_VIEW"])
        #expect(sender.events.allSatisfy { $0.consentStatus == .granted })
    }

    // Seen before an answer, held, then refused: nothing was sent, so the same screen after a later yes is not a repeat.
    @Test func aScreenHeldAndThenRefusedDoesNotHideTheSameScreenAfterAGrant() async {
        let sender = RecordingSender()
        let client = client(sender)
        client.automaticScreen("Home")
        client.setConsent(analytics: false, marketing: false)
        client.setConsent(analytics: true, marketing: false)
        client.automaticScreen("Home")
        await client.idle()

        #expect(screens(sender) == ["Home"])
    }

    @Test func aScreenSeenWhileRefusedDoesNotHideTheSameScreenAfterAGrant() async {
        let sender = RecordingSender()
        let client = client(sender)
        client.setConsent(analytics: false, marketing: false)
        client.automaticScreen("Home")
        client.setConsent(analytics: true, marketing: false)
        client.automaticScreen("Home")
        await client.idle()

        #expect(screens(sender) == ["Home"])
    }

    @Test func aRefusalSendsNoOpenAndNoScreen() async {
        let sender = RecordingSender()
        let client = client(sender)
        client.launch()
        client.automaticScreen("Home")
        client.handleOpen(URL(string: "https://shop.example.test/?utm_source=x")!)
        client.setConsent(analytics: false, marketing: false)
        await client.idle()

        #expect(sender.events.isEmpty)
    }

    @Test func everyLaunchSendsAnOpenAndOnlyTheFirstSendsAFirstOpen() async {
        let first = RecordingSender()
        let one = client(first)
        one.launch()
        one.setConsent(analytics: true, marketing: false)
        await one.idle()
        let second = RecordingSender()
        let two = client(second)
        two.launch()
        two.setConsent(analytics: true, marketing: false)
        await two.idle()

        #expect(first.calls == ["consent analytics=true marketing=false", "event FIRST_OPEN", "event APP_OPEN"])
        #expect(second.calls == ["consent analytics=true marketing=false", "event APP_OPEN"])
        #expect(opens(first).first?.urlFull == nil, "an open with no link carries no campaign")
    }

    @Test func aLinkOpensTheAppAsAnOpenCarryingItsCampaign() async throws {
        let sender = RecordingSender()
        let client = client(sender)
        client.setConsent(analytics: true, marketing: false)
        client.handleOpen(URL(string: "https://shop.example.test/sale?utm_source=news&utm_medium=email&tref=ref_placeholder_1#x")!)
        await client.idle()

        let open = try #require(opens(sender).first)
        #expect(opens(sender).count == 1)
        #expect(open.urlFull == "https://shop.example.test/sale?utm_source=news&utm_medium=email")
        #expect(open.utmSource == "news" && open.utmMedium == "email")
        #expect(open.journeyRef == "ref_placeholder_1")
        #expect(open.consentStatus == .granted)
    }

    // An app handed a link at launch calls handleOpen a moment after initialise. That is one open, with the link, not a
    // Direct open and then a campaign open a moment apart.
    @Test func aLinkHandedOverWhileTheLaunchOpenIsStillWaitingIsTheLaunchOpen() async throws {
        let sender = RecordingSender(gatedDelay: .milliseconds(300))
        let client = client(sender)
        client.launch()
        client.handleOpen(URL(string: "https://shop.example.test/?utm_campaign=spring")!)
        client.setConsent(analytics: true, marketing: false)
        await client.idle()

        #expect(opens(sender).count == 1)
        #expect(opens(sender).first?.utmCampaign == "spring")
    }

    @Test func aLinkAfterTheLaunchOpenWasRecordedIsAnOpenOfItsOwn() async {
        let sender = RecordingSender()
        let client = client(sender)
        client.launch()
        client.setConsent(analytics: true, marketing: false)
        await client.idle()
        client.handleOpen(URL(string: "https://shop.example.test/?utm_campaign=spring")!)
        await client.idle()

        #expect(opens(sender).map(\.utmCampaign) == [nil, "spring"])
    }

    @Test func aReturnAfterThirtyMinutesSendsAnOpenWithNoCampaignAndASoonerOneSendsNone() async {
        let sender = RecordingSender()
        let client = client(sender)
        client.setConsent(analytics: true, marketing: false)
        let start = ContinuousClock.now
        client.appBackgrounded(at: start)
        client.appForegrounded(at: start.advanced(by: .seconds(600)))
        await client.idle()
        #expect(opens(sender).isEmpty)

        client.appBackgrounded(at: start.advanced(by: .seconds(700)))
        client.appForegrounded(at: start.advanced(by: .seconds(700 + 1800)))
        await client.idle()
        #expect(opens(sender).count == 1)
        #expect(opens(sender).first?.urlFull == nil)
    }

    @Test func aLinkHandedOverOnAReturnAfterThirtyMinutesIsThatReturnsOpen() async {
        // The consent call is held open so that the return's work is still queued when the link arrives.
        let sender = RecordingSender(consentDelay: .milliseconds(300))
        let client = client(sender)
        client.setConsent(analytics: true, marketing: false)
        let start = ContinuousClock.now
        client.appBackgrounded(at: start)
        client.appForegrounded(at: start.advanced(by: .seconds(2000)))
        client.handleOpen(URL(string: "https://shop.example.test/?utm_campaign=spring")!)
        await client.idle()

        #expect(opens(sender).count == 1)
        #expect(opens(sender).first?.utmCampaign == "spring")
    }
}
