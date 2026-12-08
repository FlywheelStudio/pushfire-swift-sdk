import CryptoKit
import Foundation
import Security
import Testing

@testable import PushFire

// Identity verification (backend decision 047): the app sends the identity hash its
// server computed as `X-PushFire-Identity-Hash`, and a 401 with an identity code is a
// terminal, typed error.

private let header = "X-PushFire-Identity-Hash"
private let hashA = String(repeating: "a", count: 64)
private let hashB = String(repeating: "b", count: 64)

private func credentialJSON(_ externalId: String, _ hash: String) -> String {
    #"{"externalId":"\#(externalId)","hash":"\#(hash)"}"#
}

private func identityError(_ code: String) -> FakeTransport.Response {
    .failure(
        401,
        #"{"error":"Identity","errors":[{"code":"\#(code)","message":"Send the X-PushFire-Identity-Hash header"}]}"#
    )
}

private enum IdentityKind { case required, failed }

/// Passes only for the typed identity error of `kind`.
private func expectIdentityError(
    _ kind: IdentityKind, _ body: () async throws -> Void
) async {
    do {
        try await body()
        Issue.record("Expected an identity verification error")
    } catch PushFireError.identityVerificationRequired {
        #expect(kind == .required)
    } catch PushFireError.identityVerificationFailed {
        #expect(kind == .failed)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

private let registerOK = FakeTransport.Response.ok(
    #"{"message":"Device registered","deviceId":"dev_new","subscriberId":"sub_anon"}"#
)

private struct Harness {
    let transport: FakeTransport
    let store: FakeStore
    let secureStore: FakeSecureStore
    let subscribers: SubscriberService
    let tags: TagService

    var paths: [String] {
        get async { await transport.recorded.map { $0.url?.lastPathComponent ?? "" } }
    }

    func sentHash(at index: Int) async -> String? {
        await transport.recorded[index].value(forHTTPHeaderField: header)
    }

    var storedCredential: IdentityCredential? {
        secureStore.string(forKey: SecureStorageKey.identity).flatMap {
            try? JSONDecoder().decode(IdentityCredential.self, from: Data($0.utf8))
        }
    }
}

private func makeHarness(
    _ responses: [FakeTransport.Response],
    loggedInAs externalId: String? = nil,
    secure: [String: String] = [:]
) async -> Harness {
    let transport = FakeTransport(responses: responses)
    var values: [String: Any] = [
        StorageKey.deviceId: "dev_1",
        StorageKey.fcmToken: "tok",
        StorageKey.lastRegisteredAt: String(Int64(Date().timeIntervalSince1970 * 1000)),
        StorageKey.lastPermissionStatus: true,
        StorageKey.notificationPreference: true,
    ]
    if let externalId {
        let subscriber = Subscriber(id: "sub_1", deviceId: "dev_1", externalId: externalId)
        values[StorageKey.subscriberId] = "sub_1"
        values[StorageKey.subscriberData] = String(
            data: try! JSONEncoder().encode(subscriber), encoding: .utf8)!
    }
    let store = FakeStore(values)
    let secureStore = FakeSecureStore(secure)
    let config = PushFireConfiguration(apiKey: "pf_pk_test", requestNotificationPermission: false)
    let logger = PushFireLogger(enabled: false)
    let apiClient = APIClient(config: config, transport: transport, logger: logger)
    let devices = DeviceService(
        apiClient: apiClient,
        config: config,
        store: store,
        deviceInfo: FakeDeviceInfoProvider(),
        permissions: FakePermissionProvider(status: .authorized),
        tokens: FakeTokenProvider(fcm: "tok"),
        logger: logger,
        apnsPollInterval: .milliseconds(1),
        apnsPollAttempts: 2,
        recoveryDelay: .milliseconds(0)
    )
    let subscribers = SubscriberService(
        apiClient: apiClient,
        deviceService: devices,
        store: store,
        secureStore: secureStore,
        logger: logger
    )
    await devices.setSessionGeneration { await subscribers.currentGeneration() }
    await devices.setRegisteredSubscriberObserver { id, generation in
        _ = await subscribers.handleRegisteredSubscriber(id, requestGeneration: generation)
    }
    let tags = TagService(apiClient: apiClient, subscriberService: subscribers, logger: logger)
    return Harness(
        transport: transport,
        store: store,
        secureStore: secureStore,
        subscribers: subscribers,
        tags: tags
    )
}

private func login(
    _ h: Harness, _ externalId: String, hash: String? = nil
) async throws -> Subscriber {
    try await h.subscribers.login(
        externalId: externalId, identityHash: hash,
        name: nil, email: nil, phone: nil, metadata: nil)
}

// MARK: - Header

@Suite struct IdentityHashHeader {
    @Test func loginWithAHashSendsItAndStoresItInTheSecureStore() async throws {
        let h = await makeHarness([.ok(#"{"id":"sub_1"}"#)])

        _ = try await login(h, "u_1", hash: hashA)

        #expect(await h.sentHash(at: 0) == hashA)
        #expect(h.storedCredential == IdentityCredential(externalId: "u_1", hash: hashA))
        // Never in UserDefaults.
        #expect(h.store.string(forKey: SecureStorageKey.identity) == nil)
    }

    @Test func noHashStoredOrPassedSendsNoHeader() async throws {
        let h = await makeHarness([.ok(#"{"id":"sub_1"}"#), .ok("{}"), .ok("{}"), .ok("{}")])

        _ = try await login(h, "u_1")
        _ = try await h.subscribers.updateSubscriber(
            name: "Jane", email: nil, phone: nil, metadata: nil)
        try await h.tags.addTag("plan", value: "pro")
        try await h.subscribers.logout()

        for index in 0..<4 {
            #expect(await h.sentHash(at: index) == nil)
        }
        #expect(h.storedCredential == nil)
    }

    @Test func loginWithoutAHashReusesTheHashStoredForTheSameUser() async throws {
        let h = await makeHarness(
            [.ok(#"{"id":"sub_1"}"#)],
            secure: [SecureStorageKey.identity: credentialJSON("u_1", hashA)]
        )

        _ = try await login(h, "u_1")

        #expect(await h.sentHash(at: 0) == hashA)
        #expect(h.storedCredential?.hash == hashA)
    }

    @Test func aHashStoredForAnotherUserIsNeverSentAndIsDropped() async throws {
        let h = await makeHarness(
            [.ok(#"{"id":"sub_2"}"#)],
            secure: [SecureStorageKey.identity: credentialJSON("u_other", hashA)]
        )

        _ = try await login(h, "u_1")

        #expect(await h.sentHash(at: 0) == nil)
        #expect(h.storedCredential == nil)
    }

    @Test func everySubscriberCallSendsTheStoredHash() async throws {
        let h = await makeHarness(
            [.ok("{}"), .ok("{}"), .ok("{}"), .ok("{}"), .ok("{}")],
            loggedInAs: "u_1",
            secure: [SecureStorageKey.identity: credentialJSON("u_1", hashA)]
        )

        _ = try await h.subscribers.updateSubscriber(
            name: "Jane", email: nil, phone: nil, metadata: nil)
        try await h.tags.addTag("plan", value: "pro")
        try await h.tags.updateTag("plan", value: "max")
        try await h.tags.removeTag("plan")
        try await h.subscribers.logout()

        #expect(
            await h.paths == [
                "update-subscriber", "add-subscriber-tag", "update-subscriber-tag",
                "remove-subscriber-tag", "logout-subscriber",
            ])
        for index in 0..<5 {
            #expect(await h.sentHash(at: index) == hashA)
        }
    }

    @Test func logoutSendsTheHashThenClearsIt() async throws {
        let h = await makeHarness(
            [.ok("{}")],
            loggedInAs: "u_1",
            secure: [SecureStorageKey.identity: credentialJSON("u_1", hashA)]
        )

        try await h.subscribers.logout()

        #expect(await h.sentHash(at: 0) == hashA)
        #expect(h.storedCredential == nil)
    }

    @Test func clearLocalDataClearsTheHash() async throws {
        let h = await makeHarness(
            [], loggedInAs: "u_1",
            secure: [SecureStorageKey.identity: credentialJSON("u_1", hashA)]
        )

        await h.subscribers.clearLocalData()

        #expect(h.storedCredential == nil)
    }

}

// MARK: - setIdentityHash

@Suite struct SetIdentityHash {
    @Test func refreshReplacesTheHashForTheLoggedInSubscriber() async throws {
        let h = await makeHarness(
            [.ok("{}")],
            loggedInAs: "u_1",
            secure: [SecureStorageKey.identity: credentialJSON("u_1", hashA)]
        )

        try await h.subscribers.setIdentityHash(hashB, externalId: nil)
        try await h.tags.addTag("plan", value: "pro")

        #expect(await h.sentHash(at: 0) == hashB)
        #expect(h.storedCredential == IdentityCredential(externalId: "u_1", hash: hashB))
    }

    @Test func aHashSetBeforeLoginIsUsedByLogin() async throws {
        let h = await makeHarness([.ok(#"{"id":"sub_1"}"#)])

        try await h.subscribers.setIdentityHash(hashA, externalId: "u_1")
        _ = try await login(h, "u_1")

        #expect(await h.sentHash(at: 0) == hashA)
    }

    @Test func withoutALoggedInSubscriberOrExternalIdItThrows() async throws {
        let h = await makeHarness([])

        await #expect(throws: PushFireError.self) {
            try await h.subscribers.setIdentityHash(hashA, externalId: nil)
        }
        #expect(h.storedCredential == nil)
    }

    @Test func nilRemovesTheStoredHash() async throws {
        let h = await makeHarness(
            [], loggedInAs: "u_1",
            secure: [SecureStorageKey.identity: credentialJSON("u_1", hashA)]
        )

        try await h.subscribers.setIdentityHash(nil, externalId: nil)

        #expect(h.storedCredential == nil)
    }

    @Test(arguments: [
        "pfid_" + String(repeating: "0", count: 64), "abc", hashA + "0", "z" + hashA.dropFirst(),
    ])
    func aValueThatIsNotA64HexHashIsRejectedWithoutARequest(value: String) async throws {
        let h = await makeHarness([])

        await #expect(throws: PushFireError.self) {
            _ = try await login(h, "u_1", hash: value)
        }
        await #expect(throws: PushFireError.self) {
            try await h.subscribers.setIdentityHash(value, externalId: "u_1")
        }
        #expect(await h.paths.isEmpty)
        #expect(h.storedCredential == nil)
    }

    @Test func anUppercaseHashIsAccepted() async throws {
        let h = await makeHarness([.ok(#"{"id":"sub_1"}"#)])
        let upper = String(repeating: "A", count: 64)

        _ = try await login(h, "u_1", hash: upper)

        #expect(await h.sentHash(at: 0) == upper)
    }

    @Test func anEmptyHashMeansNone() async throws {
        let h = await makeHarness([.ok(#"{"id":"sub_1"}"#)])

        _ = try await login(h, "u_1", hash: "")

        #expect(await h.sentHash(at: 0) == nil)
    }
}

// MARK: - Terminal 401s

@Suite struct IdentityErrors {
    @Test func requiredMapsToTheTypedErrorAndIsNotRetried() async throws {
        let h = await makeHarness([identityError("identity_verification_required")])

        do {
            _ = try await login(h, "u_1")
            Issue.record("Expected an error")
        } catch PushFireError.identityVerificationRequired(let message) {
            #expect(message.contains("X-PushFire-Identity-Hash"))
        }
        #expect(await h.paths == ["login-subscriber"])
        #expect(await h.subscribers.currentSubscriber() == nil)
    }

    @Test func failedMapsToTheTypedErrorAndStoresNothing() async throws {
        let h = await makeHarness([identityError("identity_verification_failed")])

        await expectIdentityError(.failed) {
            _ = try await login(h, "u_1", hash: hashA)
        }
        #expect(await h.paths == ["login-subscriber"])
        #expect(h.storedCredential == nil)
    }

    @Test func anIdentityErrorOnUpdateIsNotRetried() async throws {
        let h = await makeHarness(
            [identityError("identity_verification_required")], loggedInAs: "u_1")

        await expectIdentityError(.required) {
            _ = try await h.subscribers.updateSubscriber(
                name: "Jane", email: nil, phone: nil, metadata: nil)
        }
        #expect(await h.paths == ["update-subscriber"])
    }

    @Test func bulkTagsStopAtTheFirstIdentityError() async throws {
        let h = await makeHarness(
            [.ok("{}"), identityError("identity_verification_failed"), .ok("{}")],
            loggedInAs: "u_1"
        )

        await expectIdentityError(.failed) {
            _ = try await h.tags.addTags([("a", "1"), ("b", "2"), ("c", "3")])
        }
        #expect(await h.paths == ["add-subscriber-tag", "add-subscriber-tag"])
    }

    @Test func bulkRemoveStopsAtTheFirstIdentityError() async throws {
        let h = await makeHarness(
            [identityError("identity_verification_required"), .ok("{}")], loggedInAs: "u_1")

        await #expect(throws: PushFireError.self) {
            _ = try await h.tags.removeTags(["a", "b"])
        }
        #expect(await h.paths == ["remove-subscriber-tag"])
    }

    @Test func aDeviceRecoveryRetryThatFailsOnIdentityStopsAndDoesNotBackOff() async throws {
        let notFound = FakeTransport.Response.failure(
            404, #"{"error":"Device not found","errors":[{"code":"device_not_found"}]}"#)
        let h = await makeHarness(
            [
                notFound, registerOK, identityError("identity_verification_required"),
                // A later recovery must run at once, not be held back by a backoff.
                notFound, registerOK, .ok(#"{"id":"sub_1"}"#),
            ]
        )

        await expectIdentityError(.required) {
            _ = try await login(h, "u_1")
        }
        #expect(await h.paths == ["login-subscriber", "register-device", "login-subscriber"])
        #expect(await h.sentHash(at: 1) == nil)

        _ = try await login(h, "u_1", hash: hashA)
        #expect(await h.paths.count == 6)
        #expect(await h.sentHash(at: 5) == hashA)
        #expect(h.storedCredential?.hash == hashA)
    }

    @Test func otherErrorsAreUnchanged() {
        let other = APIClient.decodeError(
            statusCode: 401,
            body: Data(#"{"error":"Invalid API key","errors":[{"code":"unauthorized"}]}"#.utf8))
        guard case .api(_, let code, let status, _) = other else {
            Issue.record("Expected .api, got \(other)")
            return
        }
        #expect(code == "unauthorized")
        #expect(status == 401)

        // The identity codes are typed only on a 401.
        let wrongStatus = APIClient.decodeError(
            statusCode: 403,
            body: Data(#"{"errors":[{"code":"identity_verification_failed"}]}"#.utf8))
        #expect(!wrongStatus.isIdentityVerificationError)
    }

    @Test func typedErrorsDescribeThemselves() {
        let required = PushFireError.identityVerificationRequired(message: "m")
        let failed = PushFireError.identityVerificationFailed(message: "m")
        #expect(required.isIdentityVerificationError)
        #expect(failed.isIdentityVerificationError)
        #expect(required.localizedDescription == "PushFire identity verification required: m")
        #expect(failed.localizedDescription == "PushFire identity verification failed: m")
    }
}

// MARK: - Keychain

/// A test bundle without a host app gets `errSecMissingEntitlement` (-34018) from the
/// simulator Keychain, so the round trip runs only where the Keychain is reachable.
private let keychainReachable: Bool = {
    let probe = KeychainStore(suiteName: "tests.probe.\(UUID().uuidString)")
    probe.setString("x", forKey: "probe")
    defer { probe.remove(forKey: "probe") }
    return probe.string(forKey: "probe") == "x"
}()

@Suite(.serialized) struct KeychainStorage {
    @Test(.enabled(if: keychainReachable, "The Keychain needs a host app on the simulator"))
    func roundTripsAndRemoves() throws {
        let store = KeychainStore(suiteName: "tests.\(UUID().uuidString)")
        let key = SecureStorageKey.identity
        defer { store.remove(forKey: key) }

        #expect(store.string(forKey: key) == nil)
        store.setString(credentialJSON("u_1", hashA), forKey: key)
        #expect(store.string(forKey: key) == credentialJSON("u_1", hashA))
        store.setString(credentialJSON("u_1", hashB), forKey: key)
        #expect(store.string(forKey: key) == credentialJSON("u_1", hashB))
        store.remove(forKey: key)
        #expect(store.string(forKey: key) == nil)
    }

    @Test func itemsAreGenericPasswordsScopedToTheSuite() {
        #expect(KeychainStore(suiteName: nil).service == "app.pushfire.sdk")
        #expect(KeychainStore(suiteName: "").service == "app.pushfire.sdk")
        let store = KeychainStore(suiteName: "group.x")
        #expect(store.service == "app.pushfire.sdk.group.x")

        let query = store.query(forKey: SecureStorageKey.identity)
        #expect(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
        #expect(query[kSecAttrService as String] as? String == "app.pushfire.sdk.group.x")
        #expect(query[kSecAttrAccount as String] as? String == "pushfire_identity")
    }

    @Test func itemsStayOnThisDeviceAndAreReadableInTheBackground() {
        let attributes = KeychainStore.attributes(for: "v")
        #expect(
            attributes[kSecAttrAccessible as String] as? String
                == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect(attributes[kSecValueData as String] as? Data == Data("v".utf8))
    }
}

// MARK: - Algorithm (documentation only: the SDK never computes the hash)

/// The hash the customer's server computes. Test-only: the identity secret must never
/// ship in an app, so the SDK has no HMAC code.
private func identityHash(secret: String, externalId: String) -> String {
    let key = SymmetricKey(data: Data(secret.utf8))
    let mac = HMAC<SHA256>.authenticationCode(for: Data(externalId.utf8), using: key)
    return mac.map { String(format: "%02x", $0) }.joined()
}

@Suite struct ContractTestVectors {
    private static let secret = "pfid_test_secret_0123456789abcdef"

    @Test(arguments: [
        (secret, "user_42", "5bce94e3b7c422f9ad260cd2abc44b2b2fa73f296683ad1a3b54a437769a45c7"),
        (secret, "123", "28a2670e8e93ffde3fa53ea536c2e97b779632a14b8ee0a81f3270b7d4a71580"),
        (
            secret, "alice@example.com",
            "078615dfb449cf376da967822133763196245f088b73d53ed39cc7ed313314ad"
        ),
        // Precomposed U+00EB and the two CJK code points, so the UTF-8 bytes are fixed.
        (
            secret, "Zo\u{00EB}-\u{6771}\u{4EAC}",
            "8a6259549dbd82b43e9aa924e5506c297bc658cf15a46e698d74979413c2a3a0"
        ),
        (
            "another-secret", "user_42",
            "5d932a9fc933022922cd5488f445b03cc05d6444a241bf0d8a86b3fac6952dbe"
        ),
    ])
    func matches(secret: String, externalId: String, expected: String) {
        let hash = identityHash(secret: secret, externalId: externalId)
        #expect(hash == expected)
        #expect(IdentityCredential.isValidHash(hash))
    }

    @Test func aNumericIdIsHashedAsItsDecimalString() {
        #expect(
            identityHash(secret: Self.secret, externalId: String(123))
                == identityHash(secret: Self.secret, externalId: "123"))
    }
}
