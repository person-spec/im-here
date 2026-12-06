import SwiftUI
import UIKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 위치 이벤트(방문/큰 이동/영역 이탈)로 앱이 백그라운드에서 다시 켜졌을 때,
        // 화면이 없어도 바로 위치 수신을 재개하도록 여기서 먼저 만들어 둡니다.
        _ = LocationService.shared
        return true
    }
}

@main
struct ImhereApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .modelContainer(Store.shared.container)
    }
}
