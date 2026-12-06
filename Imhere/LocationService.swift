import CoreLocation
import UIKit
import Combine

enum TrackMode: String, CaseIterable, Identifiable {
    case saver, balanced, precise

    var id: String { rawValue }

    var title: String {
        switch self {
        case .saver: return "절전"
        case .balanced: return "균형"
        case .precise: return "정밀"
        }
    }

    var detail: String {
        switch self {
        case .saver:
            return "머문 곳(방문)과 큰 이동만 기록합니다. GPS를 켜지 않아 배터리 영향이 거의 없습니다."
        case .balanced:
            return "정한 거리만큼 벗어날 때만 위치를 한 번 확인합니다. 움직이지 않으면 아무것도 하지 않아 배터리 영향이 작습니다."
        case .precise:
            return "이동 중 GPS를 계속 사용합니다. 운전·산책처럼 필요한 때만 켜세요. 배터리를 가장 많이 씁니다."
        }
    }
}

/// 위치 추적 담당.
/// 배터리를 아끼기 위해 GPS를 계속 켜지 않고, iOS가 저전력으로 제공하는 세 가지 이벤트를 조합합니다.
///  1) 방문(Visit)           : 어떤 장소에 도착/출발했을 때 한 번
///  2) 큰 위치 변화(Significant) : 기지국이 바뀔 만큼 이동했을 때 (앱이 종료돼도 시스템이 다시 깨움)
///  3) 감시 영역(Region)     : 현재 위치를 중심으로 한 원을 벗어날 때 (균형 모드)
@MainActor
final class LocationService: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = LocationService()

    private let mgr = CLLocationManager()
    private let ringID = "imhere.ring"
    private var pendingNote: String?
    private var awaitingRing = false

    @Published var auth: CLAuthorizationStatus = .notDetermined
    @Published var lastEvent = "아직 기록 없음"
    @Published var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "enabled"); apply() }
    }
    @Published var mode: TrackMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "mode"); apply() }
    }
    /// 균형 모드: 감시 영역 반지름, 정밀 모드: 거리 필터 (미터)
    @Published var distance: Int {
        didSet { UserDefaults.standard.set(distance, forKey: "distance") }
    }

    override init() {
        let d = UserDefaults.standard
        enabled = d.object(forKey: "enabled") as? Bool ?? false
        mode = TrackMode(rawValue: d.string(forKey: "mode") ?? "") ?? .balanced
        let saved = d.integer(forKey: "distance")
        distance = saved == 0 ? 200 : saved
        super.init()

        mgr.delegate = self
        mgr.pausesLocationUpdatesAutomatically = true
        mgr.activityType = .other
        auth = mgr.authorizationStatus

        NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                if self.enabled { self.apply() }
            }
        }

        // 시스템이 위치 이벤트 때문에 앱을 백그라운드에서 다시 띄웠을 때 곧바로 수신을 재개합니다.
        if enabled { apply() }
    }

    // MARK: 설정 적용

    private var hasBackgroundMode: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("location")
    }

    /// 실제로 쓰는 방식. 저전력 모드이거나 Background Modes 설정이 없으면 정밀 → 균형으로 낮춥니다.
    var effective: TrackMode {
        if mode == .precise && (lowPower || !hasBackgroundMode) { return .balanced }
        return mode
    }

    func reapply() { if enabled { apply() } }

    private var ringRadius: Double {
        min(max(Double(distance), 100), mgr.maximumRegionMonitoringDistance)
    }

    private func apply() {
        guard enabled else { stopAll(); return }

        switch mgr.authorizationStatus {
        case .notDetermined:
            mgr.requestWhenInUseAuthorization()
            return
        case .denied, .restricted:
            lastEvent = "위치 권한이 꺼져 있습니다 (설정 탭 참고)"
            return
        case .authorizedWhenInUse:
            mgr.requestAlwaysAuthorization()
        default:
            break
        }

        mgr.startMonitoringVisits()
        mgr.startMonitoringSignificantLocationChanges()

        switch effective {
        case .saver:
            stopRing()
            mgr.stopUpdatingLocation()
            mgr.allowsBackgroundLocationUpdates = false
            applyAccuracy()

        case .balanced:
            mgr.stopUpdatingLocation()
            mgr.allowsBackgroundLocationUpdates = false
            mgr.distanceFilter = kCLDistanceFilterNone
            applyAccuracy()
            if !ringMatches() {
                awaitingRing = true
                mgr.requestLocation()
            }

        case .precise:
            stopRing()
            mgr.distanceFilter = CLLocationDistance(max(10, distance))
            applyAccuracy()
            mgr.allowsBackgroundLocationUpdates = true
            mgr.startUpdatingLocation()
        }
    }

    private func applyAccuracy() {
        mgr.desiredAccuracy = effective == .precise
            ? kCLLocationAccuracyNearestTenMeters
            : kCLLocationAccuracyHundredMeters
    }

    private func stopAll() {
        mgr.stopMonitoringVisits()
        mgr.stopMonitoringSignificantLocationChanges()
        mgr.stopUpdatingLocation()
        mgr.allowsBackgroundLocationUpdates = false
        stopRing()
    }

    // MARK: 감시 영역 (균형 모드)

    private func ringMatches() -> Bool {
        guard let r = mgr.monitoredRegions.first(where: { $0.identifier == ringID }) as? CLCircularRegion else {
            return false
        }
        return abs(r.radius - ringRadius) < 1
    }

    private func stopRing() {
        for r in mgr.monitoredRegions where r.identifier == ringID {
            mgr.stopMonitoring(for: r)
        }
    }

    private func rearm(at c: CLLocationCoordinate2D) {
        stopRing()
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return }
        let region = CLCircularRegion(center: c, radius: ringRadius, identifier: ringID)
        region.notifyOnEntry = false
        region.notifyOnExit = true
        mgr.startMonitoring(for: region)
    }

    // MARK: 수동 기록

    func recordNow(note: String) {
        switch mgr.authorizationStatus {
        case .notDetermined:
            mgr.requestWhenInUseAuthorization()
            return
        case .denied, .restricted:
            lastEvent = "위치 권한이 꺼져 있습니다"
            return
        default:
            break
        }
        pendingNote = note
        mgr.desiredAccuracy = kCLLocationAccuracyBest
        mgr.requestLocation()
    }

    // MARK: 이벤트 처리

    private func stamp(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

    private func handle(_ locs: [CLLocation]) {
        guard let loc = locs.last, loc.horizontalAccuracy >= 0 else { return }

        let manual = pendingNote != nil
        var note = pendingNote ?? ""
        pendingNote = nil
        if manual { if note.isEmpty { note = "수동" } } else { note = "자동" }

        let minMove: Double?
        if manual {
            minMove = nil
        } else if effective == .precise {
            minMove = max(10, Double(distance) * 0.8)
        } else {
            minMove = max(30, min(loc.horizontalAccuracy, 100))
        }

        let recorded = Store.shared.add(
            lat: loc.coordinate.latitude, lng: loc.coordinate.longitude,
            acc: loc.horizontalAccuracy, date: loc.timestamp,
            note: note, source: manual ? "manual" : "move", minMove: minMove
        )
        lastEvent = recorded
            ? "\(stamp(loc.timestamp)) 기록 (\(note))"
            : "\(stamp(loc.timestamp)) 이동 없음 (저장 안 함)"

        if effective == .balanced && (awaitingRing || recorded) {
            awaitingRing = false
            rearm(at: loc.coordinate)
        }
        applyAccuracy()
    }

    private func onVisit(_ c: CLLocationCoordinate2D, _ acc: Double, _ arrival: Date, _ departure: Date) {
        let departed = departure != Date.distantFuture
        let when = departed ? departure : (arrival == Date.distantPast ? Date() : arrival)
        Store.shared.add(lat: c.latitude, lng: c.longitude, acc: acc, date: when,
                         note: departed ? "출발" : "도착", source: "visit", minMove: nil)
        lastEvent = "\(stamp(when)) \(departed ? "출발" : "도착") 감지"
    }

    private func onExit(_ id: String) {
        guard id == ringID else { return }
        awaitingRing = true
        applyAccuracy()
        mgr.requestLocation()
    }

    // MARK: CLLocationManagerDelegate

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in self.handle(locations) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let c = visit.coordinate
        let acc = visit.horizontalAccuracy
        let a = visit.arrivalDate
        let d = visit.departureDate
        Task { @MainActor in self.onVisit(c, acc, a, d) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        let id = region.identifier
        Task { @MainActor in self.onExit(id) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor in self.lastEvent = "위치 오류: \(msg)" }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.auth = self.mgr.authorizationStatus
            if self.enabled { self.apply() }
        }
    }
}
