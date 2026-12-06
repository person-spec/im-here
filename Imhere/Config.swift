import Foundation

/// 웹 앱(index.html)과 같은 Firebase 프로젝트를 사용합니다.
/// 웹 앱과 동일한 이메일/비밀번호 계정으로 로그인하므로 Firestore 규칙은 그대로 둬도 됩니다.
enum Config {
    static let apiKey = "AIzaSyDPJkZqRWmvNSir18ALy5QJHxBjdA971tk"
    static let projectId = "imhere-bc295"
    static let ownerEmail = "owner@imhere.app"
    static let collection = "footprints"
}
