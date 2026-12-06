import Foundation
import Network
import UIKit
import Security
import Combine

// MARK: - Keychain (로그인 토큰 보관)

enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "imhere",
         kSecAttrAccount as String: key]
    }

    static func set(_ value: String, for key: String) {
        SecItemDelete(query(key) as CFDictionary)
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        // 잠금 화면 상태의 백그라운드 동작에서도 읽을 수 있어야 합니다.
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func remove(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}

struct SyncError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class BGBox: @unchecked Sendable {
    var id: UIBackgroundTaskIdentifier = .invalid
}

// MARK: - 동기화 (기기 → Firebase)

/// 기록은 항상 기기에 먼저 저장하고, 연결이 될 때 한꺼번에(요청 1번) 올립니다.
/// 배터리를 아끼려고 자주 올리지 않습니다: 마지막 동기화 후 20분이 지났거나 30건 이상 쌓였을 때만 올립니다.
@MainActor
final class SyncManager: ObservableObject {
    static let shared = SyncManager()

    @Published var signedIn: Bool
    @Published var pending = 0
    @Published var status = "동기화 전"
    @Published var busy = false
    @Published var wifiOnly: Bool {
        didSet { UserDefaults.standard.set(wifiOnly, forKey: "wifiOnly") }
    }

    private let monitor = NWPathMonitor()
    private var online = false
    private var onWiFi = false
    private var lastSync = Date.distantPast
    private var lastPull = Date.distantPast
    private var idToken: String?
    private var tokenExpiry = Date.distantPast
    private var ignoreWiFiRule = false

    private init() {
        signedIn = Keychain.get("refreshToken") != nil
        wifiOnly = UserDefaults.standard.object(forKey: "wifiOnly") as? Bool ?? true

        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor in
                guard let self else { return }
                let wasOffline = !self.online
                self.online = ok
                self.onWiFi = wifi
                if ok && wasOffline { self.changed() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "imhere.net", qos: .utility))
    }

    func refreshPending() {
        pending = Store.shared.unsyncedCount() + Store.shared.pendingDeletes.count
    }

    /// 기록이 추가/삭제될 때마다 호출됩니다. 조건이 맞을 때만 실제로 올립니다.
    func changed() {
        refreshPending()
        guard signedIn, online, !busy else { return }
        if wifiOnly && !onWiFi { return }
        let stale = Date().timeIntervalSince(lastSync) > 20 * 60
        if stale || pending >= 30 {
            Task { await sync(pull: false, manual: false) }
        }
    }

    // MARK: 로그인

    func signIn(password: String) async -> Bool {
        let url = URL(string: "https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=\(Config.apiKey)")!
        let payload: [String: Any] = ["email": Config.ownerEmail, "password": password, "returnSecureToken": true]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return false }
        ignoreWiFiRule = true
        defer { ignoreWiFiRule = false }
        do {
            let (code, data) = try await http(url, method: "POST", body: body,
                                              headers: ["Content-Type": "application/json"])
            guard code == 200,
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = j["idToken"] as? String,
                  let rt = j["refreshToken"] as? String else {
                let m = apiMessage(data, code)
                status = m.contains("INVALID") ? "비밀번호가 올바르지 않습니다" : "로그인 실패: \(m)"
                return false
            }
            Keychain.set(rt, for: "refreshToken")
            idToken = id
            tokenExpiry = Date().addingTimeInterval(Double(j["expiresIn"] as? String ?? "3600") ?? 3600)
            signedIn = true
            status = "로그인됨"
            return true
        } catch {
            status = "로그인 실패: \(error.localizedDescription)"
            return false
        }
    }

    func signOut() {
        Keychain.remove("refreshToken")
        idToken = nil
        signedIn = false
        status = "로그아웃됨"
    }

    private func validToken() async throws -> String {
        if let t = idToken, Date() < tokenExpiry.addingTimeInterval(-60) { return t }
        guard let rt = Keychain.get("refreshToken") else {
            signedIn = false
            throw SyncError(message: "로그인이 필요합니다")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let enc = rt.addingPercentEncoding(withAllowedCharacters: allowed) ?? rt
        let url = URL(string: "https://securetoken.googleapis.com/v1/token?key=\(Config.apiKey)")!
        let (code, data) = try await http(
            url, method: "POST",
            body: Data("grant_type=refresh_token&refresh_token=\(enc)".utf8),
            headers: ["Content-Type": "application/x-www-form-urlencoded"]
        )
        guard code == 200,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = j["id_token"] as? String else {
            if code == 400 { Keychain.remove("refreshToken"); signedIn = false }
            throw SyncError(message: "로그인이 만료되었습니다. 다시 로그인하세요.")
        }
        if let newRT = j["refresh_token"] as? String { Keychain.set(newRT, for: "refreshToken") }
        idToken = id
        tokenExpiry = Date().addingTimeInterval(Double(j["expires_in"] as? String ?? "3600") ?? 3600)
        return id
    }

    // MARK: 동기화 실행

    /// pull: 웹에서 만든 기록도 내려받음 (마지막으로 받은 지 10분 이상 지났을 때만)
    /// manual: 사용자가 직접 누른 경우 Wi-Fi 전용 설정을 무시
    func sync(pull: Bool, manual: Bool) async {
        refreshPending()
        guard signedIn else { status = "로그인이 필요합니다"; return }
        guard online else { status = "오프라인 — 연결되면 자동으로 올립니다"; return }
        if wifiOnly && !onWiFi && !manual { status = "Wi-Fi에 연결되면 올립니다"; return }
        guard !busy else { return }

        busy = true
        ignoreWiFiRule = manual
        let box = BGBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: "imhere-sync") {
            UIApplication.shared.endBackgroundTask(box.id)
        }
        defer {
            busy = false
            ignoreWiFiRule = false
            UIApplication.shared.endBackgroundTask(box.id)
            box.id = .invalid
        }

        do {
            let token = try await validToken()
            for _ in 0..<10 {
                if try await push(token) == false { break }
            }
            if pull && (manual || Date().timeIntervalSince(lastPull) > 600) {
                try await pullRemote(token)
                lastPull = Date()
            }
            lastSync = Date()
            refreshPending()
            status = "동기화 완료 · " + Date().formatted(date: .omitted, time: .shortened)
        } catch {
            refreshPending()
            status = "실패: \(error.localizedDescription)"
        }
    }

    private var docBase: String {
        "projects/\(Config.projectId)/databases/(default)/documents/\(Config.collection)/"
    }

    private func fields(_ f: Footprint) -> [String: Any] {
        [
            "lat": ["doubleValue": f.lat],
            "lng": ["doubleValue": f.lng],
            "acc": ["integerValue": String(f.acc)],
            "t": ["integerValue": String(f.t)],
            "tag": ["stringValue": f.tag],
            "note": ["stringValue": f.note]
        ]
    }

    /// 쓰기와 삭제를 한 요청(commit)으로 묶어 보냅니다. 같은 문서 ID로 덮어쓰므로 재시도해도 중복되지 않습니다.
    /// 보낼 것이 있었으면 true.
    private func push(_ token: String) async throws -> Bool {
        let store = Store.shared
        let up = store.unsynced(limit: 400)
        let dels = Array(store.pendingDeletes.prefix(90))
        if up.isEmpty && dels.isEmpty { return false }

        var writes: [[String: Any]] = []
        for f in up {
            let doc: [String: Any] = ["name": docBase + f.uid.uuidString, "fields": fields(f)]
            writes.append(["update": doc])
        }
        for id in dels {
            writes.append(["delete": docBase + id])
        }
        let body = try JSONSerialization.data(withJSONObject: ["writes": writes])
        let url = URL(string: "https://firestore.googleapis.com/v1/projects/\(Config.projectId)/databases/(default)/documents:commit")!
        let (code, data) = try await http(url, method: "POST", body: body,
                                          headers: ["Authorization": "Bearer \(token)",
                                                    "Content-Type": "application/json"])
        guard code == 200 else { throw SyncError(message: apiMessage(data, code)) }

        store.markSynced(up)
        store.pendingDeletes = store.pendingDeletes.filter { !dels.contains($0) }
        return true
    }

    private func pullRemote(_ token: String) async throws {
        let store = Store.shared
        var known = store.existingRemoteIDs()
        var pageToken: String?
        var added = 0

        repeat {
            var comps = URLComponents(string: "https://firestore.googleapis.com/v1/projects/\(Config.projectId)/databases/(default)/documents/\(Config.collection)")!
            var items = [URLQueryItem(name: "pageSize", value: "300")]
            if let p = pageToken { items.append(URLQueryItem(name: "pageToken", value: p)) }
            comps.queryItems = items

            let (code, data) = try await http(comps.url!, method: "GET", body: nil,
                                              headers: ["Authorization": "Bearer \(token)"])
            guard code == 200,
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SyncError(message: apiMessage(data, code))
            }

            for d in (j["documents"] as? [[String: Any]]) ?? [] {
                guard let name = d["name"] as? String,
                      let id = name.split(separator: "/").last.map(String.init),
                      !known.contains(id),
                      let f = d["fields"] as? [String: Any],
                      let lat = num(f["lat"]), let lng = num(f["lng"]), let t = num(f["t"]) else { continue }
                store.insertRemote(
                    lat: lat, lng: lng, acc: Int(num(f["acc"]) ?? 0), t: Int64(t),
                    tag: str(f["tag"]) ?? "일반", note: str(f["note"]) ?? "", remoteID: id
                )
                known.insert(id)
                added += 1
            }
            pageToken = j["nextPageToken"] as? String
        } while pageToken != nil

        if added > 0 { store.save() }
    }

    // MARK: 유틸

    private func num(_ v: Any?) -> Double? {
        guard let m = v as? [String: Any] else { return nil }
        if let d = m["doubleValue"] as? Double { return d }
        if let s = m["integerValue"] as? String { return Double(s) }
        if let i = m["integerValue"] as? Int { return Double(i) }
        return nil
    }

    private func str(_ v: Any?) -> String? {
        (v as? [String: Any])?["stringValue"] as? String
    }

    private func apiMessage(_ data: Data, _ code: Int) -> String {
        if let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let e = j["error"] as? [String: Any],
           let m = e["message"] as? String { return m }
        return "HTTP \(code)"
    }

    private func http(_ url: URL, method: String, body: Data?,
                      headers: [String: String]) async throws -> (Int, Data) {
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = method
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let strict = wifiOnly && !ignoreWiFiRule
        req.allowsCellularAccess = !strict
        req.allowsExpensiveNetworkAccess = !strict
        let (data, resp) = try await URLSession.shared.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}
