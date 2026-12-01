import Foundation
import Observation

/// The welcome sheet's page state. On the very first launch it walks through three pages: the welcome, the safety
/// promise and Full Disk Access (with the Start scanning button). Later, the sidebar and the disk overview open only
/// the Full Disk Access page. Kept apart from the view so the flow test can drive it without clicking.
@MainActor
@Observable
final class OnboardingModel {
    /// The first-launch welcome, or the Full Disk Access page on its own.
    enum Mode: Equatable {
        case firstRun
        case accessOnly
    }

    /// The pages of the first-launch welcome, in order.
    enum Page: Int, CaseIterable {
        case welcome
        case safety
        case access
    }

    /// Set once the welcome has been closed, so it is shown only on the very first launch.
    static let welcomeSeenKey = "welcomeSeen"
    /// Set once the Full Disk Access page has been closed, so later launches do not show it again while access is off.
    static let dismissedKey = "onboardingDismissed"
    /// Set once the welcome has reached its Full Disk Access page, so a relaunch that Full Disk Access causes
    /// brings the welcome back on that page.
    static let reachedAccessKey = "welcomeReachedAccess"

    static var pageCount: Int { Page.allCases.count }

    private(set) var mode: Mode = .firstRun
    private(set) var page: Page = .welcome
    /// True when the last move went forward, so the page slides in from the right; false when it went back.
    private(set) var movingForward = true

    var isAccessOnly: Bool { mode == .accessOnly }
    var canGoBack: Bool { mode == .firstRun && page != .welcome }
    var isLastPage: Bool { page == .access }
    /// The page's place from 1, as read out and shown in the page dots.
    var pageNumber: Int { page.rawValue + 1 }

    /// Starts the sheet: the welcome from its first page, or only the Full Disk Access page.
    func open(_ mode: Mode) {
        self.mode = mode
        movingForward = true
        page = mode == .accessOnly ? .access : .welcome
    }

    /// Moves to the next page of the welcome. Does nothing on the last page or in access-only mode.
    func next() {
        guard mode == .firstRun, let next = Page(rawValue: page.rawValue + 1) else { return }
        move(to: next)
    }

    /// Moves to the previous page of the welcome, when there is one.
    func back() {
        guard canGoBack, let previous = Page(rawValue: page.rawValue - 1) else { return }
        move(to: previous)
    }

    /// Jumps to `target` in the welcome. Does nothing in access-only mode.
    func go(to target: Page) {
        guard mode == .firstRun, target != page else { return }
        move(to: target)
    }

    private func move(to target: Page) {
        movingForward = target.rawValue > page.rawValue
        page = target
        if target == .access, mode == .firstRun { AppEnvironment.defaults.set(true, forKey: Self.reachedAccessKey) }
    }
}
