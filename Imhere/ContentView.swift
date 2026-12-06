import SwiftUI
import SwiftData
import MapKit

struct ContentView: View {
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TabView {
            MapScreen()
                .tabItem { Label("지도", systemImage: "map") }
            ListScreen()
                .tabItem { Label("기록", systemImage: "list.bullet") }
            SettingsScreen()
                .tabItem { Label("설정", systemImage: "gearshape") }
        }
        .onChange(of: phase) { _, new in
            if new == .active {
                Task { await SyncManager.shared.sync(pull: true, manual: false) }
            }
        }
        .task { SyncManager.shared.refreshPending() }
    }
}

// MARK: - 색상 (최근 = 노랑 → 오래됨 = 진한 보라, 웹 앱과 같은 viridis 계열)

func ageColor(_ f: Double) -> Color {
    let stops: [(Double, Double, Double)] = [
        (253, 231, 37), (94, 201, 98), (33, 145, 140), (59, 82, 139), (68, 1, 84)
    ]
    let x = min(max(f, 0), 1) * Double(stops.count - 1)
    let i = min(stops.count - 2, Int(x))
    let t = x - Double(i)
    let a = stops[i], b = stops[i + 1]
    return Color(red: (a.0 + (b.0 - a.0) * t) / 255,
                 green: (a.1 + (b.1 - a.1) * t) / 255,
                 blue: (a.2 + (b.2 - a.2) * t) / 255)
}

struct PinView: View {
    let n: Int
    let f: Double
    var body: some View {
        Text("\(n)")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(f < 0.45 ? Color.black : Color.white)
            .frame(width: 26, height: 26)
            .background(ageColor(f), in: Circle())
            .overlay(Circle().stroke(Color.black.opacity(0.5), lineWidth: 1))
    }
}

enum RangeFilter: String, CaseIterable, Identifiable {
    case today, week, month, all
    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "오늘"
        case .week: return "7일"
        case .month: return "30일"
        case .all: return "전체"
        }
    }

    var since: Date? {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        switch self {
        case .today: return start
        case .week: return cal.date(byAdding: .day, value: -6, to: start)
        case .month: return cal.date(byAdding: .day, value: -29, to: start)
        case .all: return nil
        }
    }
}

// MARK: - 지도

struct MapScreen: View {
    @Query(sort: \Footprint.t) private var all: [Footprint]
    @ObservedObject private var loc = LocationService.shared

    @State private var range: RangeFilter = .week
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var selected: Footprint?
    @State private var note = ""

    private var items: [Footprint] {
        guard let s = range.since else { return all }
        return all.filter { $0.date >= s }
    }

    var body: some View {
        // 핀이 너무 많으면 느려지므로 최근 300건만 핀으로 그립니다. (선은 전체)
        let shown = Array(items.suffix(300))
        let last = max(shown.count - 1, 1)

        Map(position: $camera) {
            UserAnnotation()
            if items.count > 1 {
                MapPolyline(coordinates: items.map { $0.coordinate })
                    .stroke(Color.gray.opacity(0.55), style: StrokeStyle(lineWidth: 3, dash: [2, 6]))
            }
            ForEach(Array(shown.enumerated()), id: \.element.persistentModelID) { item in
                let frac = shown.count < 2 ? 0 : 1 - Double(item.offset) / Double(last)
                Annotation("", coordinate: item.element.coordinate, anchor: .center) {
                    Button { selected = item.element } label: {
                        PinView(n: item.offset + 1, f: frac)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .mapControls {
            MapUserLocationButton()
            MapCompass()
            MapScaleView()
        }
        .safeAreaInset(edge: .top) {
            Picker("기간", selection: $range) {
                ForEach(RangeFilter.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(8)
            .background(.ultraThinMaterial)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                HStack {
                    TextField("메모 (선택)", text: $note)
                        .textFieldStyle(.roundedBorder)
                    Button("현재 위치 기록") {
                        loc.recordNow(note: note)
                        note = ""
                    }
                    .buttonStyle(.borderedProminent)
                }
                Text("\(items.count)건 · \(loc.lastEvent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(.ultraThinMaterial)
        }
        .onChange(of: range) { _, _ in camera = .automatic }
        .sheet(item: $selected) { r in
            DetailSheet(r) {
                let target = r
                selected = nil
                Store.shared.delete([target])
            }
        }
    }
}

struct DetailSheet: View {
    private let rows: [(String, String)]
    private let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    // 삭제 후 화면이 다시 그려져도 안전하도록 값만 복사해 둡니다.
    init(_ r: Footprint, onDelete: @escaping () -> Void) {
        var list: [(String, String)] = [
            ("시각", r.date.formatted(date: .complete, time: .standard)),
            ("분류", r.tag),
            ("위치", String(format: "%.5f, %.5f", r.lat, r.lng)),
            ("정확도", "±\(r.acc) m")
        ]
        if !r.note.isEmpty { list.append(("메모", r.note)) }
        rows = list
        self.onDelete = onDelete
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(rows, id: \.0) { row in
                    LabeledContent(row.0, value: row.1)
                }
                Button("이 기록 삭제", role: .destructive) {
                    onDelete()
                    dismiss()
                }
            }
            .navigationTitle("기록")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }
}

// MARK: - 기록 목록 (여러 건 선택 삭제)

struct ListScreen: View {
    @Query(sort: \Footprint.t, order: .reverse) private var all: [Footprint]
    @State private var selection = Set<PersistentIdentifier>()
    @State private var editMode: EditMode = .inactive
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            List(selection: $selection) {
                ForEach(all) { r in
                    FootprintRow(r: r)
                }
                .onDelete { offsets in
                    Store.shared.delete(offsets.map { all[$0] })
                }
            }
            .overlay {
                if all.isEmpty {
                    ContentUnavailableView("기록이 없습니다",
                                           systemImage: "mappin.slash",
                                           description: Text("설정에서 백그라운드 기록을 켜거나 지도에서 직접 기록하세요."))
                }
            }
            .navigationTitle("기록 \(all.count)건")
            .environment(\.editMode, $editMode)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if editMode.isEditing {
                        Button(selection.count == all.count && !all.isEmpty ? "전체 해제" : "전체 선택") {
                            if selection.count == all.count {
                                selection.removeAll()
                            } else {
                                selection = Set(all.map { $0.persistentModelID })
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { EditButton() }
                ToolbarItem(placement: .bottomBar) {
                    if editMode.isEditing {
                        Button("선택한 \(selection.count)건 삭제", role: .destructive) { confirm = true }
                            .disabled(selection.isEmpty)
                    }
                }
            }
            .confirmationDialog("선택한 \(selection.count)건을 삭제할까요?\n삭제한 기록은 되돌릴 수 없습니다.",
                                isPresented: $confirm, titleVisibility: .visible) {
                Button("삭제", role: .destructive) {
                    let targets = all.filter { selection.contains($0.persistentModelID) }
                    selection.removeAll()
                    Store.shared.delete(targets)
                }
            }
        }
    }
}

struct FootprintRow: View {
    let r: Footprint
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(r.note.isEmpty ? "기록" : r.note)
                Text(r.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: r.synced ? "icloud.fill" : "icloud.slash")
                .foregroundStyle(r.synced ? Color.green : Color.secondary)
        }
    }
}

// MARK: - 설정

struct SettingsScreen: View {
    @ObservedObject private var loc = LocationService.shared
    @ObservedObject private var sync = SyncManager.shared
    @Environment(\.openURL) private var openURL
    @State private var password = ""
    @FocusState private var focus: Bool

    private var authText: String {
        switch loc.auth {
        case .authorizedAlways: return "항상 허용"
        case .authorizedWhenInUse: return "앱 사용 중에만 (백그라운드 불가)"
        case .denied: return "거부됨"
        case .restricted: return "제한됨"
        default: return "아직 선택 안 함"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("백그라운드 기록") {
                    Toggle("위치 기록 켜기", isOn: $loc.enabled)
                    Picker("방식", selection: $loc.mode) {
                        ForEach(TrackMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(loc.mode.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if loc.mode != .saver {
                        HStack {
                            Text(loc.mode == .balanced ? "이만큼 벗어나면 기록" : "이만큼 움직이면 기록")
                            Spacer()
                            TextField("200", value: $loc.distance, format: .number)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 70)
                                .focused($focus)
                            Text("m")
                        }
                        Stepper("거리 조절", value: $loc.distance, in: 50...5000, step: 50)
                        if loc.mode == .balanced {
                            Text("감시 영역은 iOS 제한으로 최소 약 100m입니다.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if loc.mode == .precise && loc.effective != .precise {
                        Text("지금은 '균형'으로 동작합니다. (저전력 모드이거나 Background Modes > Location updates 설정이 없음)")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    Text("마지막: \(loc.lastEvent)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("권한") {
                    LabeledContent("위치 권한", value: authText)
                    if loc.auth != .authorizedAlways {
                        Button("설정에서 '항상'으로 바꾸기") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                    Text("설정 > 위치 서비스 > 이 앱: '항상' + '정확한 위치' 켜기")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("클라우드 (Firebase)") {
                    if sync.signedIn {
                        LabeledContent("상태", value: sync.status)
                        LabeledContent("올리기 대기", value: "\(sync.pending)건")
                        Toggle("Wi-Fi에서만 올리기 (배터리 절약)", isOn: $sync.wifiOnly)
                        Button(sync.busy ? "동기화 중…" : "지금 동기화") {
                            Task { await sync.sync(pull: true, manual: true) }
                        }
                        .disabled(sync.busy)
                        Button("로그아웃", role: .destructive) { sync.signOut() }
                    } else {
                        SecureField("웹 앱과 같은 비밀번호", text: $password)
                        Button("로그인") {
                            let pw = password
                            password = ""
                            Task {
                                if await sync.signIn(password: pw) {
                                    await sync.sync(pull: true, manual: true)
                                }
                            }
                        }
                        .disabled(password.isEmpty)
                        if !sync.status.isEmpty {
                            Text(sync.status).font(.footnote).foregroundStyle(.secondary)
                        }
                        Text("로그인하지 않아도 기록은 이 기기에 계속 저장됩니다.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("배터리를 아끼는 방법") {
                    Text("• 평소에는 '균형' 또는 '절전'을 쓰세요. '정밀'은 이동하는 동안만 켜는 것을 권합니다.")
                    Text("• 기록은 기기에 먼저 저장하고, 20분 이상 지났거나 30건 이상 쌓였을 때 한 번에 올립니다.")
                    Text("• 움직이지 않으면 위치를 확인하지 않습니다. 제자리에서는 배터리를 쓰지 않습니다.")
                    Text("• 앱 전환 화면에서 앱을 위로 밀어 종료하지 마세요. iOS가 다시 깨우지 않을 수 있습니다.")
                }
                .font(.footnote)
            }
            .navigationTitle("설정")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("완료") { focus = false }
                }
            }
            .onChange(of: focus) { _, now in
                if !now { loc.reapply() }
            }
            .onChange(of: loc.distance) { _, _ in
                if !focus { loc.reapply() }
            }
        }
    }
}
