import Foundation
import SwiftData
import CoreLocation

/// 위치 기록 1건. 필드 이름은 웹 앱의 Firestore 문서(lat, lng, acc, t, tag, note)와 같습니다.
@Model
final class Footprint {
    var uid: UUID = UUID()
    var lat: Double = 0
    var lng: Double = 0
    var acc: Int = 0
    /// 기록 시각 (1970년 이후 밀리초, 웹 앱의 Date.now()와 동일)
    var t: Int64 = 0
    var tag: String = "일반"
    var note: String = ""
    /// visit(방문) / move(이동) / manual(수동) / web(웹에서 가져옴)
    var source: String = "move"
    var remoteID: String? = nil
    var synced: Bool = false

    init(lat: Double, lng: Double, acc: Int, t: Int64,
         tag: String = "일반", note: String = "", source: String = "move",
         remoteID: String? = nil, synced: Bool = false) {
        self.uid = UUID()
        self.lat = lat
        self.lng = lng
        self.acc = acc
        self.t = t
        self.tag = tag
        self.note = note
        self.source = source
        self.remoteID = remoteID
        self.synced = synced
    }

    var date: Date { Date(timeIntervalSince1970: Double(t) / 1000) }
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lng) }
}
