import Foundation
import XCTest

/// The unit-test bundle's principal class (`NSPrincipalClass`), created once
/// before the first case runs. It puts the app's defaults back after every
/// case.
///
/// TesseraTests runs inside the app, so a case that sets an
/// `AppearancePreferences` value (whose `didSet` persists it) writes the app's
/// real defaults domain. The UI lanes run next on the same simulator and read
/// it: a leaked Files destination of "cwd" made the upload sheet skip its
/// background confirmation, and a leaked dark mode or solid chrome changes
/// every screenshot. Restoring after each case, not only at the end, keeps a
/// crash mid-run (xcodebuild restarts the bundle in a new process, which
/// snapshots whatever it finds) from carrying more than one case's writes.
@objc(HostedDefaultsGuard)
final class HostedDefaultsGuard: NSObject, XCTestObservation {
    private let domain = Bundle.main.bundleIdentifier
    private var saved: NSDictionary?

    override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testBundleWillStart(_ testBundle: Bundle) {
        guard let domain else { return }
        saved = (UserDefaults.standard.persistentDomain(forName: domain) ?? [:]) as NSDictionary
    }

    func testCaseDidFinish(_ testCase: XCTestCase) { restore() }

    func testBundleDidFinish(_ testBundle: Bundle) {
        restore()
        UserDefaults.standard.synchronize()
    }

    private func restore() {
        guard let domain, let saved else { return }
        let current = (UserDefaults.standard.persistentDomain(forName: domain) ?? [:]) as NSDictionary
        guard current != saved else { return }
        UserDefaults.standard.setPersistentDomain(saved as? [String: Any] ?? [:], forName: domain)
    }
}
