import RoomyCore
import SwiftUI

/// The welcome sheet. On the first launch it has three pages: the welcome, the safety promise, and Full Disk Access
/// with Start scanning as the final call to action. Opened later from the sidebar or the disk overview, it shows only
/// the Full Disk Access page. Return moves on, the arrow keys move between pages, and Escape closes it.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let onboarding = model.onboarding
        VStack(spacing: Space.l) {
            ZStack {
                switch onboarding.page {
                case .welcome: WelcomePage()
                case .safety: SafetyPage()
                case .access: AccessPage()
                }
            }
            .id(onboarding.page)
            .transition(pageTransition(forward: onboarding.movingForward))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            if !onboarding.isAccessOnly {
                PageDots(page: onboarding.page)
            }
            footer(onboarding)
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.xl)
        // At least 500 points tall, and taller when a translation needs the room, so no page is cut off.
        .frame(width: 520)
        .frame(minHeight: 500)
        .fixedSize(horizontal: false, vertical: true)
        .motion(Motion.spring, value: onboarding.page)
        .onChange(of: onboarding.page) { _, page in
            AccessibilityNotification.Announcement(page.title).post()
        }
        .onKeyPress(.leftArrow) {
            guard !onboarding.isAccessOnly else { return .ignored }
            onboarding.back()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard !onboarding.isAccessOnly else { return .ignored }
            onboarding.next()
            return .handled
        }
    }

    /// The page slides in from the side it moves toward and fades, or only fades with Reduce Motion.
    private func pageTransition(forward: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    @ViewBuilder
    private func footer(_ onboarding: OnboardingModel) -> some View {
        HStack {
            if onboarding.isAccessOnly {
                Button("Continue Without") { model.dismissOnboarding() }
            } else if onboarding.canGoBack {
                Button("Back") { onboarding.back() }
            }
            Spacer()
            if onboarding.isAccessOnly {
                if model.hasFullDiskAccess {
                    Button("Done") { model.dismissOnboarding() }
                        .buttonStyle(.primaryAction(.scan))
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Open Privacy Settings") { model.openFullDiskAccessSettings() }
                        .buttonStyle(.primaryAction(.scan))
                        .keyboardShortcut(.defaultAction)
                }
            } else if onboarding.isLastPage {
                if !model.hasFullDiskAccess {
                    Button("Open Privacy Settings") { model.openFullDiskAccessSettings() }
                }
                Button("Start scanning") { model.startScanningFromWelcome() }
                    .buttonStyle(.primaryAction(.scan))
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Continue") { onboarding.next() }
                    .buttonStyle(.primaryAction(.scan))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
        .background {
            // Escape closes the sheet from any page. The button is hidden and kept out of VoiceOver.
            Button("Continue Without") { model.dismissOnboarding() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

extension OnboardingModel.Page {
    /// The page's heading, also read out by VoiceOver when the page changes.
    var title: String {
        switch self {
        case .welcome: return String(localized: "Welcome to RoomyDisk")
        case .safety: return String(localized: "Built to keep your files safe")
        case .access: return String(localized: "Let RoomyDisk see your whole disk")
        }
    }
}

/// The dots under the pages. One element for VoiceOver, with the page's place as its value.
private struct PageDots: View {
    let page: OnboardingModel.Page

    var body: some View {
        HStack(spacing: 8) {
            ForEach(OnboardingModel.Page.allCases, id: \.self) { item in
                Capsule()
                    .fill(item == page ? Color.accentColor : Color.primary.opacity(0.2))
                    .frame(width: item == page ? 20 : 7, height: 7)
            }
        }
        .motion(Motion.quick, value: page)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Pages"))
        .accessibilityValue(Text(String(format: NSLocalizedString("Page %lld of %lld", comment: ""),
                                        page.rawValue + 1, OnboardingModel.pageCount)))
    }
}

/// The app icon on the welcome page: it bobs gently on a soft coloured glow that breathes with it. Still with Reduce
/// Motion.
private struct FloatingIcon: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let icon: NSImage

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let time = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            let wave = sin(time * 2 * .pi / 3.2)
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Color.accentColor.opacity(0.35), .clear],
                                         center: .center, startRadius: 10, endRadius: 110))
                    .frame(width: 220, height: 220)
                    .scaleEffect(1 + 0.05 * wave)
                    .blur(radius: 8)
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 112, height: 112)
                    .shadow(color: .black.opacity(0.18 + 0.04 * wave), radius: 14 - 2 * wave, y: 7 - 2 * wave)
                    .offset(y: -4 * wave)
            }
            .frame(width: 112, height: 112)
        }
    }
}

/// Page 1: the app icon, a name and what the app is for.
private struct WelcomePage: View {
    var body: some View {
        VStack(spacing: Space.l) {
            Spacer(minLength: 0)
            if let icon = NSApp.applicationIconImage {
                FloatingIcon(icon: icon)
                    .entrance(offset: 0, scale: 0.75)
                    .accessibilityHidden(true)
            }
            VStack(spacing: Space.s) {
                Text("Welcome to RoomyDisk")
                    .font(Typo.heroTitle)
                    .accessibilityAddTraits(.isHeader)
                Text("See what fills your disk, then free up space safely.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("RoomyDisk finds the big files, old downloads and leftover junk, and lets you clear them in a few clicks.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 400)
            .entrance(index: 1, offset: 10)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Page 2: four promises, each row arriving after the one above it.
private struct SafetyPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Built to keep your files safe")
                    .font(Typo.sheetTitle)
                    .accessibilityAddTraits(.isHeader)
                Text("Four promises RoomyDisk keeps every time.")
                    .foregroundStyle(.secondary)
            }
            .entrance(offset: 10)
            VStack(alignment: .leading, spacing: Space.l) {
                PromiseRow(index: 0, symbol: "trash", color: FileCategory.folder.color,
                           title: String(localized: "Only the Trash"),
                           detail: String(localized: "Nothing is deleted for good. Anything you remove goes to the Trash, so you can put it back."))
                PromiseRow(index: 1, symbol: "lock.shield", color: FileCategory.image.color,
                           title: String(localized: "System files stay put"),
                           detail: String(localized: "RoomyDisk never touches macOS system files, or the inside of your Photos library."))
                PromiseRow(index: 2, symbol: "hand.raised", color: FileCategory.archive.color,
                           title: String(localized: "It asks first"),
                           detail: String(localized: "Anything risky is unticked and marked Review first, so you decide before anything moves."))
                PromiseRow(index: 3, symbol: "house", color: FileCategory.application.color,
                           title: String(localized: "Everything stays on your Mac"),
                           detail: String(localized: "RoomyDisk reads only file names and sizes. Nothing is sent anywhere."))
            }
            .padding(.top, Space.xs)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One promise on the safety page: a symbol, a short title and a sentence. It slides in, then its symbol bounces.
private struct PromiseRow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let index: Int
    let symbol: String
    let color: Color
    let title: String
    let detail: String
    @State private var shown = false
    @State private var bounces = 0

    var body: some View {
        HStack(alignment: .top, spacing: Space.m) {
            IconTile(symbol: symbol, gradient: .tile(color), size: 34)
                .symbolEffect(.bounce, options: .nonRepeating, value: bounces)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .opacity(shown ? 1 : 0)
        .offset(x: shown || reduceMotion ? 0 : -12)
        .accessibilityElement(children: .combine)
        .onAppear {
            guard !shown else { return }
            guard !reduceMotion else {
                shown = true
                return
            }
            withAnimation(Motion.spring.delay(Double(index) * 0.22)) { shown = true }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(0.22 * Double(index) + 0.4))
                bounces += 1
            }
        }
    }
}

/// Page 3, and the whole sheet when opened later: Full Disk Access, with a live green check once it is granted.
private struct AccessPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Image(systemName: model.hasFullDiskAccess ? "lock.open.fill" : "lock.shield")
                .font(.system(size: 40))
                .foregroundStyle(model.hasFullDiskAccess ? Color.green : Color.accentColor)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: model.hasFullDiskAccess)
                .entrance(offset: 0, scale: 0.6)
                .accessibilityHidden(true)
            Text("Let RoomyDisk see your whole disk")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .entrance(index: 1, offset: 10)
            Text("macOS hides some folders, such as Mail, Messages and parts of Library, unless an app has Full Disk Access. Without it, RoomyDisk still works, but those folders show as locked and are not counted.")
                .fixedSize(horizontal: false, vertical: true)
                .entrance(index: 2, offset: 10)
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Click Open Privacy Settings.")
                Text("2. Turn on RoomyDisk in the Full Disk Access list. If it is missing, click + and choose RoomyDisk.")
                Text("3. Come back here. RoomyDisk checks again when you return.")
            }
            .foregroundStyle(.secondary)
            .entrance(index: 3, offset: 10)
            if model.hasFullDiskAccess {
                Label("Full Disk Access is on, so RoomyDisk can see the whole disk.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
            Text("RoomyDisk only reads file names and sizes. Nothing leaves your Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .entrance(index: 4, offset: 10)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .motion(Motion.spring, value: model.hasFullDiskAccess)
    }
}
