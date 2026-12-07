import CoreLocation
import Foundation

@MainActor
final class MiniAppLocation: NSObject, CLLocationManagerDelegate {
    enum Accuracy: String { case approximate, precise }

    private let accuracy: Accuracy
    private let manager = CLLocationManager()
    private let isAllowed: @MainActor () -> Bool
    private var completion: (([String: Any]?) -> Void)?
    private var timeout: Task<Void, Never>?
    private var activationWait: Task<Void, Never>?
    private var requestedAuthorization = false
    private var requestedLocation = false

    init(accuracy: Accuracy, isAllowed: @escaping @MainActor () -> Bool, completion: @escaping ([String: Any]?) -> Void) {
        self.accuracy = accuracy
        self.isAllowed = isAllowed
        self.completion = completion
    }

    func start() {
        manager.desiredAccuracy = accuracy == .precise ? kCLLocationAccuracyBest : kCLLocationAccuracyKilometer
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.finish(nil)
        }
        manager.delegate = self
        advance()
    }

    private func advance() {
        guard completion != nil else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            guard !requestedAuthorization else { return }
            guard isAllowed() else { finish(nil); return }
            requestedAuthorization = true
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            guard Self.canDeliver(accuracy, status: manager.authorizationStatus, precision: manager.accuracyAuthorization) else {
                finish(nil); return
            }
            guard !requestedLocation else { return }
            // Authorization can arrive just before the system sheet dismisses.
            guard isAllowed() else {
                guard requestedAuthorization, activationWait == nil else { return }
                activationWait = Task { [weak self] in
                    for _ in 0..<20 {
                        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                        guard let self else { return }
                        if self.isAllowed() { self.advance(); return }
                    }
                    self?.finish(nil)
                }
                return
            }
            requestedLocation = true
            manager.requestLocation()
        default: finish(nil)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.advance() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.isAllowed(), Self.canDeliver(self.accuracy, status: self.manager.authorizationStatus,
                                                     precision: self.manager.accuracyAuthorization) else {
                self.finish(nil); return
            }
            let now = Date()
            let value = locations.reversed().lazy.compactMap { Self.payload(for: $0, accuracy: self.accuracy, now: now) }.first
            self.finish(value)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in self?.finish(nil) }
    }

    static func canDeliver(_ accuracy: Accuracy, status: CLAuthorizationStatus, precision: CLAccuracyAuthorization) -> Bool {
        (status == .authorizedAlways || status == .authorizedWhenInUse)
            && (accuracy == .approximate || precision == .fullAccuracy)
    }

    static func payload(for fix: CLLocation, accuracy: Accuracy, now: Date) -> [String: Any]? {
        let age = now.timeIntervalSince(fix.timestamp)
        guard (-5...60).contains(age), CLLocationCoordinate2DIsValid(fix.coordinate),
              fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0 else { return nil }
        let coarse = accuracy == .approximate
        // Even if iOS grants full accuracy to Firefly, a Mini App that only
        // received approximate permission must never get the raw fix.
        func coordinate(_ value: Double) -> Double { coarse ? (value * 100).rounded() / 100 : value }
        let altitude: Any = !coarse && fix.verticalAccuracy.isFinite && fix.verticalAccuracy >= 0 && fix.altitude.isFinite
            ? fix.altitude as Any : NSNull()
        return ["latitude": coordinate(fix.coordinate.latitude), "longitude": coordinate(fix.coordinate.longitude),
                "accuracy": coarse ? max(fix.horizontalAccuracy, 1_000) : fix.horizontalAccuracy,
                "altitude": altitude, "timestamp": (fix.timestamp.timeIntervalSince1970 * 1_000).rounded()]
    }

    func finish(_ value: [String: Any]?) {
        guard let completion else { return }
        self.completion = nil
        timeout?.cancel()
        timeout = nil
        activationWait?.cancel()
        activationWait = nil
        manager.delegate = nil
        manager.stopUpdatingLocation()
        completion(value)
    }
}
