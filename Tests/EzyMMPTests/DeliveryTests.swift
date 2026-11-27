import XCTest
@testable import EzyMMP

/// Fake network: records every request and answers with scripted status codes.
final class FakeTransport {
    struct Sent {
        let path: String
        let body: [String: Any]
    }

    private let lock = NSLock()
    private var _sent: [Sent] = []
    /// (path, how many requests to this path came before) -> status code, nil = network error
    var respond: (String, Int) -> Int? = { _, _ in 200 }

    var sent: [Sent] {
        lock.lock(); defer { lock.unlock() }
        return _sent
    }

    func paths() -> [String] { return sent.map { $0.path } }

    lazy var transport: EzyMMP.Transport = { [unowned self] request, done in
        let path = request.url?.lastPathComponent ?? ""
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        self.lock.lock()
        let previous = self._sent.filter { $0.path == path }.count
        self._sent.append(Sent(path: path, body: body))
        self.lock.unlock()
        done(self.respond(path, previous))
    }
}

final class DeliveryTests: XCTestCase {

    private var suiteNames: [String] = []

    override func tearDown() {
        // Only the throwaway suites these tests created.
        for name in suiteNames {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        suiteNames = []
        super.tearDown()
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let name = "ezymmp-test-\(UUID().uuidString)"
        suiteNames.append(name)
        return (UserDefaults(suiteName: name)!, name)
    }

    private func makeSDK(store: UserDefaults, legacy: UserDefaults, net: FakeTransport) -> EzyMMP {
        return EzyMMP(store: store, legacyStore: legacy, transport: net.transport, retryDelays: [0.05, 0.05, 0.05])
    }

    private func waitUntil(_ timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "condition not met in time", file: file, line: line)
    }

    /// The Chingari bug: the app wipes UserDefaults.standard right after configure().
    func testAppWipingStandardDefaultsDoesNotChangeDeviceId() {
        let (store, _) = makeDefaults()
        let (legacy, legacyName) = makeDefaults()   // stands in for UserDefaults.standard
        let net = FakeTransport()

        let sdk = makeSDK(store: store, legacy: legacy, net: net)
        sdk.configure(apiKey: "k")
        waitUntil { net.paths() == ["install"] }
        let installId = net.sent[0].body["deviceId"] as? String

        legacy.removePersistentDomain(forName: legacyName)   // app's "clearUserDefaults()"

        // Same session...
        sdk.trackPurchase(revenue: 299, currency: "INR", transactionId: "t1")
        waitUntil { net.paths().count == 2 && (store.array(forKey: EzyMMP.pendingEventsKey) ?? []).isEmpty }

        // ...and after a relaunch (only one SDK instance runs per app process).
        let relaunched = makeSDK(store: store, legacy: legacy, net: net)
        relaunched.configure(apiKey: "k")
        relaunched.trackEvent(eventName: "open")

        waitUntil { net.paths().count == 3 }
        XCTAssertEqual(net.paths(), ["install", "event", "event"], "no second install")
        XCTAssertNotNil(installId)
        for request in net.sent {
            XCTAssertEqual(request.body["deviceId"] as? String, installId)
        }
    }

    func testUpgradeFromOldSDKKeepsIdAndDoesNotResendInstall() {
        let (store, _) = makeDefaults()
        let (legacy, _) = makeDefaults()
        legacy.set("OLD-DEVICE-ID", forKey: EzyMMP.deviceIdKey)
        let net = FakeTransport()

        let sdk = makeSDK(store: store, legacy: legacy, net: net)
        sdk.configure(apiKey: "k")
        sdk.trackEvent(eventName: "open")

        waitUntil { net.paths().count == 1 }
        XCTAssertEqual(net.paths(), ["event"])
        XCTAssertEqual(net.sent[0].body["deviceId"] as? String, "OLD-DEVICE-ID")
        XCTAssertEqual(sdk.deviceId, "OLD-DEVICE-ID")
    }

    func testPurchaseWaitsUntilInstallIsConfirmed() {
        let (store, _) = makeDefaults()
        let (legacy, _) = makeDefaults()
        let net = FakeTransport()
        net.respond = { path, previous in
            path == "install" && previous == 0 ? nil : 200   // first install hits a network error
        }

        let sdk = makeSDK(store: store, legacy: legacy, net: net)
        sdk.configure(apiKey: "k")
        sdk.trackPurchase(revenue: 299, currency: "INR", transactionId: "t1")

        waitUntil { net.paths().count == 3 }
        XCTAssertEqual(net.paths(), ["install", "install", "event"])
        let event = net.sent[2].body
        XCTAssertEqual(event["eventName"] as? String, "purchase")
        XCTAssertEqual((event["eventData"] as? [String: Any])?["transactionId"] as? String, "t1")
    }

    func testEventSavedBeforeConfigureIsSentAfterIt() {
        let (store, _) = makeDefaults()
        let (legacy, _) = makeDefaults()
        let net = FakeTransport()

        let sdk = makeSDK(store: store, legacy: legacy, net: net)
        sdk.trackEvent(eventName: "early")
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(net.paths(), [], "nothing is sent without an API key")

        sdk.configure(apiKey: "k")
        waitUntil { net.paths().count == 2 }
        XCTAssertEqual(net.paths(), ["install", "event"])
    }

    func testServerErrorIsRetriedAndEventsStayInOrder() {
        let (store, _) = makeDefaults()
        let (legacy, _) = makeDefaults()
        let net = FakeTransport()
        net.respond = { path, previous in path == "event" && previous == 0 ? 503 : 200 }

        let sdk = makeSDK(store: store, legacy: legacy, net: net)
        sdk.configure(apiKey: "k")
        sdk.trackEvent(eventName: "first")
        sdk.trackEvent(eventName: "second")

        waitUntil { net.paths().count == 4 }
        let names = net.sent.filter { $0.path == "event" }.map { $0.body["eventName"] as? String }
        XCTAssertEqual(names, ["first", "first", "second"])
        XCTAssertNil(store.array(forKey: EzyMMP.pendingEventsKey).flatMap { $0.isEmpty ? nil : $0 })
    }

    func testUnknownInstallOnServerResendsInstallThenEvent() {
        let (store, _) = makeDefaults()
        let (legacy, _) = makeDefaults()
        legacy.set("OLD-DEVICE-ID", forKey: EzyMMP.deviceIdKey)   // old SDK's install never arrived
        let net = FakeTransport()
        net.respond = { path, previous in path == "event" && previous == 0 ? 404 : 200 }

        let sdk = makeSDK(store: store, legacy: legacy, net: net)
        sdk.configure(apiKey: "k")
        sdk.trackEvent(eventName: "open")

        waitUntil { net.paths().count == 3 }
        XCTAssertEqual(net.paths(), ["event", "install", "event"])
        XCTAssertEqual(net.sent[1].body["deviceId"] as? String, "OLD-DEVICE-ID")
    }

    func testRejectedEventIsDroppedAndDoesNotBlockTheQueue() {
        let (store, _) = makeDefaults()
        let (legacy, _) = makeDefaults()
        let net = FakeTransport()
        net.respond = { path, previous in path == "event" && previous == 0 ? 400 : 200 }

        let sdk = makeSDK(store: store, legacy: legacy, net: net)
        sdk.configure(apiKey: "k")
        sdk.trackEvent(eventName: "bad")
        sdk.trackEvent(eventName: "good")

        waitUntil { net.paths().count == 3 }
        let names = net.sent.filter { $0.path == "event" }.map { $0.body["eventName"] as? String }
        XCTAssertEqual(names, ["bad", "good"])
    }
}
