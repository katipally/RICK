import AppKit
import Contacts
import CoreGraphics
import Photos
import RChat
import RComputer
import RHome
import RStore
import RTools
import ScreenCaptureKit

/// The system-facing side of `MentionSeams`. Each call is cheap or runs off the main thread, and none of them asks for a permission by itself.
extension MentionSeams {
    private static let contacts = LiveContacts.shared
    private static let askedScreen = "mentionAskedScreenRecording"

    static func live(database: RickDatabase, store: AttachmentStore) -> MentionSeams {
        var seams = MentionSeams()
        seams.contactsAccess = {
            switch CNContactStore.authorizationStatus(for: .contacts) {
            case .authorized: .granted
            case .notDetermined: .notDetermined
            default: .denied
            }
        }
        seams.requestContacts = { await contacts.requestAccess() }
        seams.contacts = contacts
        seams.photosAccess = {
            switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
            case .authorized, .limited: .granted
            case .notDetermined: .notDetermined
            default: .denied
            }
        }
        seams.requestPhotos = { _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        seams.searchPhotos = { await PhotoLibrarySearch.shared.search($0) }
        seams.photoImages = { await PhotoLibrarySearch.images(ref: $0) }
        seams.screenAccess = {
            if ComputerPermissions.current.screenRecording { return .granted }
            return UserDefaults.standard.bool(forKey: askedScreen) ? .denied : .notDetermined
        }
        seams.requestScreen = {
            UserDefaults.standard.set(true, forKey: askedScreen)
            ComputerPermissions.requestScreenRecording()
        }
        seams.windows = { openWindows() }
        seams.windowImage = { await windowImage($0) }
        seams.recentAttachments = { await RecentAttachments.list(in: database) }
        seams.savedContent = { await RecentAttachments.content(of: $0, in: database, store: store) }
        return seams
    }

    /// On-screen app windows, frontmost first, without Rick's own and without apps whose screens Rick never reads. O(w) for w windows.
    private static func openWindows() -> [WindowInfo] {
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = ProcessInfo.processInfo.processIdentifier
        return listed.compactMap { window in
            guard window[kCGWindowLayer as String] as? Int == 0, (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = window[kCGWindowNumber as String] as? UInt32, let pid = window[kCGWindowOwnerPID as String] as? Int32, pid != own,
                  let owner = window[kCGWindowOwnerName as String] as? String else { return nil }
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            let title = window[kCGWindowName as String] as? String
            guard !SensitiveApps.covers(bundleID: bundleID, name: owner), !SensitiveApps.hidesWindow(bundleID: bundleID, title: title) else { return nil }
            return WindowInfo(id: id, owner: owner, title: title ?? "", bundleID: bundleID)
        }
    }

    private static func windowImage(_ info: WindowInfo) async -> Attachment? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == info.id }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let longest = max(window.frame.width, window.frame.height, 1) * CGFloat(filter.pointPixelScale)
        let fit = min(AttachmentLoader.maxImageDimension / longest, 1) * CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.width = max(1, Int(window.frame.width * fit))
        config.height = max(1, Int(window.frame.height * fit))
        config.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
        return AttachmentLoader.loadImage(NSImage(cgImage: image, size: .zero), filename: info.title.isEmpty ? info.owner : "\(info.owner) \(info.title)")
    }
}

/// Searches the Photos library by file name and album name; PhotoKit has no title field to search. The names of the newest `scanCap` photos are read and folded once and kept.
actor PhotoLibrarySearch {
    static let shared = PhotoLibrarySearch()
    static let scanCap = 3_000
    static let albumCap = 3
    static let photoCap = 8
    private var names: [String: (name: String, folded: String)] = [:]

    private static func fold(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

    /// Albums whose name contains `query`, then photos whose file name does, newest first. O(a + s) for a albums and s scanned photos, with one resource read per photo the first time.
    func search(_ query: String) -> [PhotoHit] {
        let needle = Self.fold(query)
        var hits: [PhotoHit] = []
        for type in [PHAssetCollectionType.album, .smartAlbum] {
            let albums = PHAssetCollection.fetchAssetCollections(with: type, subtype: .any, options: nil)
            for index in 0..<albums.count where hits.count < Self.albumCap {
                let album = albums.object(at: index)
                guard let title = album.localizedTitle, Self.fold(title).contains(needle) else { continue }
                let count = PHAsset.fetchAssets(in: album, options: nil).count
                if count > 0 { hits.append(PhotoHit(ref: "album:" + album.localIdentifier, title: title, date: nil, count: count)) }
            }
        }
        let assets = PHAsset.fetchAssets(with: Self.newestImages(limit: Self.scanCap))
        var photos = 0
        for index in 0..<assets.count where photos < Self.photoCap {
            if index % 64 == 0, Task.isCancelled { break }
            let asset = assets.object(at: index)
            let known = names[asset.localIdentifier] ?? {
                let name = PHAssetResource.assetResources(for: asset).first?.filename ?? ""
                return (name, Self.fold(name))
            }()
            names[asset.localIdentifier] = known
            guard known.folded.contains(needle) else { continue }
            hits.append(PhotoHit(ref: "photo:" + asset.localIdentifier, title: known.name, date: asset.creationDate, count: 1))
            photos += 1
        }
        return hits
    }

    private static func newestImages(limit: Int) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        options.fetchLimit = limit
        return options
    }

    /// The image of a `photo:` ref, or the newest `albumCap` of an `album:` ref.
    static func images(ref: String) async -> [Attachment] {
        let id = String(ref.drop { $0 != ":" }.dropFirst())
        var assets: [PHAsset] = []
        if ref.hasPrefix("photo:") {
            let found = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil)
            assets = (0..<found.count).map { found.object(at: $0) }
        } else if let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject {
            let found = PHAsset.fetchAssets(in: album, options: newestImages(limit: albumCap))
            assets = (0..<found.count).map { found.object(at: $0) }
        }
        var attachments: [Attachment] = []
        for asset in assets {
            if let attachment = await image(of: asset) { attachments.append(attachment) }
        }
        return attachments
    }

    /// Sized to the attachment limit before it leaves the library; an iCloud original is downloaded when needed.
    private static func image(of asset: PHAsset) async -> Attachment? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let edge = AttachmentLoader.maxImageDimension
        let name = PHAssetResource.assetResources(for: asset).first?.filename ?? "Photo"
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: edge, height: edge), contentMode: .aspectFit, options: options) { image, info in
                guard image == nil || info?[PHImageResultIsDegradedKey] as? Bool != true else { return }
                continuation.resume(returning: image.flatMap { AttachmentLoader.loadImage($0, filename: name) })
            }
        }
    }
}
