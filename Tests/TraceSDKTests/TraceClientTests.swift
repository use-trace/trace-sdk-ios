import Foundation
import Testing
@testable import TraceSDK

/// What ``Trace`` does, through ``TraceClient``, the instance behind it, so these can run in parallel. A new client
/// over the same directory stands in for a new launch of the app.
struct TraceClientTests {

    let directory = temporaryDirectory()
    let capture = LogCapture()

    private func client(_ sender: RecordingSender, _ registrar: FakeRegistrar = FakeRegistrar()) -> TraceClient {
        TraceClient(directory: directory, sender: sender, registrar: registrar, log: capture.log)
    }

    /// A client launched, with whatever the test then does inside the grace period, then the grace period's end,
    /// run to the end.
    private func launch(_ sender: RecordingSender, _ registrar: FakeRegistrar = FakeRegistrar(),
                        then work: (TraceClient) -> Void = { _ in }) async {
        let client = client(sender, registrar)
        client.launch()
        work(client)
        client.endGrace()
        await client.idle()
    }

    @Test func theFirstOpenIsSentOnceEverAcrossLaunches() async {
        let first = RecordingSender()
        await launch(first) { $0.setConsent(analytics: true, marketing: false) }
        let second = RecordingSender()
        await launch(second) { $0.setConsent(analytics: true, marketing: false) }

        #expect(first.calls == ["consent analytics=true marketing=false", "event FIRST_OPEN"])
        #expect(second.calls == ["consent analytics=true marketing=false"])
    }

    /// A launch that sends through the real transport to `server`, granting consent.
    private func launchGranted(through server: StubServer) async {
        let transport = Transport(apiKey: "tk_placeholder", apiURL: server.url.absoluteString, session: server.session,
                                  log: capture.log, backoff: .zero)
        let client = TraceClient(directory: directory, sender: transport, registrar: FakeRegistrar(), log: capture.log)
        client.launch()
        client.setConsent(analytics: true, marketing: false)
        await client.idle()
    }

    private func firstOpens(_ server: StubServer) -> Int {
        server.requests.filter { $0.path == "/v1/event" && $0.json["event_type"] as? String == "FIRST_OPEN" }.count
    }

    // An app shipped with a wrong address (the dashboard answers a POST with a web page and a 200) reports its
    // installs once the address is fixed, instead of having marked each one sent. Nothing new is written for it: the
    // grant writes the install id as it always has, and the first open flag waits.
    @Test func aFirstOpenThatReachedAWrongAddressIsSentAgainOnceTheAddressIsFixed() async throws {
        let wrong = StubServer { _, _ in .body(200, "<!DOCTYPE html><html><body>Trace</body></html>") }
        await launchGranted(through: wrong)
        #expect(firstOpens(wrong) == 1)
        #expect(try written() == ([InstallId.fileName] + appleFlags).sorted(),
                "a first open that never reached Trace must not be marked sent, and nothing else is written for it")

        let fixed = StubServer()
        await launchGranted(through: fixed)
        #expect(firstOpens(fixed) == 1)

        let later = StubServer()
        await launchGranted(through: later)
        #expect(firstOpens(later) == 0, "once delivered, the first open is not sent again")
    }

    // A wrong or revoked api key is the same: the first open never reached Trace, so a later launch sends it again.
    @Test(arguments: [401, 403])
    func aFirstOpenRefusedForItsKeyIsSentAgainOnceTheKeyIsFixed(status: Int) async throws {
        let refusing = StubServer { _, _ in .status(status) }
        await launchGranted(through: refusing)
        #expect(firstOpens(refusing) == 1)
        #expect(try written() == ([InstallId.fileName] + appleFlags).sorted())

        let fixed = StubServer()
        await launchGranted(through: fixed)
        #expect(firstOpens(fixed) == 1)
    }

    // The rule the cases above are the exception to: a first open the transport gave up on for any other reason is
    // still marked sent, because the server may have taken it and there is no retry across launches.
    @Test func aFirstOpenThatFailedForAnyOtherReasonIsNotSentAgain() async {
        let broken = StubServer { _, _ in .status(500) }
        await launchGranted(through: broken)
        #expect(firstOpens(broken) == Transport.attempts)

        let fixed = StubServer()
        await launchGranted(through: fixed)
        #expect(firstOpens(fixed) == 0)
    }

    @Test func theFirstOpenFlagIsExcludedFromBackup() async throws {
        await launch(RecordingSender()) { $0.setConsent(analytics: true, marketing: false) }

        #expect(try isExcludedFromBackup(directory.appending(path: TraceClient.firstOpenFlag)) == true)
    }

    // The trap: before the first unlock after a reboot the id file is there and cannot be read. Nothing may be
    // minted and nothing sent, and the calls made meanwhile run on the first call after the file can be read.
    @Test func whileTheIdFileCannotBeReadNothingIsMintedNothingSentAndItAllRunsLater() async throws {
        let id = try #require(InstallId.get(in: directory))
        let file = directory.appending(path: InstallId.fileName)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let sender = RecordingSender()
        let client = client(sender)

        client.launch()
        client.conversion("signup", value: nil, metadata: [:])
        client.setConsent(analytics: true, marketing: false)
        await client.idle()

        #expect(sender.calls.isEmpty, "nothing may be sent while the install id cannot be read")
        #expect(try written() == [InstallId.fileName],
                "no new id, no first open flag, no held queue and, with the grant still waiting, no Apple file")

        // The phone is unlocked. The next call runs what waited, in the order it was called, under the first id.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try String(contentsOf: file, encoding: .utf8) == id, "no new id may be written over the first")
        client.conversion("purchase", value: 9.99, metadata: [:])
        await client.idle()

        #expect(sender.calls == [
            "consent analytics=true marketing=false",
            "event FIRST_OPEN",
            "event signup",
            "event purchase",
        ])
        #expect(sender.consentKeys == [id])
        #expect(sender.events.allSatisfy { $0.anonUserKey == id })
        #expect(sender.events.allSatisfy { $0.consentStatus == .granted })
    }

    // Dom, 5 December 2026: an app that uses AppsFlyer, Adjust, Branch or Singular lets that partner own Apple's
    // conversion value. With `setsAppleConversionValue` off, Trace never registers the install with Apple or sets a
    // value, even when the app calls setConversionValue, and every event is still sent.
    @Test func withTheSettingOffTraceNeverTouchesApplesConversionValue() async {
        let registrar = FakeRegistrar()
        let sender = RecordingSender(gated: false)
        let client = TraceClient(directory: directory, sender: sender, registrar: registrar, log: capture.log,
                                 setsAppleConversionValue: false)
        client.launch()
        client.setConsent(analytics: true, marketing: false)
        client.conversion("purchase", value: 4.99, metadata: [:])
        client.setConversionValue(fine: 12, coarse: .high)
        client.endGrace()
        await client.idle()

        #expect(registrar.updates.isEmpty)
        #expect(sender.calls.contains("event FIRST_OPEN"))
        #expect(sender.events.contains { $0.eventName == "purchase" })
    }

    @Test func theSettingIsOnByDefault() {
        #expect(TraceConfig(apiKey: "tk_placeholder").setsAppleConversionValue)
    }

    @Test func aConversionSetsTheValueFromItsRevenueAndAHostValueIsPassedOn() async {
        let registrar = FakeRegistrar()

        await launch(RecordingSender(gated: false), registrar) {
            $0.conversion("purchase", value: 4.99, metadata: [:])
            $0.setConversionValue(fine: 12, coarse: .high)
        }

        #expect(registrar.updates == ["0 low", "16 high", "12 high"])
    }

    // The legal adviser's answers, decided by Dom on 8 October 2026. Registering with Apple and its two files are
    // storage on the device and need consent where consent is required (PECR regulation 6, ePrivacy article 5(3)), and
    // a conversion value is set only for someone who said yes. Like the website tag, the SDK follows the site's region:
    // on a consent gated site (UK and EU, or no region) nothing is told to Apple and nothing is written before a grant;
    // on a US or Other site the install is registered at first launch and values are set unless the person refused.
    // Unknown, as when the site cannot be asked, is gated.

    /// The Apple files and the site rule, the files these tests are about.
    private func appleFiles() throws -> [String] {
        try written().filter { [ConversionValues.registeredFlag, ConversionValues.stateFile].contains($0) }
    }

    @Test(arguments: [true, nil] as [Bool?])
    func onAGatedSiteOrOneThatCannotBeAskedNothingIsToldToAppleOrWrittenBeforeAnAnswer(gated: Bool?) async throws {
        let registrar = FakeRegistrar()

        await launch(RecordingSender(gated: gated), registrar) {
            $0.conversion("purchase", value: 9.99, metadata: [:])
            $0.setConversionValue(fine: 12, coarse: .high)
        }

        #expect(registrar.updates.isEmpty, "no registration and no value before consent on a gated site")
        #expect(try written().isEmpty, "nothing at all may be written before consent on a gated site")
    }

    @Test func onAGatedSiteAGrantRegistersWritesTheFilesAndSetsTheValueFromWhatWasHeld() async throws {
        let registrar = FakeRegistrar()

        await launch(RecordingSender(gated: true), registrar) {
            $0.conversion("purchase", value: 4.99, metadata: [:])
            $0.setConsent(analytics: true, marketing: false)
            $0.conversion("signup", value: nil, metadata: [:])
        }

        #expect(registrar.updates == ["0 low", "16 high", "16 high"])
        #expect(try appleFiles() == [ConversionValues.registeredFlag, ConversionValues.stateFile].sorted())
    }

    @Test func onASiteThatIsNotGatedTheInstallIsRegisteredAndValuesSetBeforeAnAnswer() async throws {
        let registrar = FakeRegistrar()

        await launch(RecordingSender(gated: false), registrar) { $0.conversion("purchase", value: 4.99, metadata: [:]) }

        #expect(registrar.updates == ["0 low", "16 high"])
        #expect(try written() == [ConversionValues.registeredFlag, ConversionValues.stateFile, TraceClient.notGatedFlag].sorted(),
                "the Apple files and the site's answer, and no identifier")
    }

    // A refusal, or a withdrawal after a grant, stops every update and removes the two files, in either region.
    @Test(arguments: [true, false])
    func aRefusalStopsTheValueAndRemovesTheAppleFiles(gated: Bool) async throws {
        let registrar = FakeRegistrar()

        await launch(RecordingSender(gated: gated), registrar) {
            $0.setConsent(analytics: true, marketing: false)
            $0.conversion("signup", value: 1, metadata: [:])
            $0.setConsent(analytics: false, marketing: false)
            $0.conversion("purchase", value: 9.99, metadata: [:])
            $0.setConversionValue(fine: 12, coarse: .high)
        }

        #expect(registrar.updates == ["0 low", "3 medium"], "nothing may be set after the refusal")
        #expect(try appleFiles().isEmpty)

        let later = FakeRegistrar()
        await launch(RecordingSender(gated: gated), later) {
            $0.setConsent(analytics: false, marketing: false)
            $0.conversion("purchase", value: 9.99, metadata: [:])
        }
        #expect(later.updates.isEmpty, "a refusal passed at the next launch keeps it that way")
        #expect(try appleFiles().isEmpty)
    }

    // On a site that is not gated the SDK registers once the grace period after launch is over, behind every call made
    // before it ends, and never earlier, however fast the site answers. A refusal passed within it comes first, so
    // nothing is registered. One that arrives after it comes too late to stop the registration, which a US or Other
    // site allows (an opt out), and stops every update and removes the files from then on. Both orders, driven.
    @Test func onASiteThatIsNotGatedARefusalWithinTheGracePeriodComesBeforeRegistering() async throws {
        let registrar = FakeRegistrar()
        let client = client(RecordingSender(gated: false), registrar)

        client.launch()
        client.conversion("purchase", value: 9.99, metadata: [:])
        await client.idle()
        #expect(registrar.updates.isEmpty, "nothing is registered or set before the grace period ends")
        client.setConsent(analytics: false, marketing: false)
        await client.idle()
        client.endGrace()
        await client.idle()

        #expect(registrar.updates.isEmpty)
        #expect(try appleFiles().isEmpty)
    }

    @Test func onASiteThatIsNotGatedARefusalAfterTheGracePeriodRemovesWhatWasRegistered() async throws {
        let registrar = FakeRegistrar()
        let client = client(RecordingSender(gated: false), registrar)

        client.launch()
        await client.idle()
        #expect(registrar.updates.isEmpty, "the site's answer alone registers nothing")
        client.endGrace()
        await client.idle()
        #expect(registrar.updates == ["0 low"])
        client.setConsent(analytics: false, marketing: false)
        client.conversion("purchase", value: 9.99, metadata: [:])
        await client.idle()

        #expect(registrar.updates == ["0 low"], "nothing set after the refusal")
        #expect(try appleFiles().isEmpty)
    }

    // On a gated site the grace period changes nothing: only a yes registers.
    @Test func onAGatedSiteTheEndOfTheGracePeriodRegistersNothing() async throws {
        let registrar = FakeRegistrar()
        let client = client(RecordingSender(gated: true), registrar)

        client.launch()
        client.endGrace()
        client.conversion("purchase", value: 9.99, metadata: [:])
        await client.idle()

        #expect(registrar.updates.isEmpty)
        #expect(try written().isEmpty)
    }

    @Test func theGracePeriodIsFiveSeconds() {
        #expect(TraceClient.grace == .seconds(5))
    }

    @Test func aGrantAfterARefusalRegistersThenAndSetsNothingFromWhileItWasNo() async throws {
        await launch(RecordingSender(gated: true)) { $0.setConsent(analytics: false, marketing: false) }

        let registrar = FakeRegistrar()
        await launch(RecordingSender(gated: true), registrar) {
            $0.setConsent(analytics: false, marketing: false)
            $0.conversion("purchase", value: 9.99, metadata: [:])
            $0.setConsent(analytics: true, marketing: false)
        }

        #expect(registrar.updates == ["0 low"])
        #expect(try appleFiles() == [ConversionValues.registeredFlag, ConversionValues.stateFile].sorted())
    }

    // The site's last answer is kept, so a launch that cannot ask still follows it. Only "not gated" is written: a
    // gated site writes nothing before consent, and no answer kept reads as gated.
    @Test func theSitesLastAnswerIsKeptOnlyWhenItIsNotGated() async throws {
        await launch(RecordingSender(gated: false)) { $0.setConsent(analytics: false, marketing: false) }
        #expect(try written().contains(TraceClient.notGatedFlag))

        let offline = FakeRegistrar()
        await launch(RecordingSender(gated: nil), offline)
        #expect(offline.updates == ["0 low"], "offline, the last answer, not gated, still holds")

        await launch(RecordingSender(gated: true))
        #expect(try !written().contains(TraceClient.notGatedFlag), "a gated answer removes the kept one")
    }

    @Test func aPurchaseIsSentAsThePurchaseTypeWithItsValueAndAnythingElseAsCustom() async {
        let sender = RecordingSender()

        await launch(sender) {
            $0.setConsent(analytics: true, marketing: false)
            $0.conversion("Purchase", value: 29.99, metadata: ["plan": "plus"])
            $0.conversion("signup", value: nil, metadata: [:])
        }

        let conversions = sender.events.filter { $0.type != .firstOpen }
        #expect(conversions.map(\.type) == [.purchase, .custom])
        #expect(conversions.map(\.eventName) == ["Purchase", "signup"])
        #expect(conversions.first?.value == 29.99)
        #expect(conversions.first?.metadata == ["plan": "plus"])
    }

    @Test func aConversionWithABlankNameSendsNothing() async {
        let sender = RecordingSender()
        let registrar = FakeRegistrar()

        await launch(sender, registrar) {
            $0.setConsent(analytics: true, marketing: false)
            $0.conversion("  ", value: 1, metadata: [:])
        }

        #expect(sender.calls == ["consent analytics=true marketing=false", "event FIRST_OPEN"])
        #expect(registrar.updates == ["0 low"])
    }

    // Decided 6 October 2026, before the first release: no identifier is stored before consent. The first open waits
    // in memory only; the id and the install are written the moment the person accepts, and a refusal never writes
    // an identifier. Since 8 October 2026 nothing at all is written before consent on a gated site, the Apple files
    // included (above). These are those decisions as tests, over the directory the SDK writes to.

    /// Every file the SDK has written to its directory.
    private func written() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    /// The two files about what the SDK has told Apple, neither an identifier.
    private let appleFlags = [ConversionValues.registeredFlag, ConversionValues.stateFile].sorted()

    @Test func aFreshInstallThatNeverAnswersOnASiteThatIsNotGatedWritesTheAppleFilesAndNoIdentifier() async throws {
        let sender = RecordingSender(gated: false)
        let registrar = FakeRegistrar()

        await launch(sender, registrar) { $0.conversion("purchase", value: 9.99, metadata: [:]) }

        #expect(try written() == (appleFlags + [TraceClient.notGatedFlag]).sorted(),
                "before an answer no install id, no first open flag and no queue may be written")
        #expect(sender.calls.isEmpty)
        #expect(InstallId.peek(in: directory) == nil)
        #expect(registrar.updates == ["0 low", "22 high"])
    }

    // The files are on disk so this cannot happen: a second launch registering again would reset the value to fine 0,
    // coarse low, undoing the conversion's medium or a value the host app set for its own schema.
    @Test func aSecondLaunchWithoutAnAnswerDoesNotRegisterWithAppleAgain() async throws {
        await launch(RecordingSender(gated: false)) { $0.setConversionValue(fine: 42, coarse: .high) }

        let registrar = FakeRegistrar()
        await launch(RecordingSender(gated: false), registrar) { $0.conversion("signup", value: nil, metadata: [:]) }

        #expect(registrar.updates.isEmpty, "Apple's value must not be reset or lowered by a later launch")
        #expect(try written() == (appleFlags + [TraceClient.notGatedFlag]).sorted())
    }

    @Test func aRefusalWritesNoIdentifierAndSendsOnlyTheAnswerWithNoIdentifier() async throws {
        let sender = RecordingSender()

        await launch(sender) {
            $0.conversion("purchase", value: 9.99, metadata: [:])
            $0.setConsent(analytics: false, marketing: true)
        }

        #expect(try written() == [ConsentGate.answerReportedFlag],
                "a refusal may write no identifier, no first open flag, no queue and no Apple file; only that it was counted")
        #expect(InstallId.peek(in: directory) == nil)
        #expect(sender.calls == ["first refusal marketing=true"])
        #expect(sender.consentKeys.isEmpty)
    }

    @Test func acceptanceWritesTheIdSendsExactlyOneFirstOpenWithItThenTheHeldEventsInOrder() async throws {
        let sender = RecordingSender()

        await launch(sender) {
            $0.conversion("signup", value: nil, metadata: [:])
            $0.conversion("purchase", value: 9.99, metadata: [:])
            $0.setConsent(analytics: true, marketing: false)
        }

        let id = try #require(InstallId.peek(in: directory), "the grant should have written the install id")
        #expect(try written() == [TraceClient.firstOpenFlag, InstallId.fileName, ConversionValues.registeredFlag,
                                  ConversionValues.stateFile, ConsentGate.answerReportedFlag].sorted())
        #expect(sender.calls == [
            "consent analytics=true marketing=false",
            "event FIRST_OPEN",
            "event signup",
            "event purchase",
        ])
        #expect(sender.consentKeys == [id])
        #expect(sender.events.map(\.anonUserKey) == [id, id, id])
    }

    @Test func aConversionHeldBeforeAcceptanceIsSentAfterIt() async throws {
        let sender = RecordingSender()
        let client = client(sender)
        client.launch()
        client.conversion("purchase", value: 9.99, metadata: [:])
        await client.idle()
        #expect(sender.calls.isEmpty)

        client.setConsent(analytics: true, marketing: false)
        await client.idle()

        let purchase = try #require(sender.events.first { $0.type == .purchase })
        #expect(sender.calls.last == "event purchase")
        #expect(purchase.consentStatus == .granted)
        #expect(purchase.anonUserKey == InstallId.peek(in: directory))
        #expect(purchase.value == 9.99)
    }

    @Test func aRestartBeforeAnyAnswerIsAFirstOpenAgain() async throws {
        await launch(RecordingSender()) { $0.conversion("signup", value: nil, metadata: [:]) }

        // The app is killed with its banner still on screen. Nothing was written, so the next launch knows nothing of
        // this one: the held conversion is lost, which is the accepted cost, and the install is new, to Trace and to
        // Apple alike.
        #expect(try written().isEmpty)

        let sender = RecordingSender()
        let registrar = FakeRegistrar()
        await launch(sender, registrar) { $0.setConsent(analytics: true, marketing: false) }

        #expect(sender.calls == ["consent analytics=true marketing=false", "event FIRST_OPEN"])
        #expect(sender.events.first?.anonUserKey == InstallId.peek(in: directory))
        #expect(registrar.updates == ["0 low"], "registered by the grant")
    }

    // The server keeps metadata keys of letters, digits and underscores and drops the rest without a word.
    @Test func metadataKeysTheServerWouldDropAreReported() async {
        await launch(RecordingSender()) { $0.conversion("signup", value: nil, metadata: ["ok_key": "1", "bad key": "2"]) }

        #expect(capture.lines.contains { $0.contains("bad key") && !$0.contains("ok_key") })
    }
}
