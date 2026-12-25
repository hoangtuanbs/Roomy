<p align="center"><img src="Resources/AppIcon-1024.png" width="160" alt="RoomyDisk icon"></p>

# RoomyDisk

A macOS app that shows what is using space on your disk and helps you free it up safely.

![RoomyDisk main view](docs/screenshot.png)

*A home folder sorted by size on the left, with the disk overview above it, and a treemap of the same folder on the right.*

- **Scan** your home folder, any folder or a whole disk. Folders are read in parallel and hard links are counted once.
  **APFS clones** (copies made with Finder's Duplicate, `cp -c` or apps that clone) share their blocks on disk, so the
  space they share is counted once too: the first clone found carries it, and each other clone adds only the space that
  is its own. A clone shows a small two-squares icon; hover or select it to see "Shares 1.2 GB with 2 clones". Moving a
  clone to the Trash frees only its own space, and the review says so. A clone that was changed after copying gets
  its own id from macOS and is counted in full. Only files of 32 KB or more are checked, which keeps scans quick.
- **Cloud-only files** (iCloud Drive, Dropbox, OneDrive and other cloud drives that keep a file in the cloud until you
  open it) take no space on your Mac, so they count as 0 bytes in the lists, the treemap, the rings and Biggest Files.
  They show a small cloud icon; hover or select one to see its size in the cloud. Cloud-only folders are not opened,
  so a scan never makes macOS download anything. They cannot go to the tray, Duplicates and Similar photos never read
  them, and a folder that holds some says so in the review, since moving them to the Trash frees nothing here.
  A cloud drive whose app is not running (such as Google Drive after you quit it) can make macOS wait forever when
  its folder is opened. RoomyDisk reads the folders in `~/Library/CloudStorage` on a thread of their own and gives up
  after 4 seconds: the drive shows as "Not available (Google Drive isn't running)" with 0 bytes, and the scan, Cloud
  Space and the other tools carry on without it.
- **See** it as a list, a list of the biggest files (filter by kind and age) or a treemap.
- **See it as rings**: switch the map between **Treemap** and **Rings**. The rings chart shows four levels around the
  open folder, each item's angle by its size and coloured like the treemap; hover for its name and size, click a folder
  to zoom in and click the centre to go up.
- **What Is This?** (select an item and press ⌘I, choose it in the context menu, or click the button under the map)
  explains what a file or folder is and whether it can go: **Safe to remove**, **Removable, app will rebuild it** or
  **Keep**. A built-in list of over 100 places answers first: the folders in your Library, developer caches (Xcode,
  simulators, npm, Gradle, Cargo, CocoaPods and more), the data of well-known apps, system folders, and names known
  anywhere such as `node_modules`, `.git` or `.DS_Store`. An item inside a known folder says which one. RoomyDisk's
  safety rules always have the last word: anything they protect is shown as Keep with the reason. For items the list
  doesn't know, on macOS 26 with Apple Intelligence turned on, **Ask Apple Intelligence** asks Apple's on-device model
  (the Foundation Models framework) from the item's path, size and the names inside it; nothing leaves the Mac. Its
  answer is labelled as a guess, and the safety rules are applied to it in code, so a guess can never make a protected
  item removable. On older macOS, or with Apple Intelligence off, the button doesn't show.
- **Quick Look**: select an item in a list, the treemap or the rings and press Space (or ⌘Y). The arrow keys move the
  preview through the list.
- **Find in scan** (the search field in the toolbar, or ⌘F) searches the scan you are looking at instead of hunting
  through the treemap. Type part of a name (case and accents are ignored, and `*` matches any run of characters, so
  `*.pdf` finds every PDF and `report*` every name that starts with "report"). While a search is active the results
  replace the folder list, largest first, up to 2,000 with the total counted in full, and each row shows its folder.
  Chips narrow them by kind, by size (over 10 MB, 100 MB or 1 GB), by age (not modified for 30 days, 6 months or a year)
  and can add folders too. Every row works as in the lists: select it for File Info, press Space for Quick Look, drag it
  to the tray or open its menu. **Show in Folder** leaves the search and selects the item where it lives. Esc, or
  **Clear search**, returns to the folder view. The search runs off the main thread over the scan already in memory, so
  it never touches the disk, and a new query cancels the one still running.
- **Collect** items in the **tray** at the bottom of the window: drag them there from any list, the treemap or the
  rings, choose **Add to Tray** in the context menu, or tick them. The tray shows each item with its size and the total,
  and **Review and Clean…** moves them to the Trash after you review them, so Put Back still works.
- **Fast reopening**: each scan is cached in `~/Library/Caches/io.github.hoangtuanbs.Roomy/Scans`, so the last scan of
  a folder shows at once, with a "Scanned 2 hours ago · Rescan" note, while it is brought up to date behind it.
  **Quick rescans**: macOS keeps a history of which folders changed (FSEvents), so the update after a relaunch and
  the **Rescan** button read again only the folders that changed since the last scan and patch them into the shown
  results. When the history cannot be trusted
  (macOS dropped or merged events, the disk is a different one, or the scan is too old), RoomyDisk scans everything
  again instead. **Rescan This Folder** in the context menu scans just that folder again and updates the totals around it.
- **Smart Clean** (top of the sidebar, the toolbar, or ⇧⌘K) finds junk that is safe to remove: app caches, logs,
  Xcode build data, device support files and simulator caches, package manager caches (npm, Yarn, pnpm, pip, Homebrew,
  CocoaPods, Gradle, Cargo) and installers in Downloads older than 30 days. Xcode archives, simulators unused for
  6 months and `node_modules` folders untouched for 30 days in the scanned folder are listed too, but start unticked
  so you can review them. Each card says what the files are and what happens if you remove them; open a card to untick
  single items. **Clean** moves the ticked items to the Trash. Caches of macOS and of apps that are open are left alone.
  The Trash is shown on its own card, and emptying it, the one thing that cannot be undone, asks first.
- **Disk overview** above the results shows where the disk's space goes, like DaisyDisk: a bar with what the scan
  found, **hidden** space (used, but not found: files RoomyDisk cannot read without Full Disk Access, macOS system files and
  snapshots), **purgeable** space (local snapshots, iCloud files and caches macOS frees on its own) and free space.
  Click a part to learn what it is. It also lists the disk's **local snapshots** with their dates; a Time Machine
  snapshot can be deleted after a confirmation (`tmutil deletelocalsnapshots`, no admin rights). When the disk
  has purgeable space, the card shows it with a **Free Purgeable Space…** button. After you confirm, RoomyDisk asks
  Time Machine to thin its own local snapshots until up to that much is free (`tmutil thinlocalsnapshots <disk> <bytes>
  4`, the same request macOS makes when a disk runs low). It needs no admin rights and never touches your files;
  snapshots made by macOS updates are left alone. The card then shows free space before and after, rolling up to the
  new number, with the "space freed" moment, or says plainly that macOS freed nothing this time (purgeable iCloud
  files and caches are freed by macOS itself when an app needs room; Storage Settings is a click away). RoomyDisk
  does not fill the disk with a temporary file to force macOS to purge: that only works when the disk is nearly full
  and writes gigabytes to the SSD. Removed snapshots cannot be brought back, so it asks first.
- **What's in System Data** (for the startup disk: click the hidden part of the disk overview and choose **What's in
  System Data?**, or the button at the top of the card) breaks the hidden and purgeable space, what Storage Settings
  calls the gray "System Data", into measured pieces: swap files (`/System/Volumes/VM`) and the sleep image
  (`/private/var/vm/sleepimage`), local snapshots, purgeable space, iPhone and iPad backups, iOS software and macOS
  installers (`~/Library/iTunes/* Software Updates`, `/Library/Updates`, `Install macOS*.app`), Apple Intelligence and
  other on-device assets (`/System/Library/AssetsV2`, and `/private/var/MobileAsset` on older macOS that has it), logs
  and diagnostic reports (`/private/var/log`, `/Library/Logs`, `~/Library/Logs`), caches (`~/Library/Caches`),
  developer data (`~/Library/Developer`), Docker's disk image and virtual machines, and Mail. An animated bar shows
  each piece in its colour, growing in one after another, and a list gives each piece's size (counting up), what it
  is, and the tool that handles it: **Free Purgeable Space…**, the snapshot list, Space Hunters, Developer Space,
  Smart Clean or **Show in Finder**, or "Managed by macOS" for what only macOS can change. **Still unexplained** is
  the rest (the macOS system volume, the recovery system, APFS's own records and files RoomyDisk could not read), and
  is never negative. A folder the scan already found is shown with "Found by the scan" and not counted again, no
  folder is counted by two pieces, and hard links and APFS clones are counted once across all pieces, as in the scan;
  a walk never crosses into another volume. macOS doesn't say which caches it counts as purgeable, so the Caches row
  says part of it may already be in purgeable space. Sizes are read off the main thread, each piece within 20
  seconds, without admin rights: a folder in your home that macOS protects shows **Needs Full Disk Access**, a
  system folder only macOS or an administrator may read shows **Not readable**, a piece that takes too long shows
  "At least" what it found, and local snapshot sizes, which macOS only tells administrators, show "Size unknown".
  Never a made-up number. Folders that would make macOS ask for permission (Documents, Desktop, Downloads and other
  apps' containers, where some virtual machines and Mail's downloads live) are only read with Full Disk Access on;
  without it their size comes from the scan when it covered them. It only reads; nothing is removed from this sheet.
- **Duplicates** (below Smart Clean in the sidebar, the toolbar, or ⇧⌘D) finds identical files of 1 MB or more in
  the current scan, or in a folder you choose. Files of the same size are compared by their first and last 64 KB, and
  only those that still match are read in full (SHA-256). Hard links, symbolic links, empty files, packages such as
  apps and Photos libraries, Git folders and protected places are left out. Each set of copies is a card, largest
  waste first, with thumbnails; one copy is kept (the oldest one with the plainest path, not one in Downloads or the
  Trash or named like "photo copy.jpg"), and you can pick another with its **Keep** button. **Move Duplicates to
  Trash** moves the rest to the Trash, never every copy.
  The **Files | Folders** switch at the top finds **duplicate folders** too: whole folders that hold the same files
  (the same relative paths, byte for byte) as another folder, such as a project folder copied twice, a photo folder
  copied to a backup folder, or "Trip copy 2". Finder's `.DS_Store`, `Icon` and `.localized` files are ignored;
  AppleDouble `._` files hold real data and are compared like any other file. The scan
  itself picks the folders with the same names and file counts inside, so nothing is read for the rest; only their
  files are compared by length, then by their first and last 64 KB, then in full (SHA-256), and hard links are never
  read twice. Only the topmost matching folders are shown: when two folders match, their matching subfolders are not
  listed again, though a subfolder that also matches some third folder is. Folders of less than 1 MB, empty folders,
  packages, Photos, Music and other libraries, folders that tools manage on their own (`.git`, `node_modules`,
  `DerivedData` and the like, which each project needs) and anything the safety rules block are left out, and so is
  a folder that holds a Trash or a system store (`.Trashes`, `.Spotlight-V100`, `.DocumentRevisions-V100` and the
  like). Folders whose symbolic links lead into one of the other copies are not offered, since moving that copy would
  break them. A folder that holds a cloud-only item is never opened or read, so nothing downloads. Groups slide in while the search runs,
  with a progress ring, largest folders first. Each group shows its folders with their file count, size and date; the
  oldest folder with the plainest path is kept, and the copies start ticked when their names say they are copies
  ("Trip copy", "Trip 2", "Backup/Trip"; only the folders below the part the paths share count, so
  "Archive/ProjA/Resources" and "Archive/ProjB/Resources" are not copies). Folders that only happen to hold the same
  files ("Resources" in two projects) get a **Review first** badge and start unticked. A folder in a place the rules advise against (such as
  `~/Library`) can be kept but never ticked. A copy made of APFS clones or hard links shares its space with the
  original, so it is counted only by the space it really frees and says so ("Frees only 2 MB: it shares 1.4 GB with
  its copies"). **Review and Move to Trash…** lists each folder with the copy that stays and what it frees. The search
  notes each file's identity, length and modification and change times before reading it; just before moving, the
  folder and its kept copy are listed again and each file's details compared, and the folder is left alone if any
  file was added, removed, written or resized since (files are not read again). When groups nest, a group whose kept
  copy is inside a folder going to the Trash is left out, and so is a copy inside another group's kept folder, so no
  content is left without a copy and a kept folder never loses a subfolder. Folders only go to the Trash, the cleaned groups fold away, and the clean shows in Space Freed
  under Duplicates.
- **Uninstaller** (below Duplicates in the sidebar, the toolbar, or ⇧⌘U) has four tabs: Apps, Login Items,
  Installers and Updates. **Apps** lists the apps in `/Applications` and
  `~/Applications` with their icons, sizes and when you last used them; search them and sort by size, name or last
  use. Choose an app to see its bundle and the files it left in your Library, grouped (app data, caches, settings,
  saved window state, sandbox and shared containers, web storage, WebKit data, cookies, logs and launch agents).
  Only items named exactly by the app's bundle identifier or exact name count, never another app's files or a name
  shared by a maker's apps. Items named by a longer, related identifier (such as `com.google.Chrome.canary` for Chrome)
  may belong to another app, so they start unticked with a **Review first** badge. **Uninstall** moves the ticked
  items to the Trash. Apps of macOS are not listed, and an app
  that is open has to be quit first. Apps from the App Store or installed for all users may need an administrator;
  RoomyDisk says so and never asks for one. **Leftovers of removed apps** lists Library items (app data, caches,
  settings, containers, shared containers, saved window state, web storage, WebKit data, logs and launch agents) named
  after apps that are no longer installed: not in `/Applications`, `~/Applications` or `/System/Applications`, not open,
  and unknown to Launch Services. Each gets a confidence. **Sure**: named exactly by the identifier of an app known to be
  gone (one in the Trash, one that left saved windows, or one whose installer receipt remains). **Likely**: named by
  that app's name or a related identifier, or a shared container of it. **Unsure**: any other identifier no installed
  app owns. Only Sure items start ticked. Items of macOS, names shared by many apps, launch agents whose program is
  still there and anything the safety rules block are never listed.
- **Uninstall with RoomyDisk** in Finder: right-click an app and choose Services › Uninstall with RoomyDisk (the
  first time, you may need to turn it on in System Settings › Keyboard › Keyboard Shortcuts › Services). The
  Uninstaller opens with that app chosen, even one outside the Applications folders; nothing is removed until you
  press Uninstall.
- **Login Items** (the Uninstaller's second tab, or ⌥⌘L) lists what starts with your Mac: your own launch agents in
  `~/Library/LaunchAgents`, the agents and daemons for all users in `/Library/LaunchAgents` and `/Library/LaunchDaemons`,
  and the helpers apps carry and turn on themselves (`Contents/Library/LoginItems`, `LaunchAgents` and `LaunchDaemons`
  inside an app). Each shows its app, whether it is running and the program it starts ("Program missing" when that is
  gone). **Turn Off** works only for your own agents: after you confirm, RoomyDisk asks launchd to stop it
  (`launchctl bootout gui/<your user id>/<label>`, no admin rights) and moves its plist to the Trash, so Put Back turns
  it on again. Apple's agents are never offered. Items for all users need an administrator and app helpers are managed
  by their apps, so for those RoomyDisk offers **Open Login Items Settings** (System Settings › General › Login Items)
  instead.
- **Installers** (the Uninstaller's third tab) reads the receipts Installer keeps (`pkgutil --pkgs` and `--files`,
  no admin rights) and lists packages of other makers whose app is gone, with the files they left. Only items the
  package alone lists, outside shared folders such as `/Library/Application Support` or `/usr/local/bin`, are shown,
  and only those you can change without an administrator can be ticked; the others are counted and left alone, and
  so are the receipts themselves. Nothing starts ticked. The removed apps' names also help **Leftovers of removed
  apps** find their Library folders.
- **Updates** (the Uninstaller's fourth tab) lists apps that update with Sparkle (an `SUFeedURL` in their
  Info.plist) and apps from the Mac App Store (`Contents/_MASReceipt`). Only when you press **Check for Updates** does
  RoomyDisk download each app's update feed and compare its newest version (one that runs on your macOS, betas left
  out) with the installed one, the way Sparkle does. An app with a newer version shows **Update available** with
  **Open App** (so the app updates itself), **Download** (the update in your browser) and **Release Notes**; App
  Store apps get **Open in App Store**. RoomyDisk never downloads or installs an update itself.
- **Unused languages**: choosing an app shows the translations it carries for languages you do not use
  (`Contents/Resources/*.lproj`; your languages, its own language, English and Base are always kept). Removing files
  from a signed app breaks its code signature (checked with `SecStaticCodeCheckValidity`), after which macOS may refuse
  to open it or it may lose its permissions, so for signed apps, which is nearly all of them, the size is shown for
  information only. Only apps that are not signed at all offer their unused languages, unticked. Apps of macOS and apps
  signed by Apple are never touched.
- **Space Hunters** (below the Uninstaller in the sidebar, the toolbar, or ⇧⌘H) hunts for big things you may have
  forgotten, each on its own card with a total that counts up:
  - **iPhone & iPad backups** in `~/Library/Application Support/MobileSync/Backup`, with the device's name, model,
    iOS version, date and whether the backup is encrypted. Only an older backup of a device that has a newer one, made
    90 days ago or more, starts ticked; the newest backup of each device never does. Backups are only ever moved whole.
    macOS protects this folder, so RoomyDisk needs Full Disk Access to see them and says so.
  - **Old downloads**: items in Downloads you have not opened (Spotlight's last-used date), added or changed for 90
    days, largest first. Nothing is ticked; preview them with Quick Look first.
  - **Mail attachments**: the attachments in Mail's own folder are only shown, with **Open in Finder** and how to
    remove them in Mail (Message > Remove Attachments), because removing them in Finder can damage Mail. Copies of
    attachments you opened (Mail Downloads) can go to the Trash; they start unticked, since you may have edited one.
  - **Similar photos**: JPEG, HEIC and PNG pictures in the current scan (or `~/Pictures`) that look almost the same,
    compared with Vision and by when they were taken, up to the 3,000 largest. Pictures in Photos libraries are never
    touched. The one with the most pixels, then the newest, is suggested to keep; nothing is ticked, and one picture of
    each group always stays.
- **Shrink Videos** (the **Shrink Videos…** button on Big videos' screen recordings and old exports in Space Hunters,
  or **Shrink Video…** in the context menu of a MOV, MP4 or M4V file) makes big videos smaller instead of removing
  them: screen recordings and camera exports are often several times larger than HEVC needs. The sheet shows each
  video with a thumbnail, its size now and about how big it will be (its length × the bit rate HEVC is expected to
  need), and a **Same size** / **1080p** choice (1080p scales larger videos down so the long side fits 1920 and the
  short side 1080, portrait videos included). Left out, each with its reason:
  - videos under 20 MB, links, files with more than one name (hard links) and APFS clones, since shrinking them would
    free little or nothing;
  - anything in iCloud Drive or a cloud drive in `~/Library/CloudStorage` (cloud-only or downloaded), anything inside
    a Photos, iMovie, Final Cut or TV library, and anything the safety rules protect;
  - files another app may have open (`lsof`; Finder, Quick Look and Spotlight reading a file do not count, and an
    `lsof` that does not answer within 5 seconds counts as open);
  - videos with more than one video or audio track, or with subtitles, chapters, timecode or other tracks; HDR,
    10-bit, wide-colour and Dolby Vision videos; H.264 High 10, High 4:2:2 and High 4:4:4 (profiles 110, 122 and 244)
    and HEVC other than Main (Main 10, range extensions); spatial (MV-HEVC) videos; editing formats such as ProRes, ProRes RAW,
    DNxHD/HR, lossless, uncompressed and alpha ("Editing format, kept as is", and the context menu does not offer
    them); and HEVC videos unless their bit rate is at least twice what HEVC is expected to need ("Already compact").

  **Shrink** re-encodes one video at a time on this Mac with AVFoundation (`AVAssetExportPresetHEVCHighestQuality`
  or `AVAssetExportPresetHEVC1920x1080`, keeping the original's metadata), off the main thread, with a ring per video
  and a bar for the whole pass; **Stop** cancels the current video and skips the rest. It needs as much free space as
  the original takes. Before anything is encoded, macOS's private item replacement folder for the video must be on
  the same volume (the same volume UUID), the video's folder writable, and the volume able to rename without
  replacing a file (`RENAME_EXCL`); otherwise the video fails at once with the reason (exFAT, FAT and network drives
  may not qualify, and a volume without a UUID cannot be used). The new file is written to a `RoomyShrink-…` folder
  inside that private folder and checked against the original: the same number of video, audio and other tracks, the
  same number of audio channels, the same length overall and per track (within 0.5 seconds), the same rotation (0,
  90, 180 or 270 degrees, so an upside-down or square video shows too), the picture turned the same way with the
  expected size (within 4 pixels), and HEVC. A file that fails the check is removed and the row says "The new file did
  not pass its check"; a file that passes but is not at least 10% smaller is removed and the row says "Already
  compact". In both cases the original is not changed. A kept file then gets the original's extended attributes,
  Finder tags and access list (`copyfile`), its creation and modification dates and, last, its permissions, and is
  flushed to the disk itself (`F_FULLFSYNC`) and checked to be the same file (inode and size). The original is never
  moved into a hidden folder:
  1. If the original changed in any way meanwhile (inode, size, or modification and status change times to the
     nanosecond), the new file is removed and nothing else happens.
  2. The original is renamed beside itself to "Name (original).mov" (or "Name (original 2).mov" and so on, a free
     name; `renamex_np` with `RENAME_EXCL`), so it stays visible.
  3. The new file is renamed from the private folder to the video's path, also with `RENAME_EXCL`. If that fails, the
     original is renamed back and the new file removed. If even that fails, the message says where the original
     really is: beside the video as "Name (original).mov" (the journal note is kept, so the sweep renames it back
     later), or no longer there if another app moved it.
  4. "Name (original).mov" goes to the Trash, so Put Back returns it beside the video. If the Trash refuses it, it
     stays beside the video, the row says "Original kept" with the reason, and nothing is counted as freed (if the
     Trash reports an error after all but the file is gone, the message says to look for it in the Trash).

  Only the new file is ever deleted, and only when it is on the noted volume with the noted inode; anything else
  found in its `RoomyShrink-…` folder goes to the Trash, and only that folder (and the private folder above it, if
  empty) is removed, with `rmdir`. A journal in `~/Library/Application Support/Roomy/ShrinkInProgress` notes each step
  before it happens; each note is flushed to the disk itself (`F_FULLFSYNC`) with its folder synced, and if a note
  cannot be written before the original is renamed, the video stops with nothing changed. After a crash or forced
  quit, the next launch, and the end of every pass, finish what is left: the new file is removed from the
  `RoomyShrink-…` folder, an original renamed beside an empty path is renamed back, and an original whose new file is
  at the video's path (the same volume and inode as noted) goes to the Trash. Volumes are recognised by their UUID,
  wherever they are mounted now, and folders are followed through links. The video's side and the work folder are
  each finished whenever their own volume is mounted, even if the video's folder has moved. A note stays until its
  cleanup is confirmed on the noted volume; notes for a volume that no mounted volume has the UUID of wait for it; and
  notes of a RoomyDisk still running (the same process id and start time, or the same process id when the start time
  could not be read) are left alone. Quitting while it works asks once (asking to quit again meanwhile does not ask
  again), then stops and waits until the current video is cleaned up; the end-of-pass sweep is skipped, or waited for
  at most 2 seconds if it is already running, and what it leaves waits for the next launch. The space is freed when
  you empty the Trash, and each video shows "Frees … when you empty the Trash"; every shrink is listed in Space Freed.
  Return never starts the work. Finished rows show the space counting up with a check; with Reduce Motion it just
  appears.
- **Cloud Space** (below Space Hunters in the sidebar, the toolbar, or ⇧⌘L, "Free Up Cloud Space…") frees space
  without deleting anything: it removes the downloaded copies of files kept in **iCloud Drive** (and apps' iCloud
  folders in `~/Library/Mobile Documents`) and in **Dropbox, OneDrive, Google Drive and Box** (`~/Library/CloudStorage`).
  Each service gets a card with its folders, the space their local copies take, and a tick for each folder; nothing
  starts ticked. Google Drive (`~/Library/CloudStorage/GoogleDrive-<account>`) shows each account on its own card, with
  its folders one level deeper ("My Drive › Reports", "Shared drives › Team"); a Google Drive whose app is not running
  shows "Google Drive isn't running" and is skipped after 4 seconds instead of keeping Cloud Space waiting.
  **Remove Downloads** asks macOS to evict each file (`FileManager.evictUbiquitousItem`), the same as
  Finder's **Remove Download**: the files stay in the cloud and download again when you open them. Files are never moved
  or deleted. A file whose changes have not reached the cloud yet, that is still uploading, whose state is unknown, or
  that has conflicting versions is kept and labelled ("Not uploaded yet — kept"); each file is checked again just
  before. If **Optimize Mac Storage** is off for iCloud Drive, macOS may download files again on its own. Very large
  cloud folders are checked up to 250,000 files each.
- **Disk Health** (below Cloud Space in the sidebar, the toolbar, the menu bar popover, or ⇧⌘I) shows a card for every
  internal and external disk: its model, connection (Apple Fabric, PCI Express, USB, Thunderbolt, SATA), whether it is
  an SSD, its size and how much of it is used, the firmware, the serial number (mostly hidden) and its **S.M.A.R.T.**
  status. Each disk gets a verdict, **Good**, **Warning**, **Failing** or **Unknown**, with what it means and what to do
  ("Back up now with Time Machine, then replace this disk"). It is strictly read-only and needs no admin rights: it reads
  the I/O Registry and asks `diskutil info` and `system_profiler`, each with a 10-second limit, away from the main
  thread. Wear, power-on hours and temperature are only given to admin tools on macOS, so they say "Not available
  without admin rights" instead of a made-up number. Many USB drives, card readers and virtual disks don't report
  their health; they show **Unknown**. The menu bar popover shows a dot in the health's colour next to each disk.
  RoomyDisk reads the disks every 6 hours while it runs, and sends one notification if a disk turns **Failing**;
  clicking it opens Disk Health.
- **Folder Limits** (below Cloud Backup in the sidebar, or ⇧⌘M, "Folder Limits…") keeps a folder such as Downloads or a
  recordings folder under a size you choose. Give the folder a limit in MB or GB, then pick what to clean first: the
  oldest or largest top-level items, or the oldest or largest files. Items newer than a number of days can be kept, and
  "clean down to" leaves headroom under the limit. Over the limit, the sheet shows what would happen and how much it
  frees, and nothing changes until you confirm. Each rule picks its action: **Move to the Trash** (the default, where
  **Put Back** restores anything), **Delete right away** (frees the space at once and cannot be put back; the sheet and
  the automatic clean ask first), or **Compress**, which zips each item next to itself, checks the archive, then moves
  the original to the Trash, or deletes it when you choose "Delete the original after compressing". Compressing skips
  files that are already compressed, such as archives, images, video and PDFs, and plans by an estimate of what it
  saves. With **Clean automatically** on, RoomyDisk does the action in the background and tells you what changed;
  without it, it sends one notice per time a folder goes over. Every item is checked again just before it changes,
  and symlinks are never followed out of the folder.
- **Auto Clean** (below Folder Limits in the sidebar, or "Auto Clean…") cleans folders that fill up by themselves,
  such as build output, on a schedule. Presets: **Build artifacts** (pick your project folders, such as ~/Developer;
  RoomyDisk finds `node_modules`, `.build`, `Pods`, `target`, `.next`, Gradle's `build` and `.gradle`, `__pycache__`,
  `.dart_tool` and project `DerivedData` up to 6 levels down, each only when its project has the file that proves it
  is build output, such as `package.json` next to `node_modules`), **Xcode build data** (the folders in
  `~/Library/Developer/Xcode/DerivedData`), **Old downloads** and **Old files in a folder**. Build output is cleaned
  only when nothing in its project (or in a project around it, such as a monorepo) changed for 14 days (30 for old
  files), counted by the newest file inside, and never when Git tracks files in it. Old files also count by when they
  arrived and were last opened, so a download that keeps an old date is not taken. Each rule
  runs every day, every week, or when RoomyDisk opens; a run missed while the Mac was off happens at the next launch,
  and a rule waits while its folder is being scanned. Every rule starts off: turning it on shows a preview of what it
  would move today and asks first. Two more presets clean devices: **Xcode simulators** takes only simulators
  `xcrun simctl` reports as unavailable (their runtime is gone), never one that is booted, plus CoreSimulator's caches,
  and nothing while Xcode or Simulator is open; **Android emulators** takes an `.avd` folder in `~/.android/avd` with
  its `.ini`, only when the `.ini` names it, no emulator process runs it (or any unnamed one), and it holds no lock
  files, plus `~/.android/cache`. Items go to the Trash by default. A rule can be set to **Delete permanently**
  instead, but only in the folders you tick one by one in a sheet that shows today's preview per folder and says it
  cannot be undone; anything found in a folder you did not tick still goes to the Trash. Changing the rule's folders,
  turning on more kinds, lowering the days, raising the depth, or turning the rule off clears those ticks. Auto Clean
  never compresses; it skips
  anything the safety rules block, links, other disks, cloud-only files, and items that changed since the plan, and
  checks each item again right before it moves. Each run is kept for 90 days (`~/Library/Application Support/RoomyDisk/auto-clean-log.json`)
  and shown under **History**, with **Show in Trash** for each item (items deleted permanently are labelled
  "Deleted permanently, not in the Trash"), and a notification says what moved or was deleted.
  `roomy-scan autoclean --dry-run ~/Developer [--days 14] [--preset build|xcode|downloads|files|simulators|android] [--action trash|delete]`
  lists what a rule would move or delete, and moves nothing.
- **Space Freed** (below Disk Health in the sidebar, or ⇧⌘T, "Space Freed History…") shows what RoomyDisk has freed
  from the cleanup history it keeps (`~/Library/Application Support/Roomy/cleanup-history.jsonl`): the total, a bar for
  each of the last 12 months, and every clean by date or by tool (Smart Clean, Duplicates, Uninstaller, Space Hunters,
  Review and Clean, Quick Clean, Compress, Shrink Videos, Login Items, Shortcuts and the command line). Open a clean to see each item
  it moved; **Show in Trash** selects it in the Trash while it is still there, so Put Back brings it home. Cleans from
  before tools were noted are listed as "Earlier cleans". It only reads.
- **Shortcuts actions**: **Scan Folder** (the total and the biggest items of a folder, as text), **Get Free Space**,
  **Find Junk** (how much Smart Clean's safe junk takes; nothing is moved) and **Clean Junk**, which moves only what
  Smart Clean ticks by itself to the Trash, and only after Shortcuts asks you to confirm. Cleans go through the same
  safety rules and appear in Space Freed as "Shortcuts". The actions run without opening the window.
- **Cleaning from the command line**: `roomy-scan clean --dry-run` lists what Smart Clean would move to the Trash,
  with sizes, and moves nothing. `roomy-scan clean` lists the same items and asks "Move … to the Trash? [y/N]";
  only "y" moves them (`--yes` skips the question, for scripts). The same safety rules apply, caches of open apps
  are left alone, everything goes to the Trash (never deleted), and the clean shows in Space Freed as "Command Line".
- **Settings** (⌘,) has six tabs: **General** (the menu bar icon), **Checks & Alerts** (automatic checks, their
  notice and the low-space alert), **Watched Folders**, **Usage History**, **Updates** and **Privacy** (crash reports).
- **Crash reports** (off unless you turn them on in Settings › Privacy, or Help › Crash Reports…): macOS records why
  RoomyDisk crashed or stopped responding, and with this on RoomyDisk keeps those reports on your Mac for 90 days and
  tells you when there is a new one. Nothing is sent: you read a report and decide whether to post it on GitHub.
- **Desktop widget**: right-click the desktop, choose **Edit Widgets…** and search for RoomyDisk. **Free space** comes
  in three sizes: a ring with the startup disk's free space (small), the ring plus two more drives (medium), and used,
  free and size with every drive (large). It turns amber when a disk is getting full and red when it is almost full,
  reads the drives every 15 minutes, and sooner while RoomyDisk runs when the startup disk's free space changes by
  0.5 GB or more (any clean, an emptied Trash, Auto Clean; at most every 10 minutes), and opens RoomyDisk when clicked. It runs
  in the App Sandbox and reads nothing but free space.
- **Menu bar** (on by default, turn it off in Settings › General): an icon in the menu bar shows the startup disk and any
  external disks with a bar for how full they are, their free space and a health dot, refreshed every minute and when you open it.
  **Open RoomyDisk**, **Smart Clean…**, **Disk Health…** and **Quit** are a click away. RoomyDisk keeps running in the menu bar after its window closes.
- **Automatic checks and Quick Clean** (Settings › Checks & Alerts): while RoomyDisk runs, it looks at the places Smart Clean knows
  (never the whole disk) every 6 hours, a minute after launch and after the Mac wakes; choose every hour, once a day or
  Off. Checks run at low priority and wait while the Mac is on a battery below 20% or in Low Power Mode. The menu bar
  popover shows **Can be freed**: the total, a bar per kind of junk and when it last looked. **Quick Clean** moves only
  what Smart Clean ticks by itself (app caches, logs, Xcode build data, package caches, old installers) to the Trash, after you confirm
  ("Move 3.2 GB of caches and logs to the Trash?") right in the popover. Nothing is ever removed without that click. After a relaunch only the totals are
  remembered, so opening the popover looks again at once and Quick Clean is ready a few seconds later.
  Above 1 GB the amount also shows next to the menu bar icon ("3.2G"; turn it off or raise it in Settings). When more
  than 5 GB can be freed (2 to 20 GB), RoomyDisk sends at most one notification every 3 days, "RoomyDisk can free
  7.4 GB of caches and logs"; clicking it opens Smart Clean, even with the menu bar icon turned off.
- **Low-space alert** (Settings › Checks & Alerts): when the startup disk has less than 10 GB free (you choose 5 to 100 GB), RoomyDisk sends one
  notification a day, "Your disk is almost full". Clicking it opens RoomyDisk. RoomyDisk asks for notification permission only
  when you turn the alert on, and it does nothing if you say no.
- **Export as CSV…** (File menu, ⇧⌘E, or the toolbar's CSV button) saves the current folder as a CSV file: path, name,
  kind, category, size in bytes and as text, modified date (ISO 8601) and item count for folders. Choose to include the
  folders inside it down to 2, 3 or 5 levels.
- **Save Space Report…** (File menu, or the CSV button's menu in the folder header) saves what is using space as one
  HTML file to send to someone who can help: the disk's space (found by the scan, hidden, purgeable and free), the 20
  biggest folders and files with their sizes and paths, the size by kind and, when an earlier scan is saved, what grew
  and shrank. The page has inline styles and charts only: no scripts, no images, no links and no URLs, so opening it
  fetches nothing. It reads in light and dark and prints well. By default your home folder shows as `~` and your user
  name (and full name) as `…` wherever they appear as a whole word; untick **Hide my user name and home folder** in the
  save panel to keep them. A scan that did not finish says so in the report. Nothing is uploaded; the file stays where
  you save it.
- **Compress and Clean…** zips items next to themselves, checks that each zip reads back, and only then moves the originals to the Trash. If an item would shrink by less than 10%, it is left alone.
- **Safety rules** (`Sources/RoomyCore/SafetyPolicy.swift`) block system folders, your home folder, Keychains, iCloud Drive, cloud drives, Photos libraries, Mail's own folder and parts of device backups, and warn about Library, Git repositories and running apps.
- **Motion**: lists, the treemap, the rings and every clean move with short spring animations. Treemap tiles slide into place when items are removed, the scan shows a turning ring with a live file count, and each clean ends with the same "space freed" moment. Turn on Reduce Motion in System Settings > Accessibility > Display to keep everything still.

## Install

### Install with Homebrew

```sh
brew install --cask danaexperts-org/tap/roomydisk
```

The tap is updated on every release, so `brew upgrade --cask roomydisk` gets the newest version. Installed copies also update themselves.

Or download **RoomyDisk-X.Y.Z.zip** from the [latest release](https://github.com/hoangtuanbs/Roomy/releases/latest), unzip it and move **RoomyDisk.app** to Applications.

## Requirements

macOS 14 or later, and Swift 5.10 or later (Xcode or the Command Line Tools).

## Build

```sh
./scripts/build-app.sh            # builds build/RoomyDisk.app and build/RoomyDisk.zip
./scripts/build-app.sh --install  # also copies it to /Applications
ROOMY_ARCHS=arm64 ./scripts/build-app.sh  # Apple silicon only, faster (the default is universal: arm64 and x86_64)
open build/RoomyDisk.app
```

This build is signed for local use only, without a developer certificate. On another Mac, right-click the app and choose **Open** the first time. Signed, notarized builds come from `scripts/release.sh` or the production deploy (see Releases).

For complete sizes, give RoomyDisk Full Disk Access in System Settings → Privacy & Security → Full Disk Access.

There is also a command-line scanner:

```sh
swift run roomy-scan ~ --top 20
swift run -c release roomy-scan --benchmark /Applications   # scan time, item count and peak memory
swift run roomy-scan clean --dry-run                         # what Smart Clean would move to the Trash
swift run roomy-scan autoclean --dry-run ~/Developer         # build output Auto Clean would move to the Trash
```

`--benchmark` scans the folder once, then twice more with the disk cache warm: once with and once without the APFS
clone checks. It prints the times, the number of items, the peak memory and how much counting clones once saved.
The CI build runs it on `/Applications` and `/usr` of the build machine.

## Language

RoomyDisk follows the language of your Mac. It is translated into Vietnamese, Spanish, German, French, Japanese and Simplified Chinese, and the translations are kept in `Localization/`. To change the language, open System Settings › General › Language & Region › Applications, choose RoomyDisk and pick a language, then reopen the app.

## Releases

### Signed releases with automatic updates

`scripts/release.sh` runs on a Mac with a Developer ID certificate. It builds RoomyDisk, signs it with the
hardened runtime, sends it to Apple for notarization, staples the ticket, and writes `appcast.xml`, the
update feed that installed copies read through [Sparkle](https://sparkle-project.org):

```sh
./scripts/release.sh 1.0.0             # signed, notarized build in build/
./scripts/release.sh 1.0.0 --publish   # also publishes GitHub release v1.0.0 with the feed
```

One-time setup on that Mac:

1. Xcode › Settings › Accounts › Manage Certificates › + › **Developer ID Application**.
2. An app-specific password from appleid.apple.com, saved for notarization:
   `xcrun notarytool store-credentials roomydisk --apple-id <email> --team-id <TEAMID>`
3. `gh auth login`, for `--publish`.

The first run creates the update signing key in the login keychain. Keep it (back it up with
`.build/artifacts/sparkle/Sparkle/bin/generate_keys -x <file>`): installed copies accept only updates
signed with that same key. Push the commit before publishing, since the release points at it.

Installed copies check `releases/latest/download/appcast.xml` once a day, and RoomyDisk › Check for Updates…
checks right away. Only release builds carry the update key, so local and CI builds never look for updates.

### Deploying from GitHub Actions

Three deploy workflows. Dev and website run on the organization's self-hosted Mac runner (labels `self-hosted, macOS,
ARM64`). Production runs on GitHub's `macos-26` runner, because a personal repository can't use the organization's:

| Workflow | When it runs | What it publishes |
| --- | --- | --- |
| **Deploy app (dev)** | After every green **Build** of `main`, or by hand | The rolling `dev` pre-release: the app Build just tested, not notarized, no auto-updates. It never becomes "latest", so the website and the update feed keep pointing at production. |
| **Deploy app (production)** | **Actions → Deploy app (production) → Run workflow** (pick `patch`, `minor` or `major`), or pushing a `vX.Y.Z` tag | A signed, notarized `vX.Y.Z` release with `appcast.xml`, made by `scripts/release.sh` in CI. Runs in the `production` environment, so it can wait for your approval. |
| **Deploy website** | Pushes to `main` that change `website/`, or by hand | `website/` to Cloudflare Pages (see `website/README.md`). |

Production needs these Actions secrets: `MACOS_CERTIFICATE_P12` (the Developer ID Application certificate
exported from Keychain Access as .p12, then `base64 -i cert.p12 | pbcopy`), `MACOS_CERTIFICATE_PASSWORD`,
`APPLE_ID`, `APPLE_APP_PASSWORD` (app-specific password) and `SPARKLE_PRIVATE_KEY` (the contents of the file from
`generate_keys -x`). Until they are set it stops at its first step and names the missing ones.

Production releases are published from the public repository `hoangtuanbs/Roomy`, not from this one: this repository
is private, and installed copies, the website and Homebrew download the zip and `appcast.xml` without signing in.
So the secrets, the `production` environment and the workflow run all belong to `hoangtuanbs/Roomy`. Locally, add it
as the `release` remote once (`origin` stays this repository):

```sh
git remote add release https://github.com/hoangtuanbs/Roomy.git
```

Then either run **Deploy app (production)** from the Actions tab of `hoangtuanbs/Roomy`, or tag a commit of `main` and
push the tag there. A tag pushed to `origin` would start the workflow here, where it cannot publish.

```sh
git tag -a v1.0.0 <commit> -m "RoomyDisk 1.0.0"
git push release v1.0.0
```

Locally, `VERSION=1.0.0 BUILD_NUMBER=7 ./scripts/build-app.sh` builds with a version number.

`build/RoomyDisk.app/Contents/MacOS/RoomyDisk --scan <folder>` opens RoomyDisk already scanning a folder. Adding
`--snapshot <file.png>` saves the window as an image and quits. `docs/screenshot.png` and the website's pictures come from the screen tour
(`--tour <dir>`) run on a demo home folder (`CFFIXED_USER_HOME`), so no personal files show.

`RoomyDisk --flow-test <sandbox>` runs the app's flows end to end on the real models and sheets: scanning, Review
and Clean, Compress, Shrink Videos, Smart Clean, Duplicates (files and folders), the Uninstaller, Space Hunters, Cloud Space, the background check and
Quick Clean, Disk Health, CSV export, the space report, the notification routes, Settings and the translations. It prints
`flow: PASS <name>` or `flow: FAIL <name>: <reason>` for each and exits with status 1 when any fails;
`--flow-only <name>,<name>` runs only some. It only runs on a folder inside `$TMPDIR` or `$RUNNER_TEMP` (the Build
workflow makes one with sample files): the features look in `<sandbox>/home` instead of your home folder, settings
go to a separate defaults suite that is removed afterwards, and everything outside the sandbox is blocked. What it
moves to the Trash is moved back into the sandbox at the end; it never empties the Trash.

## Layout

| Path | What it is |
| --- | --- |
| `Sources/RoomyCore` | Scanner, scan tree, safety policy, cleanup, compression, the Smart Clean junk finder, the low-space alert rule, the disk health reader, CSV export and the space report. No UI. |
| `Tests/RoomyCoreTests` | Unit tests, run with `swift test`. They only use temporary folders. |
| `Sources/Roomy` | The SwiftUI app. |
| `Sources/roomy-scan` | Command-line scanner. |
| `scripts/build-app.sh` | Builds and signs the app bundle. |
| `scripts/make-icon.swift` | Draws the app icon and writes `Resources/AppIcon.icns`. |
| `.github/workflows` | Build on every push, and the dev, production and website deploys. |

## Help

Choose **Help → Email Us…** in the app, or write to [hoangtuanbs@proton.me](mailto:hoangtuanbs@proton.me).
Bugs and ideas are also welcome as [GitHub issues](https://github.com/hoangtuanbs/Roomy/issues).

## Support the project

RoomyDisk is free. If it helped you, you can donate in Ethereum (also in the app under **Help → Donate…**):

<img src="docs/donate-qr.png" width="180" alt="QR code for the Ethereum donation address">

`0xF8352b493e7750C03bde4bdA94A203B010933735`

Ethereum (ETH) address. Please double-check the address in your wallet before sending.

## License

MIT, see [LICENSE](LICENSE).

## Author

- hoangtuanbs
- DanaExperts Co. Ltd.
- DanaExperts Finland Oy
