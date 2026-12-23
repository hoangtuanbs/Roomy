import RoomyCore
import SwiftUI

/// One hunter's card: what it looks for, how much it found, and its items when opened.
struct HunterCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let hunter: SpaceHuntersModel.Hunter
    let index: Int

    var body: some View {
        let hunters = model.spaceHunters
        let state = hunters.state(hunter)
        let isEmpty = hunters.isEmpty(hunter)
        let isExpanded = hunters.expanded.contains(hunter) && !isEmpty
        // Chat attachments are ticked per conversation, so the card has no box for them.
        let canTick = hunter != .chats && !hunters.removable(hunter).isEmpty

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                SelectionBox(state: state, color: hunter.color, name: hunter.title) {
                    withAnimation(Motion.quick.unless(reduceMotion)) {
                        hunters.setAll(hunter, selected: state != .all)
                    }
                }
                .padding(.top, 8)
                .opacity(canTick ? 1 : 0)
                .disabled(!canTick)

                ZStack {
                    Circle().fill(hunter.color.gradient)
                    Image(systemName: hunter.symbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 34, height: 34)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(hunter.title).font(.headline)
                        if (hunter == .downloads || hunter == .photos || hunter == .chats) && !isEmpty {
                            Badge(text: "Review first", color: .orange)
                        }
                        if hunter == .libraries && !isEmpty {
                            Badge(text: "Look only", color: .secondary)
                        }
                        if (hunter == .backups || hunter == .chats) && hunters.needsAccess(hunter) {
                            Badge(text: "Needs Full Disk Access", color: .orange)
                        }
                    }
                    // An empty card stays short, so the cards that found something stand out.
                    Text(isEmpty ? hunter.emptyNote : hunter.explanation)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 12)

                VStack(alignment: .trailing, spacing: 3) {
                    CountingBytes(hunters.foundBytes(hunter))
                        .font(.title3.weight(.semibold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                .animation(Motion.quick.unless(reduceMotion), value: hunters.selectedBytes(hunter))
                .accessibilityElement(children: .combine)

                Button {
                    guard !isEmpty else { return }
                    withAnimation(Motion.spring.unless(reduceMotion)) { hunters.toggleExpanded(hunter) }
                } label: {
                    Image(systemName: isEmpty ? "checkmark.circle" : "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .padding(.top, 8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? String(localized: "Hide the items") : String(localized: "Show the items"))
                .accessibilityHidden(isEmpty)
            }
            .padding(isEmpty ? 10 : 14)
            .contentShape(Rectangle())
            .onTapGesture {
                guard !isEmpty else { return }
                withAnimation(Motion.spring.unless(reduceMotion)) { hunters.toggleExpanded(hunter) }
            }

            if isExpanded {
                Divider().padding(.horizontal, 14)
                Group {
                    switch hunter {
                    case .backups: BackupsList()
                    case .downloads: DownloadsList()
                    case .mail: MailList()
                    case .photos: PhotoGroupsList()
                    case .chats: ChatsList()
                    case .videos: VideoGroupsList()
                    case .libraries: LibrariesList()
                    }
                }
                .padding(.vertical, 6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.card))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(state == .none ? Color.primary.opacity(0.08) : hunter.color.opacity(0.55), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .entrance(index: index)
    }

    private var subtitle: String {
        let hunters = model.spaceHunters
        if hunters.isEmpty(hunter) { return String(localized: "Nothing found") }
        if hunters.needsAccess(hunter) { return String(localized: "Could not look") }
        let selected = hunters.selectedBytes(hunter)
        switch hunter {
        case .chats:
            let count = hunters.conversations.count
            return selected > 0 ? String(format: String(localized: "%@ ticked"), selected.bytes)
                : String(format: String(localized: "%lld %@"), count, Plural.word(count, "conversation", "conversations"))
        case .videos:
            if selected > 0 { return String(format: String(localized: "%@ ticked"), selected.bytes) }
            return String(format: String(localized: "%@ can be freed"), hunters.freeableBytes(hunter).bytes)
        case .libraries:
            return String(localized: "Found here, removed in each app")
        case .backups:
            return selected > 0 ? String(format: String(localized: "%@ ticked"), selected.bytes) : String(format: String(localized: "%lld %@"), hunters.backups.count, Plural.word(hunters.backups.count, "backup", "backups"))
        case .downloads:
            return selected > 0 ? String(format: String(localized: "%@ ticked"), selected.bytes) : String(format: String(localized: "%lld unused %@"), hunters.downloads.count, Plural.word(hunters.downloads.count, "item", "items"))
        case .mail:
            return selected > 0 ? String(format: String(localized: "%@ ticked"), selected.bytes) : String(format: String(localized: "%@ only in Mail"), hunters.mail.storeBytes.bytes)
        case .photos:
            return selected > 0 ? String(format: String(localized: "%@ ticked"), selected.bytes) : String(format: String(localized: "%lld %@ · can be freed"), hunters.photoGroups.count, Plural.word(hunters.photoGroups.count, "group", "groups"))
        }
    }
}

/// How many rows a card shows before "and N more".
private let shownRows = 100

/// A row with a tick box, an icon, a name and details, badges, the size and buttons to look at the item.
private struct HunterRow<Icon: View, Badges: View>: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let path: String
    let title: String
    let detail: String
    let bytes: Int64
    var color: Color = .accentColor
    var tickable = true
    var quickLook = true
    @ViewBuilder var icon: () -> Icon
    @ViewBuilder var badges: () -> Badges
    @State private var hovering = false

    var body: some View {
        let hunters = model.spaceHunters
        let ticked = hunters.selected.contains(path)
        HStack(spacing: 10) {
            if tickable {
                SelectionBox(state: ticked ? .all : .none, color: color, name: title) {
                    withAnimation(Motion.quick.unless(reduceMotion)) { hunters.toggle(path) }
                }
            }
            icon()
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    badges()
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Text(bytes.bytes)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if quickLook {
                Button { hunters.quickLook(path) } label: { Image(systemName: "eye") }
                    .buttonStyle(.borderless)
                    .help("Quick Look")
                    .accessibilityLabel(String(localized: "Quick Look"))
            }
            Button { hunters.reveal(path) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel(String(localized: "Show in Finder"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(hovering ? Color.primary.opacity(0.04) : Color.clear)
        .contentShape(Rectangle())
        .onHover { inside in withAnimation(Motion.hover.unless(reduceMotion)) { hovering = inside } }
        .contextMenu {
            if quickLook { Button("Quick Look") { hunters.quickLook(path) } }
            Button("Show in Finder") { hunters.reveal(path) }
        }
    }
}

private struct MoreRows: View {
    let count: Int

    var body: some View {
        if count > shownRows {
            Text("and \(count - shownRows) more")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(8)
        }
    }
}

// MARK: Backups

private struct BackupsList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hunters = model.spaceHunters
        if hunters.backupsNeedAccess {
            AccessPrompt(title: String(localized: "RoomyDisk needs Full Disk Access to see device backups"),
                         message: String(localized: "macOS protects the folder Finder keeps backups in. Turn on Full Disk Access for RoomyDisk, then hunt again."))
        } else {
            let newest = BackupRules.newestPerDevice(hunters.backups)
            let suggested = BackupRules.preselected(hunters.backups)
            VStack(spacing: 0) {
                ForEach(hunters.backups.prefix(shownRows)) { backup in
                    HunterRow(path: backup.path, title: backup.deviceName, detail: detail(backup), bytes: backup.bytes,
                              color: SpaceHuntersModel.Hunter.backups.color, quickLook: false) {
                        Image(systemName: backup.isIPad ? "ipad" : "iphone")
                            .font(.system(size: 18))
                            .foregroundStyle(SpaceHuntersModel.Hunter.backups.color)
                            .frame(width: 28)
                            .accessibilityHidden(true)
                    } badges: {
                        if newest.contains(backup.path) {
                            Badge(text: "Latest", color: .green)
                        } else if !suggested.contains(backup.path) {
                            Badge(text: "Review first", color: .orange)
                        }
                        if backup.info.isEncrypted == true {
                            Badge(text: "Encrypted", color: .blue)
                        }
                    }
                }
                MoreRows(count: hunters.backups.count)
            }
        }
    }

    private func detail(_ backup: DeviceBackup) -> String {
        var parts: [String] = []
        if let type = backup.info.productType { parts.append(type) }
        if let version = backup.info.osVersion { parts.append((backup.isIPad ? String(localized: "iPadOS ") : String(localized: "iOS ")) + version) }
        parts.append(String(localized: "backed up ") + backup.date.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }
}

/// Shown when a folder could not be read.
private struct AccessPrompt: View {
    @Environment(AppModel.self) private var model
    let title: String
    let message: String

    var body: some View {
        let hunters = model.spaceHunters
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .font(.system(size: 22))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Show Me How…") { hunters.onShowAccessHelp?() }
                    Button("Open Privacy Settings") { hunters.openFullDiskAccessSettings() }
                }
            }
            Spacer()
        }
        .padding(14)
    }
}

// MARK: Downloads

private struct DownloadsList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hunters = model.spaceHunters
        VStack(spacing: 0) {
            ForEach(hunters.downloads.prefix(shownRows)) { item in
                HunterRow(path: item.path, title: item.name,
                          detail: String(localized: "Last used ") + item.lastActivity.formatted(.relative(presentation: .named)),
                          bytes: item.bytes, color: SpaceHuntersModel.Hunter.downloads.color) {
                    FileThumbnail(path: item.path, size: 28)
                } badges: {
                    EmptyView()
                }
            }
            MoreRows(count: hunters.downloads.count)
        }
    }
}

// MARK: Mail

private struct MailList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hunters = model.spaceHunters
        let places = MailLocations(homePath: hunters.home)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "tray.full.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(SpaceHuntersModel.Hunter.mail.color)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("Attachments in Mail")
                        Badge(text: "Look only", color: .secondary)
                    }
                    Text(hunters.mail.storeReadable
                         ? "Mail keeps these next to its index, so removing them in Finder could damage Mail. In Mail, select messages and choose Message > Remove Attachments, or delete the messages you don't need."
                         : "RoomyDisk needs Full Disk Access to measure Mail's attachments.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Open Mail") { hunters.openMail() }
                        Button("Open in Finder") { hunters.openFolder(places.storeFolder) }
                    }
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                Spacer(minLength: 8)
                Text(hunters.mail.storeReadable ? hunters.mail.storeBytes.bytes : "–")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            if !hunters.mail.downloads.isEmpty {
                Text("Opened attachments (Mail Downloads)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                ForEach(hunters.mail.downloads.prefix(shownRows)) { item in
                    HunterRow(path: item.path, title: item.name,
                              detail: String(localized: "Opened ") + item.modified.formatted(.relative(presentation: .named)),
                              bytes: item.bytes, color: SpaceHuntersModel.Hunter.mail.color) {
                        FileThumbnail(path: item.path, size: 28)
                    } badges: {
                        Badge(text: "Review first", color: .orange)
                    }
                }
                MoreRows(count: hunters.mail.downloads.count)
            }
        }
    }
}

// MARK: Messages and chats

/// The chat apps that are installed, each with its own safety note and conversations.
private struct ChatsList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hunters = model.spaceHunters
        VStack(spacing: 0) {
            ForEach(Array(hunters.chatResults.enumerated()), id: \.element.id) { index, result in
                ChatAppSection(result: result)
                    .entrance(index: index, offset: 8)
            }
        }
    }
}

private struct ChatAppSection: View {
    let result: ChatAppResult

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(result.app.name)
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.top, 8)
            Text(result.app.safetyNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
            switch result.state {
            case .noAccess:
                AccessPrompt(title: String(format: String(localized: "RoomyDisk needs Full Disk Access to see %@ files"), result.app.name),
                             message: String(localized: "macOS protects the storage of chat apps. Turn on Full Disk Access for RoomyDisk, then hunt again."))
            case .found(let conversations) where conversations.isEmpty:
                Text(String(format: String(localized: "No big attachments in %@."), result.app.name))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
            case .found(let conversations):
                VStack(spacing: 0) {
                    ForEach(conversations.prefix(shownRows)) { conversation in
                        ConversationRow(conversation: conversation)
                    }
                    MoreRows(count: conversations.count)
                }
            case .notInstalled:
                EmptyView()
            }
        }
        .padding(.bottom, 4)
    }
}

/// One chat: a box that ticks all its files, its name, how many files and how big they are. Opened, it lists its
/// biggest files, each unticked.
private struct ConversationRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let conversation: ChatConversation

    var body: some View {
        let hunters = model.spaceHunters
        let isOpen = hunters.expandedConversations.contains(conversation.id)
        let color = SpaceHuntersModel.Hunter.chats.color
        let count = conversation.attachments.count
        let state = hunters.conversationState(conversation)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                SelectionBox(state: state, color: color, name: conversation.name) {
                    withAnimation(Motion.quick.unless(reduceMotion)) {
                        hunters.setConversation(conversation, selected: state != .all)
                    }
                }
                Button {
                    withAnimation(Motion.spring.unless(reduceMotion)) { hunters.toggleConversation(conversation.id) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "bubble.left.and.bubble.right.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(color)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(color.opacity(0.16)))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(conversation.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(String(format: String(localized: "%lld %@"), count, Plural.word(count, "file", "files")))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                        }
                        Spacer(minLength: 8)
                        Text(conversation.totalBytes.bytes)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(isOpen ? String(localized: "Hide the items") : String(localized: "Show the items"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)

            if isOpen {
                VStack(spacing: 0) {
                    ForEach(conversation.attachments.prefix(shownRows)) { attachment in
                        HunterRow(path: attachment.path, title: attachment.name,
                                  detail: String(format: String(localized: "Received %@"),
                                                 attachment.date.formatted(.relative(presentation: .named))),
                                  bytes: attachment.bytes, color: color) {
                            FileThumbnail(path: attachment.path, size: 28)
                        } badges: {
                            Badge(text: "Review first", color: .orange)
                        }
                    }
                    MoreRows(count: count)
                }
                .padding(.leading, 18)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

// MARK: Big videos

private struct VideoGroupsList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hunters = model.spaceHunters
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(hunters.videoGroups.enumerated()), id: \.element.id) { index, group in
                VideoGroupSection(group: group)
                    .entrance(index: index, offset: 8)
            }
        }
    }
}

/// One kind of big video. Its items are ticked the way the finder checked them; the TV app's downloads are only
/// shown, with a button that opens the TV app.
private struct VideoGroupSection: View {
    @Environment(AppModel.self) private var model
    let group: VideoGroup

    var body: some View {
        let hunters = model.spaceHunters
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(group.kind.title).font(.callout.weight(.semibold))
                if !group.canTrash {
                    Badge(text: "Look only", color: .secondary)
                }
                Spacer(minLength: 8)
                Text(group.totalBytes.bytes)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            if let note = group.kind.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 2)
            }
            if !group.canTrash {
                Button("Open TV") { hunters.openTV() }
                    .controlSize(.small)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
            }
            if group.kind == .screenRecordings || group.kind == .exports {
                Button {
                    model.shrinkVideos.open(paths: group.items.map(\.path), from: .spaceHunters)
                } label: {
                    Label("Shrink Videos…", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                .controlSize(.small)
                .disabled(hunters.isBusy)
                .help("Re-encode these videos in HEVC to make them smaller, instead of removing them")
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            }
            ForEach(group.items.prefix(shownRows)) { item in
                HunterRow(path: item.path, title: item.name,
                          detail: String(format: String(localized: "Changed %@"), item.date.formatted(.relative(presentation: .named))),
                          bytes: item.bytes, color: SpaceHuntersModel.Hunter.videos.color,
                          tickable: group.canTrash) {
                    FileThumbnail(path: item.path, size: 28)
                } badges: {
                    if group.canTrash && !item.isPreselected {
                        Badge(text: "Review first", color: .orange)
                    }
                }
            }
            MoreRows(count: group.items.count)
        }
        .padding(.bottom, 6)
    }
}

// MARK: Photos and sound libraries

/// The Photos libraries and the sound libraries. Nothing here can be ticked: it is only measured.
private struct LibrariesList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hunters = model.spaceHunters
        VStack(alignment: .leading, spacing: 4) {
            if !hunters.photosLibraries.isEmpty {
                LibrariesHeader(title: String(localized: "Photos libraries"))
                ForEach(Array(hunters.photosLibraries.enumerated()), id: \.element.id) { index, library in
                    PhotosLibraryRow(library: library)
                        .entrance(index: index, offset: 8)
                }
            }
            if !hunters.soundLibraries.isEmpty {
                LibrariesHeader(title: String(localized: "Sound libraries"))
                ForEach(Array(hunters.soundLibraries.enumerated()), id: \.element.id) { index, library in
                    SoundLibraryRow(library: library)
                        .entrance(index: index, offset: 8)
                }
            }
        }
        .padding(.bottom, 6)
    }
}

private struct LibrariesHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 6)
    }
}

private struct PhotosLibraryRow: View {
    @Environment(AppModel.self) private var model
    let library: PhotosLibrary

    var body: some View {
        let hunters = model.spaceHunters
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 18))
                .foregroundStyle(SpaceHuntersModel.Hunter.libraries.color)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(library.name).font(.callout.weight(.semibold)).lineLimit(1)
                    Badge(text: "Look only", color: .secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if let originals = library.originalsBytes {
                        Text(String(format: String(localized: "Originals take %@"), originals.bytes))
                    }
                    Text(optimizeText)
                    Text(PhotosLibraryInspector.settingsHint)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if !library.isReadable {
                    Text("RoomyDisk needs Full Disk Access to measure this library.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button("Open Photos") { hunters.openPhotos() }
                    .controlSize(.small)
                    .padding(.top, 2)
            }
            Spacer(minLength: 8)
            Text(library.isReadable ? sizeText : "–")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }

    /// The whole size, marked as a minimum when the walk stopped at its cap.
    private var sizeText: String {
        library.isPartial ? String(format: String(localized: "At least %@"), library.bytes.bytes) : library.bytes.bytes
    }

    private var optimizeText: String {
        switch library.optimizeStorage {
        case .some(true): return String(localized: "Optimize Mac Storage is on")
        case .some(false): return String(localized: "Optimize Mac Storage is off")
        case .none: return String(localized: "Optimize Mac Storage: Unknown — check in Photos")
        }
    }
}

private struct SoundLibraryRow: View {
    @Environment(AppModel.self) private var model
    let library: SoundLibrary

    var body: some View {
        let hunters = model.spaceHunters
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 18))
                .foregroundStyle(SpaceHuntersModel.Hunter.libraries.color)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(library.app.name).font(.callout.weight(.semibold)).lineLimit(1)
                    Badge(text: "Look only", color: .secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(library.installedApp ? String(localized: "App installed") : String(localized: "App not installed"))
                    Text(SoundLibrary.removalHint)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if library.installedApp {
                    Button(String(format: String(localized: "Open %@"), library.app.name)) { hunters.openSoundApp(library.app) }
                        .controlSize(.small)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 8)
            Text(library.isPartial ? String(format: String(localized: "At least %@"), library.bytes.bytes) : library.bytes.bytes)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }
}

// MARK: Similar photos

private struct PhotoGroupsList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let hunters = model.spaceHunters
        VStack(alignment: .leading, spacing: 4) {
            Text("Looked in \((hunters.photoScope as NSString).abbreviatingWithTildeInPath). Photos libraries are left alone; remove those pictures in Photos.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
            ForEach(Array(hunters.photoGroups.prefix(shownRows).enumerated()), id: \.element.id) { index, group in
                PhotoGroupRow(group: group)
                    .entrance(index: index, offset: 8)
            }
            MoreRows(count: hunters.photoGroups.count)
        }
    }
}

private struct PhotoGroupRow: View {
    @Environment(AppModel.self) private var model
    let group: SimilarPhotoGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(group.photos.count) similar · up to \(group.extraBytes.bytes) can be freed")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(group.photos) { photo in
                        PhotoTile(photo: photo, isSuggested: photo.path == group.suggestedKeep.path)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}

private struct PhotoTile: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let photo: PhotoCandidate
    let isSuggested: Bool
    @State private var hovering = false

    var body: some View {
        let hunters = model.spaceHunters
        let ticked = hunters.selected.contains(photo.path)
        VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .topLeading) {
                FileThumbnail(path: photo.path, size: 96)
                    .overlay(
                        RoundedRectangle(cornerRadius: 96 * 0.18, style: .continuous)
                            .strokeBorder(ticked ? Color.red.opacity(0.8) : (isSuggested ? Color.green : Color.clear), lineWidth: 2)
                    )
                    .opacity(ticked ? 0.6 : 1)
                    .scaleEffect(hovering && !reduceMotion ? 1.03 : 1)
                SelectionBox(state: ticked ? .all : .none, color: .red, name: photo.name) {
                    withAnimation(Motion.quick.unless(reduceMotion)) { hunters.toggle(photo.path) }
                }
                .padding(4)
                .background(Circle().fill(.regularMaterial).padding(4))
                .disabled(!ticked && !hunters.canTick(photo.path))
            }
            HStack(spacing: 4) {
                if isSuggested { Badge(text: "Keep", color: .green) }
                Text(photo.bytes.bytes).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            Text(photo.name)
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 96, alignment: .leading)
        }
        .onHover { inside in withAnimation(Motion.hover.unless(reduceMotion)) { hovering = inside } }
        .onTapGesture(count: 2) { hunters.quickLook(photo.path) }
        .help(photo.pixelWidth > 0 ? "\(photo.pixelWidth) × \(photo.pixelHeight) · double-click to preview" : "Double-click to preview")
        .contextMenu {
            Button("Quick Look") { hunters.quickLook(photo.path) }
            Button("Show in Finder") { hunters.reveal(photo.path) }
        }
    }
}
