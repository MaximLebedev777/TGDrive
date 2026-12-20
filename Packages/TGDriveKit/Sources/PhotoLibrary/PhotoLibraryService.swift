import Combine
import Foundation
@preconcurrency import Photos
@preconcurrency import PhotosUI
import StorageManager
import TGDriveModels
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

public enum PhotoAccessStatus: Sendable, Equatable {
    case notDetermined
    case authorized
    case limited
    case denied
    case restricted

    public var canReadPhotos: Bool {
        self == .authorized || self == .limited
    }

    public var localizedTitle: String {
        switch self {
        case .notDetermined: return TGL10n.tr("photos.status.not_determined")
        case .authorized: return TGL10n.tr("photos.status.authorized")
        case .limited: return TGL10n.tr("photos.status.limited")
        case .denied: return TGL10n.tr("photos.status.denied")
        case .restricted: return TGL10n.tr("photos.status.restricted")
        }
    }
}

public struct PhotoAssetDescriptor: Sendable, Equatable, Identifiable {
    public var id: String { localIdentifier }
    public let localIdentifier: String
    public let mediaKind: MediaKind
    public let originalFilename: String
    public let originalUTType: String
    public let estimatedSizeBytes: Int64
    public let creationDate: Date?
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let durationSeconds: Double

    public init(
        localIdentifier: String,
        mediaKind: MediaKind,
        originalFilename: String,
        originalUTType: String,
        estimatedSizeBytes: Int64,
        creationDate: Date?,
        pixelWidth: Int,
        pixelHeight: Int,
        durationSeconds: Double
    ) {
        self.localIdentifier = localIdentifier
        self.mediaKind = mediaKind
        self.originalFilename = originalFilename
        self.originalUTType = originalUTType
        self.estimatedSizeBytes = estimatedSizeBytes
        self.creationDate = creationDate
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
    }
}

/// Manages PhotoKit authorization (Full / Limited / Revoked), lossless original resource export
/// without re-encoding or HEIC->JPEG conversion, restoration into Photos, and user-confirmed deletion.
@MainActor
public final class PhotoLibraryService: NSObject, ObservableObject {
    @Published public private(set) var accessStatus: PhotoAccessStatus
    @Published public private(set) var localPhotosCount: Int = 0
    @Published public private(set) var localVideosCount: Int = 0

    public override init() {
        self.accessStatus = Self.mapStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        super.init()
        PHPhotoLibrary.shared().register(self)
        if accessStatus.canReadPhotos {
            refreshLocalCounts()
        }
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    public func refreshAuthorizationStatus() {
        let updated = Self.mapStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        self.accessStatus = updated
        if updated.canReadPhotos {
            refreshLocalCounts()
        } else {
            localPhotosCount = 0
            localVideosCount = 0
        }
    }

    /// Requests PhotoKit `.readWrite` authorization. Does NOT trigger any automatic upload.
    public func requestAccessIfNeeded() async -> PhotoAccessStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current == .notDetermined {
            let granted = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            let mapped = Self.mapStatus(granted)
            self.accessStatus = mapped
            if mapped.canReadPhotos {
                refreshLocalCounts()
            }
            return mapped
        }
        refreshAuthorizationStatus()
        return accessStatus
    }

    /// Presents iOS's native Limited Photo Library picker so users with `.limited` access can expand selection.
    public func presentLimitedLibraryPicker() {
        #if canImport(UIKit)
        guard accessStatus == .limited,
              let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            return
        }
        var presenter = root
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
        #endif
    }

    public func openSystemSettings() {
        #if canImport(UIKit)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #endif
    }

    public func refreshLocalCounts() {
        guard accessStatus.canReadPhotos else {
            localPhotosCount = 0
            localVideosCount = 0
            return
        }
        let photoOptions = PHFetchOptions()
        photoOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        localPhotosCount = PHAsset.fetchAssets(with: photoOptions).count

        let videoOptions = PHFetchOptions()
        videoOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        localVideosCount = PHAsset.fetchAssets(with: videoOptions).count
    }

    /// Fetches all accessible photos and videos with original resource metadata.
    public nonisolated func fetchAllAssets() async throws -> [PhotoAssetDescriptor] {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw TGDriveError.photoLibraryPermissionDenied
        }

        return await Task.detached(priority: .userInitiated) {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let fetchResult = PHAsset.fetchAssets(with: options)
            var descriptors: [PhotoAssetDescriptor] = []
            descriptors.reserveCapacity(fetchResult.count)

            fetchResult.enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image || asset.mediaType == .video else { return }
                let kind: MediaKind = asset.mediaType == .video ? .video : .photo
                let resources = PHAssetResource.assetResources(for: asset)
                let primary = Self.selectOriginalResource(from: resources, mediaKind: kind)

                let filename = primary?.originalFilename ?? Self.fallbackFilename(for: asset, kind: kind)
                let uti = primary?.uniformTypeIdentifier ?? (kind == .video ? UTType.movie.identifier : UTType.image.identifier)
                let sizeVal = (primary?.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0

                descriptors.append(PhotoAssetDescriptor(
                    localIdentifier: asset.localIdentifier,
                    mediaKind: kind,
                    originalFilename: filename,
                    originalUTType: uti,
                    estimatedSizeBytes: max(0, sizeVal),
                    creationDate: asset.creationDate,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    durationSeconds: asset.duration
                ))
            }
            return descriptors
        }.value
    }

    /// Returns descriptors for only the specified PhotoKit local identifiers that still exist locally.
    public nonisolated func fetchExistingLocalAssets(localIdentifiers: [String]) async -> [String: PhotoAssetDescriptor] {
        guard !localIdentifiers.isEmpty else { return [:] }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [:] }

        return await Task.detached(priority: .utility) {
            let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
            var map: [String: PhotoAssetDescriptor] = [:]
            fetchResult.enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image || asset.mediaType == .video else { return }
                let kind: MediaKind = asset.mediaType == .video ? .video : .photo
                let resources = PHAssetResource.assetResources(for: asset)
                let primary = Self.selectOriginalResource(from: resources, mediaKind: kind)
                let filename = primary?.originalFilename ?? Self.fallbackFilename(for: asset, kind: kind)
                let uti = primary?.uniformTypeIdentifier ?? (kind == .video ? UTType.movie.identifier : UTType.image.identifier)
                let sizeVal = (primary?.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0

                map[asset.localIdentifier] = PhotoAssetDescriptor(
                    localIdentifier: asset.localIdentifier,
                    mediaKind: kind,
                    originalFilename: filename,
                    originalUTType: uti,
                    estimatedSizeBytes: max(0, sizeVal),
                    creationDate: asset.creationDate,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    durationSeconds: asset.duration
                )
            }
            return map
        }.value
    }

    /// Streams the original, unedited, uncompressed PhotoKit asset bytes directly to `destinationURL`.
    /// Preserves original HEIC/RAW/PNG/MOV/MP4 bytes without conversion or loading into RAM.
    public nonisolated func exportOriginalAsset(
        localIdentifier: String,
        to destinationURL: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> (filename: String, uttype: String, fileSize: Int64) {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw TGDriveError.photoLibraryPermissionDenied
        }

        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = assets.firstObject else {
            throw TGDriveError.photoAssetExportFailed(TGL10n.tr("error.asset_not_found"))
        }

        let kind: MediaKind = asset.mediaType == .video ? .video : .photo
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = Self.selectOriginalResource(from: resources, mediaKind: kind) else {
            throw TGDriveError.photoAssetExportFailed(TGL10n.tr("error.asset_resource_missing"))
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { fraction in
            progress?(fraction)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Swift.Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: destinationURL, options: options) { error in
                if let error {
                    continuation.resume(throwing: TGDriveError.photoAssetExportFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            }
        }

        let actualSize = try StreamingHasher.fileSize(at: destinationURL)
        return (resource.originalFilename, resource.uniformTypeIdentifier, actualSize)
    }

    /// Saves a restored original photo or video file directly back into the iOS Photos library,
    /// preserving original format and filename without re-encoding.
    public nonisolated func saveRestoredOriginal(
        fileURL: URL,
        mediaKind: MediaKind,
        originalFilename: String,
        originalUTType: String?
    ) async throws -> String? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw TGDriveError.photoLibraryPermissionDenied
        }

        let placeholderBox = PlaceholderIDBox()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let resourceOptions = PHAssetResourceCreationOptions()
            resourceOptions.originalFilename = originalFilename
            if let originalUTType, !originalUTType.isEmpty {
                resourceOptions.uniformTypeIdentifier = originalUTType
            }
            resourceOptions.shouldMoveFile = false
            let resourceType: PHAssetResourceType = (mediaKind == .video) ? .video : .photo
            request.addResource(with: resourceType, fileURL: fileURL, options: resourceOptions)
            placeholderBox.set(request.placeholderForCreatedAsset?.localIdentifier)
        }
        return placeholderBox.get()
    }

    /// Deletes ONLY the specified verified local PhotoKit assets from the iPhone library.
    /// iOS automatically displays the mandatory system deletion confirmation dialog.
    public nonisolated func deleteLocalAssets(localIdentifiers: [String]) async throws {
        guard !localIdentifiers.isEmpty else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw TGDriveError.photoLibraryPermissionDenied
        }

        let idsToDelete = localIdentifiers
        try await PHPhotoLibrary.shared().performChanges {
            let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: idsToDelete, options: nil)
            if fetchResult.count > 0 {
                PHAssetChangeRequest.deleteAssets(fetchResult)
            }
        }
    }

    // MARK: - Helpers

    private nonisolated static func selectOriginalResource(
        from resources: [PHAssetResource],
        mediaKind: MediaKind
    ) -> PHAssetResource? {
        if mediaKind == .video {
            return resources.first(where: { $0.type == .video })
                ?? resources.first(where: { $0.type == .fullSizeVideo })
                ?? resources.first
        } else {
            // Prefer raw untouched original photo (HEIC/DNG/PNG/JPEG) over edited render
            return resources.first(where: { $0.type == .photo })
                ?? resources.first(where: { $0.type == .alternatePhoto })
                ?? resources.first(where: { $0.type == .fullSizePhoto })
                ?? resources.first
        }
    }

    private nonisolated static func fallbackFilename(for asset: PHAsset, kind: MediaKind) -> String {
        let shortId = asset.localIdentifier.components(separatedBy: "/").first ?? UUID().uuidString
        return kind == .video ? "VIDEO_\(shortId).mov" : "PHOTO_\(shortId).heic"
    }

    private static func mapStatus(_ status: PHAuthorizationStatus) -> PhotoAccessStatus {
        switch status {
        case .notDetermined: return .notDetermined
        case .authorized: return .authorized
        case .limited: return .limited
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .denied
        }
    }
}

extension PhotoLibraryService: PHPhotoLibraryChangeObserver {
    public nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            self?.refreshAuthorizationStatus()
        }
    }
}

private final class PlaceholderIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func set(_ newValue: String?) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
