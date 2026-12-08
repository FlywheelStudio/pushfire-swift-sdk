import Foundation
import PushFireAnalyticsCore
import Testing

@testable import PushFire

@Test func payloadWithMessageIdIsAPushFirePush() {
    let userInfo: [AnyHashable: Any] = [
        "aps": ["alert": "Hi", "mutable-content": 1],
        "pf_mid": "pfm_b_3f2504e0-4f89-41d3-9a0c-0305e82c3301",
    ]

    #expect(
        PushPayload.messageId(from: userInfo) == "pfm_b_3f2504e0-4f89-41d3-9a0c-0305e82c3301")
}

@Test func payloadWithoutMessageIdIsNotAPushFirePush() {
    #expect(PushPayload.messageId(from: ["aps": ["alert": "Hi"]]) == nil)
    #expect(PushPayload.messageId(from: [:]) == nil)
}

@Test func messageIdMustBeANonEmptyString() {
    #expect(PushPayload.messageId(from: ["pf_mid": 42]) == nil)
    #expect(PushPayload.messageId(from: ["pf_mid": ""]) == nil)
    #expect(PushPayload.messageId(from: ["pf_mid": "   "]) == nil)
    #expect(PushPayload.messageId(from: ["pf_mid": String(repeating: "x", count: 201)]) == nil)
    // A nested key is not the contract: the ID is a top-level key.
    #expect(PushPayload.messageId(from: ["data": ["pf_mid": "pfm_b_1"]]) == nil)
}

@Test func messageIdIsTrimmed() {
    #expect(PushPayload.messageId(from: ["pf_mid": " pfm_a_1\n"]) == "pfm_a_1")
}

@Test func eventEncodesTheContractFields() throws {
    let event = MessageEvent(
        messageId: "pfm_w_1",
        type: .opened,
        occurredAt: Date(timeIntervalSince1970: 1_796_205_600),
        origin: .app
    )

    let data = try JSONEncoder().encode(event)
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])

    #expect(
        json == [
            "messageId": "pfm_w_1",
            "type": "opened",
            "occurredAt": "2026-12-02T10:00:00Z",
            "origin": "app",
        ])
}

@Test func bodyLeavesOutNilFields() throws {
    let body = TrackMessageEventsBody(deviceId: nil, capabilities: nil, events: [])

    let data = try JSONEncoder().encode(body)
    let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])

    #expect(json.keys.sorted() == ["events"])
}

@Test func sharedRequestUsesTheSameEndpointAsTheSDK() {
    #expect(Endpoint.trackMessageEvents.path == TrackMessageEventsRequest.path)
    #expect(Endpoint.trackMessageEvents.method == "POST")
}

@Test func featureDisabledIsReadFromTheBackendErrorShape() {
    let backend = Data(
        #"{"error":"Off","errors":[{"code":"feature_disabled","message":"Off"}]}"#.utf8)
    let topLevel = Data(#"{"message":"Off","code":"feature_disabled"}"#.utf8)
    let other = Data(#"{"error":"No","errors":[{"code":"forbidden","message":"No"}]}"#.utf8)

    #expect(TrackMessageEventsRequest.isFeatureDisabled(statusCode: 403, body: backend))
    #expect(TrackMessageEventsRequest.isFeatureDisabled(statusCode: 403, body: topLevel))
    #expect(!TrackMessageEventsRequest.isFeatureDisabled(statusCode: 403, body: other))
    // The code counts only with status 403.
    #expect(!TrackMessageEventsRequest.isFeatureDisabled(statusCode: 500, body: backend))
    #expect(!TrackMessageEventsRequest.isFeatureDisabled(statusCode: 403, body: Data("x".utf8)))
    #expect(!TrackMessageEventsRequest.isFeatureDisabled(statusCode: 403, body: nil))
}
