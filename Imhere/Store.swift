import Foundation
import SwiftData
import CoreLocation

/// 기기 안에 저장하는 로컬 DB. 인터넷이 없어도 모든 기록은 여기에 먼저 저장됩니다.
@MainActor
final class Store {
    static let shared = Store()

    let container: ModelContainer
    private var ctx: ModelContext { container.mainContext }

    private init() {
        do {
            container = try ModelContainer(for: Footprint.self)
        } catch {
            fatalError("DB를 열 수 없습니다: \(error)")
        }
    }

    // MARK: 조회

    func latest() -> Footprint? {
        var d = FetchDescriptor<Footprint>(sortBy: [SortDescriptor(\.t, order: .reverse)])
        d.fetchLimit = 1
        return (try? ctx.fetch(d))?.first
    }

    func unsynced(limit: Int) -> [Footprint] {
        var d = FetchDescriptor<Footprint>(
            predicate: #Predicate<Footprint> { $0.synced == false },
            sortBy: [SortDescriptor(\.t)]
        )
        d.fetchLimit = limit
        return (try? ctx.fetch(d)) ?? []
    }

    func unsyncedCount() -> Int {
        let d = FetchDescriptor<Footprint>(predicate: #Predicate<Footprint> { $0.synced == false })
        return (try? ctx.fetchCount(d)) ?? 0
    }

    func existingRemoteIDs() -> Set<String> {
        let all = (try? ctx.fetch(FetchDescriptor<Footprint>())) ?? []
        return Set(all.compactMap { $0.remoteID })
    }

    // MARK: 추가

    /// minMove가 nil이면 항상 저장하고, 값이 있으면 직전 기록에서 그 거리(m) 이상 움직였을 때만 저장합니다.
    @discardableResult
    func add(lat: Double, lng: Double, acc: Double, date: Date,
             note: String, source: String, minMove: Double?) -> Bool {
        if let minMove, let last = latest() {
            let moved = CLLocation(latitude: lat, longitude: lng)
                .distance(from: CLLocation(latitude: last.lat, longitude: last.lng))
            if moved < minMove { return false }
        }
        let f = Footprint(
            lat: lat, lng: lng, acc: Int(acc.rounded()),
            t: Int64(date.timeIntervalSince1970 * 1000),
            note: note, source: source
        )
        ctx.insert(f)
        try? ctx.save()
        SyncManager.shared.changed()
        return true
    }

    /// 클라우드에서 내려받은 기록 (이미 동기화된 상태)
    func insertRemote(lat: Double, lng: Double, acc: Int, t: Int64,
                      tag: String, note: String, remoteID: String) {
        let f = Footprint(lat: lat, lng: lng, acc: acc, t: t, tag: tag, note: note,
                          source: "web", remoteID: remoteID, synced: true)
        ctx.insert(f)
    }

    func save() { try? ctx.save() }

    func markSynced(_ items: [Footprint]) {
        for f in items {
            f.synced = true
            f.remoteID = f.uid.uuidString
        }
        try? ctx.save()
    }

    // MARK: 삭제

    /// 클라우드에 올라간 기록을 지우면 삭제 대기열에 넣어 두었다가 다음 동기화 때 서버에서도 지웁니다.
    func delete(_ items: [Footprint]) {
        var queue = pendingDeletes
        for f in items {
            if f.synced, let rid = f.remoteID { queue.append(rid) }
            ctx.delete(f)
        }
        pendingDeletes = queue
        try? ctx.save()
        SyncManager.shared.changed()
    }

    var pendingDeletes: [String] {
        get { UserDefaults.standard.stringArray(forKey: "pendingDeletes") ?? [] }
        set { UserDefaults.standard.set(Array(Set(newValue)), forKey: "pendingDeletes") }
    }
}
