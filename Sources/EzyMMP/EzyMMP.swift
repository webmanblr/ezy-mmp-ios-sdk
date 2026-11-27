import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// EzyMMP - A lightweight SDK for attributing app installs and tracking events back to short links.
///
/// How it stays reliable:
/// - The device id is kept in the SDK's own UserDefaults suite ("io.ezyurl.mmp"), not in
///   `UserDefaults.standard`, so an app that wipes its own defaults (for example
///   `removePersistentDomain(forName: bundleId)` on first launch or logout) cannot reset it.
///   iOS still deletes the suite when the app is uninstalled, so a reinstall is a new install.
/// - The install is sent once and retried until the server confirms it.
/// - Events are saved to disk and held until the install is confirmed, then sent in order.
///   Network and server errors are retried, so a purchase is not lost if the app is offline.
public class EzyMMP {

    public static let shared = EzyMMP()
    public static let defaultBaseUrl = "https://ezyurl.io/api/v1/sdk"
    public static let sdkVersion = "1.1.0"

    /// Sends a request and reports the HTTP status code (nil on a network error).
    typealias Transport = (URLRequest, @escaping (Int?) -> Void) -> Void

    static let storeSuiteName = "io.ezyurl.mmp"
    static let deviceIdKey = "ezy_mmp_device_id"
    static let installSentKey = "ezy_mmp_install_sent"
    static let pendingEventsKey = "ezy_mmp_pending_events"
    static let maxPendingEvents = 200

    private let store: UserDefaults
    private let legacyStore: UserDefaults
    private let transport: Transport
    private let retryDelays: [TimeInterval]
    private let queue = DispatchQueue(label: "io.ezyurl.mmp")

    // Everything below is only read or written on `queue`.
    private var apiKey = ""
    private var baseUrl = EzyMMP.defaultBaseUrl
    private var isConfigured = false
    private var osName = "iOS"
    private var deviceModel = ""
    private var cachedDeviceId: String?
    private var installInFlight = false
    private var installAttempt = 0
    private var eventInFlight = false
    private var eventAttempt = 0
    private var reinstallTried = false
    private var observingForeground = false

    private init() {
        self.store = UserDefaults(suiteName: EzyMMP.storeSuiteName) ?? .standard
        self.legacyStore = .standard
        self.transport = EzyMMP.urlSessionTransport
        self.retryDelays = [2, 10, 60]
    }

    /// For tests: inject storage, network and retry timing.
    init(store: UserDefaults, legacyStore: UserDefaults, transport: @escaping Transport, retryDelays: [TimeInterval]) {
        self.store = store
        self.legacyStore = legacyStore
        self.transport = transport
        self.retryDelays = retryDelays
    }

    static let urlSessionTransport: Transport = { request, done in
        URLSession.shared.dataTask(with: request) { _, response, error in
            if let error = error {
                print("EzyMMP: Request to \(request.url?.lastPathComponent ?? "") failed: \(error)")
                done(nil)
                return
            }
            done((response as? HTTPURLResponse)?.statusCode)
        }.resume()
    }

    /// Initialize the SDK in your AppDelegate or SceneDelegate. Sends the install the first
    /// time this app install runs, and sends any events saved earlier.
    public func configure(apiKey: String, baseUrl: String? = nil) {
        #if canImport(UIKit)
        let model = UIDevice.current.model
        let os = "iOS"
        #else
        let model = "Mac"
        let os = "macOS"
        #endif
        queue.async {
            self.apiKey = apiKey
            self.baseUrl = baseUrl ?? EzyMMP.defaultBaseUrl
            self.osName = os
            self.deviceModel = model
            self.isConfigured = true
            _ = self.loadDeviceId()
            self.observeForeground()
            self.pump()
        }
    }

    /// The id this SDK reports for this app install. It stays the same until the app is uninstalled.
    public var deviceId: String {
        return queue.sync { loadDeviceId() }
    }

    /// Track a post-install event
    /// - Parameters:
    ///   - eventName: Name of the event (e.g., "signup", "purchase")
    ///   - eventData: Dictionary of extra properties
    public func trackEvent(eventName: String, eventData: [String: Any]? = nil) {
        var event: [String: Any] = ["eventName": eventName]
        if let data = eventData {
            event["eventData"] = sanitizeForJSON(data)
        }
        guard JSONSerialization.isValidJSONObject(event),
              let body = try? JSONSerialization.data(withJSONObject: event) else {
            print("EzyMMP: Failed to serialize event payload for event '\(eventName)' - invalid JSON object")
            return
        }
        queue.async {
            var pending = self.pendingEvents()
            pending.append(body)
            if pending.count > EzyMMP.maxPendingEvents {
                let dropped = pending.count - EzyMMP.maxPendingEvents
                pending.removeFirst(dropped)
                print("EzyMMP: Event queue full, dropped \(dropped) oldest event(s)")
            }
            self.savePendingEvents(pending)
            self.pump()
        }
    }

    /// Standardized method to track a purchase event
    /// - Parameters:
    ///   - revenue: The amount of the purchase
    ///   - currency: The 3-letter currency code (e.g., "USD")
    ///   - transactionId: A unique identifier for the transaction
    ///   - extraData: Optional extra properties
    public func trackPurchase(revenue: Double, currency: String, transactionId: String, extraData: [String: Any]? = nil) {
        var data: [String: Any] = [
            "revenue": revenue,
            "currency": currency,
            "transactionId": transactionId
        ]
        if let extra = extraData {
            for (key, value) in extra {
                data[key] = value
            }
        }
        trackEvent(eventName: "purchase", eventData: data)
    }

    // MARK: - Device id (call on `queue`)

    private func loadDeviceId() -> String {
        if let id = cachedDeviceId { return id }
        if let id = store.string(forKey: EzyMMP.deviceIdKey) {
            cachedDeviceId = id
            return id
        }
        if let legacyId = legacyStore.string(forKey: EzyMMP.deviceIdKey) {
            // Upgrading from SDK 1.0.x, which kept the id in UserDefaults.standard and has
            // already sent its install. Keep the same id so the update is not a new install.
            store.set(legacyId, forKey: EzyMMP.deviceIdKey)
            store.set(true, forKey: EzyMMP.installSentKey)
            cachedDeviceId = legacyId
            return legacyId
        }
        let newId = UUID().uuidString
        store.set(newId, forKey: EzyMMP.deviceIdKey)
        store.set(false, forKey: EzyMMP.installSentKey)
        cachedDeviceId = newId
        return newId
    }

    // MARK: - Sending (call on `queue`)

    /// Sends whatever is due next: the install first, then saved events one at a time.
    private func pump() {
        guard isConfigured else { return }
        if !store.bool(forKey: EzyMMP.installSentKey) {
            sendInstall()
        } else {
            sendNextEvent()
        }
    }

    private func sendInstall() {
        guard !installInFlight else { return }
        let payload: [String: Any] = [
            "deviceId": loadDeviceId(),
            "os": osName,
            "deviceModel": deviceModel
        ]
        guard let request = makeRequest(path: "install", payload: payload) else { return }
        installInFlight = true
        transport(request) { status in
            self.queue.async {
                self.installInFlight = false
                if let code = status, (200..<300).contains(code) {
                    self.store.set(true, forKey: EzyMMP.installSentKey)
                    self.installAttempt = 0
                    self.pump()
                } else if EzyMMP.isRetryable(status) {
                    self.installAttempt += 1
                    self.retryLater(attempt: self.installAttempt, what: "install")
                } else {
                    print("EzyMMP: Install rejected with status \(status ?? 0). Check the API key.")
                }
            }
        }
    }

    private func sendNextEvent() {
        guard !eventInFlight else { return }
        var pending = pendingEvents()
        guard let body = pending.first else { return }
        guard var event = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            pending.removeFirst()
            savePendingEvents(pending)
            sendNextEvent()
            return
        }
        event["deviceId"] = loadDeviceId()
        guard let request = makeRequest(path: "event", payload: event) else { return }
        eventInFlight = true
        transport(request) { status in
            self.queue.async {
                self.eventInFlight = false
                if let code = status, (200..<300).contains(code) {
                    self.removeSentEvent(body)
                    self.eventAttempt = 0
                    self.reinstallTried = false
                    self.pump()
                } else if status == 404 && !self.reinstallTried {
                    // The server has no install for this device (for example an older SDK's
                    // install request never arrived). Send the install again, then this event.
                    self.reinstallTried = true
                    self.store.set(false, forKey: EzyMMP.installSentKey)
                    self.pump()
                } else if EzyMMP.isRetryable(status) {
                    self.eventAttempt += 1
                    self.retryLater(attempt: self.eventAttempt, what: "event")
                } else {
                    print("EzyMMP: Event '\(event["eventName"] ?? "")' rejected with status \(status ?? 0), dropping it")
                    self.removeSentEvent(body)
                    self.pump()
                }
            }
        }
    }

    /// Retries after a growing delay. Once the delays run out, the next configure(),
    /// trackEvent() or return to the foreground tries again.
    private func retryLater(attempt: Int, what: String) {
        guard attempt <= retryDelays.count else {
            print("EzyMMP: Could not send \(what), will retry on next launch or event")
            return
        }
        queue.asyncAfter(deadline: .now() + retryDelays[attempt - 1]) { self.pump() }
    }

    private static func isRetryable(_ status: Int?) -> Bool {
        guard let code = status else { return true }   // network error
        return code == 408 || code == 429 || code >= 500
    }

    private func makeRequest(path: String, payload: [String: Any]) -> URLRequest? {
        guard let url = URL(string: "\(baseUrl)/\(path)") else { return nil }
        let sanitized = sanitizeForJSON(payload) as? [String: Any] ?? payload
        guard JSONSerialization.isValidJSONObject(sanitized),
              let body = try? JSONSerialization.data(withJSONObject: sanitized) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.httpBody = body
        return request
    }

    // MARK: - Saved events (call on `queue`)

    private func pendingEvents() -> [Data] {
        return store.array(forKey: EzyMMP.pendingEventsKey) as? [Data] ?? []
    }

    private func savePendingEvents(_ events: [Data]) {
        store.set(events, forKey: EzyMMP.pendingEventsKey)
    }

    private func removeSentEvent(_ body: Data) {
        var pending = pendingEvents()
        if pending.first == body {
            pending.removeFirst()
            savePendingEvents(pending)
        }
    }

    private func observeForeground() {
        #if canImport(UIKit)
        guard !observingForeground else { return }
        observingForeground = true
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            guard let self = self else { return }
            self.queue.async {
                self.installAttempt = 0
                self.eventAttempt = 0
                self.pump()
            }
        }
        #endif
    }

    /// Recursively sanitizes data to ensure all values and dictionary keys are valid JSON types for JSONSerialization.
    internal func sanitizeForJSON(_ value: Any) -> Any {
        switch value {
        case is NSNull:
            return value
        case let string as String:
            return string
        case let bool as Bool:
            return bool
        case let int as Int:
            return int
        case let double as Double:
            if double.isNaN || double.isInfinite {
                return String(describing: double)
            }
            return double
        case let float as Float:
            if float.isNaN || float.isInfinite {
                return String(describing: float)
            }
            return float
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            if number.doubleValue.isNaN || number.doubleValue.isInfinite {
                return String(describing: number)
            }
            return number
        case let decimal as Decimal:
            return NSDecimalNumber(decimal: decimal)
        case let date as Date:
            if #available(iOS 10.0, *) {
                return ISO8601DateFormatter().string(from: date)
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
                return formatter.string(from: date)
            }
        case let url as URL:
            return url.absoluteString
        case let uuid as UUID:
            return uuid.uuidString
        case let dict as [String: Any]:
            var sanitizedDict: [String: Any] = [:]
            for (k, v) in dict {
                sanitizedDict[k] = sanitizeForJSON(v)
            }
            return sanitizedDict
        case let dict as [AnyHashable: Any]:
            var sanitizedDict: [String: Any] = [:]
            for (k, v) in dict {
                sanitizedDict[String(describing: k)] = sanitizeForJSON(v)
            }
            return sanitizedDict
        case let array as [Any]:
            return array.map { sanitizeForJSON($0) }
        default:
            return String(describing: value)
        }
    }
}
