import Foundation
import Testing
@testable import TraceSDK

struct EventTests {

    private func json(_ event: Event) throws -> [String: Any] {
        let data = try #require(event.json())
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func anEventSaysItIsAnIOSAppFromTheAppStore() throws {
        let body = try json(Event(type: .firstOpen, anonUserKey: placeholderKey, consentStatus: .granted))
        #expect(body["event_type"] as? String == "FIRST_OPEN")
        #expect(body["source_type"] as? String == "app")
        #expect(body["platform"] as? String == "ios")
        #expect(body["store"] as? String == "app_store")
        #expect(body["anon_user_key"] as? String == placeholderKey)
        #expect(body["consent_status"] as? String == "GRANTED")
    }

    @Test func aFieldWithNothingInItIsLeftOutRatherThanSentAsNull() throws {
        let body = try json(Event(type: .firstOpen, anonUserKey: placeholderKey, consentStatus: .granted))
        for absent in ["app_version", "event_name", "value", "conversion_type_id", "conversion_value", "metadata"] {
            #expect(body[absent] == nil, "\(absent) should be absent")
        }
    }

    // The fields the server reads (`IngestEventV1Dto`), named as it names them.
    @Test func anAppOpenCarriesItsLinkItsCampaignAndItsJourneyReferenceUnderTheServersNames() throws {
        var event = Event(type: .appOpen, anonUserKey: placeholderKey, consentStatus: .granted)
        event.apply(OpenLink(URL(string: "https://shop.example.test/sale?utm_source=a&utm_medium=b&utm_campaign=c&utm_term=d&utm_content=e&gclid=g&tref=ref_placeholder_1#x")!)!)
        let body = try json(event)
        #expect(body["event_type"] as? String == "APP_OPEN")
        #expect(body["source_type"] as? String == "app")
        #expect(body["anon_user_key"] as? String == placeholderKey)
        #expect(body["url_full"] as? String == "https://shop.example.test/sale?utm_source=a&utm_medium=b&utm_campaign=c&utm_term=d&utm_content=e&gclid=g")
        for (key, value) in ["utm_source": "a", "utm_medium": "b", "utm_campaign": "c", "utm_term": "d", "utm_content": "e",
                             "journey_ref": "ref_placeholder_1"] {
            #expect(body[key] as? String == value, Comment(rawValue: key))
        }
        #expect(body["screen_name"] == nil)
    }

    @Test func anAppOpenWithoutALinkSendsNoneOfTheLinkFields() throws {
        let body = try json(Event(type: .appOpen, anonUserKey: placeholderKey, consentStatus: .granted))
        for absent in ["url_full", "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "journey_ref", "screen_name"] {
            #expect(body[absent] == nil, "\(absent) should be absent")
        }
    }

    @Test func aScreenViewCarriesOnlyItsName() throws {
        let body = try json(Event(type: .screenView, anonUserKey: placeholderKey, consentStatus: .granted, screenName: "Order confirmed"))
        #expect(body["event_type"] as? String == "SCREEN_VIEW")
        #expect(body["screen_name"] as? String == "Order confirmed")
        #expect(body["source_type"] as? String == "app")
        #expect(body["url_full"] == nil && body["journey_ref"] == nil)
    }

    @Test func theTimestampIsTheShapeTheServerAccepts() {
        let event = Event(type: .custom, anonUserKey: placeholderKey, consentStatus: .unknown)
        #expect(event.timestamp.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z/) != nil)
    }

    @Test func aValueWithNoJSONFormIsLeftOutRatherThanFailingTheEvent() throws {
        let body = try json(Event(type: .purchase, anonUserKey: placeholderKey, consentStatus: .granted,
                                  value: .nan, conversionValue: .infinity))
        #expect(body["value"] == nil)
        #expect(body["conversion_value"] == nil)
        #expect(body["event_type"] as? String == "PURCHASE")
    }

    @Test func anEventCannotPrintItsOwnIdentity() {
        let event = Event(type: .custom, anonUserKey: placeholderKey, consentStatus: .unknown, eventName: "x")
        var dumped = ""
        dump(event, to: &dumped)
        for printed in ["\(event)", String(reflecting: event), "\([event])", dumped] {
            #expect(!printed.contains(placeholderKey), "printed: \(printed)")
        }
    }
}
