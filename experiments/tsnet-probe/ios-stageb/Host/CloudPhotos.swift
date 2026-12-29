#if os(iOS)
import BackgroundTasks
import Combine
import Photos
import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import Security
import UIKit

private enum ZPhotoVault {
    static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "ZHeadscale") + ".cloud.photos",
         kSecAttrAccount as String: "webdav",
         kSecAttrSynchronizable as String: false]
    }
    static func load() throws -> ZCloudProfile? {
        var attrs = query
        attrs[kSecReturnData as String] = true
        attrs[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(attrs as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let value = item as? Data,
              let p = try? JSONDecoder().decode(ZCloudProfile.self, from: value),
              var safe = try? ZCloudProfile(address: p.root.absoluteString, login: p.login,
                                           password: p.password, cellular: p.cellular)
        else { throw ZCloudFailure.keychain }
        safe.since = p.since
        return safe
    }
    static func store(_ profile: ZCloudProfile) throws {
        let data = try JSONEncoder().encode(profile)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let result = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if result == errSecSuccess { return }
        guard result == errSecItemNotFound else { throw ZCloudFailure.keychain }
        var add = query
        for (k,v) in attributes { add[k] = v }
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw ZCloudFailure.keychain }
    }
    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ZCloudFailure.keychain }
    }
}

private struct ZPhotoSelection: Transferable {
    let file: URL
    var ext: String { file.pathExtension.lowercased() }
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CloudPhotos", isDirectory: true)

    static func destination(_ suffix: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        let ext = suffix.lowercased()
        guard (1...10).contains(ext.utf8.count),
              ext.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }),
              UTType(filenameExtension: ext)?.conforms(to: .image) == true else { throw ZCloudFailure.photo }
        return directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let target = try destination(received.file.pathExtension)
            do {
                try FileManager.default.copyItem(at: received.file, to: target)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                       ofItemAtPath: target.path)
                return ZPhotoSelection(file: target)
            } catch {
                try? FileManager.default.removeItem(at: target)
                throw error
            }
        }
    }

    static func original(_ asset: PHAsset, allowCloud: Bool) async throws -> ZPhotoSelection {
        guard let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) else {
            throw ZCloudFailure.photo
        }
        let target = try destination((resource.originalFilename as NSString).pathExtension)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowCloud
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: target, options: options)
            return ZPhotoSelection(file: target)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw ZCloudFailure.photo
        }
    }
}

struct ZPhotoLog: Identifiable, Codable {
    let id: UUID
    let time: Date
    let count: Int
    let bytes: Int
    let skipped: Int
    let issue: String?
}

private struct ZPhotoJournal: Codable {
    var sent: Set<String> = []
    var entries: [ZPhotoLog] = []
    static func url(_ scope: String) throws -> URL {
        var folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true).appendingPathComponent("CloudHistory", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return folder.appendingPathComponent(scope + ".json")
    }
    static func restore(_ scope: String) throws -> Self {
        let file = try url(scope)
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }
    func save(_ scope: String) throws {
        do {
            try JSONEncoder().encode(self).write(to: Self.url(scope),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { throw ZCloudFailure.storage }
    }
}

private final class ZPhotoChanges: NSObject, PHPhotoLibraryChangeObserver {
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            if UIApplication.shared.applicationState == .active { ZCloudPhotos.shared.foreground() }
        }
    }
}

@MainActor
final class ZCloudPhotos: ObservableObject {
    static let shared = ZCloudPhotos()
    static let job = "tech.zhanchuraev.zheadscale.photos"
    @Published private(set) var address = ""
    @Published private(set) var login = ""
    @Published private(set) var cellular = false
    @Published private(set) var since: Date?
    @Published private(set) var busy = false
    @Published private(set) var progress = 0
    @Published private(set) var total = 0
    @Published private(set) var history: [ZPhotoLog] = []
    @Published private(set) var failure: ZCloudFailure?
    @Published private(set) var scheduled = false
    @Published var selection: [PhotosPickerItem] = []
    private let watcher = ZPhotoChanges()
    private var observing = false
    private var registered = false
    private var work: Task<Bool, Never>?
    private var activeClient: ZPhotoDAV?
    private var queued = false
    private var scheduleDate: Date?
    private var scope = ""
    var connected: Bool { !scope.isEmpty }

    func register() {
        guard !registered else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.job, using: .main) { task in
            Task { @MainActor in ZCloudPhotos.shared.background(task) }
        }
        // Only the app's own volatile spool. No user folder is ever enumerated.
        try? FileManager.default.removeItem(at: ZPhotoSelection.directory)
        restore()
    }

    private func restore() {
        do {
            if let p = try ZPhotoVault.load() {
                show(p)
                history = try ZPhotoJournal.restore(p.scope).entries
            }
        } catch { failure = (error as? ZCloudFailure) ?? .storage }
    }

    private func show(_ p: ZCloudProfile) {
        address = p.root.absoluteString
        login = p.login
        cellular = p.cellular
        since = p.since
        scope = p.scope
    }

    func connect(address: String, login: String, password: String, cellular: Bool) async {
        guard !connected, !busy else { return }
        busy = true
        failure = nil
        defer { busy = false }
        do {
            let p = try ZCloudProfile(address: address, login: login, password: password, cellular: cellular)
            let client = ZPhotoDAV(p)
            defer { client.close() }
            try await client.check()
            try Task.checkCancellation()
            try ZPhotoVault.store(p)
            restore()
        } catch { failure = (error as? ZCloudFailure) ?? .offline }
    }

    func forget() {
        guard !busy else { return }
        do {
            try ZPhotoVault.remove()
            unschedule()
            if !scope.isEmpty {
                let url = try? ZPhotoJournal.url(scope)
                if let url { try? FileManager.default.removeItem(at: url) }
            }
            scope = ""
            address = ""
            login = ""
            cellular = false
            selection = []
            history = []
            failure = nil
            since = nil
        } catch { failure = .keychain }
    }

    private var allowed: Bool {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return auth == .authorized || auth == .limited
    }

    func setAutomatic(_ enabled: Bool) async {
        guard !busy, connected else { return }
        failure = nil
        busy = true
        do {
            guard var profile = try ZPhotoVault.load(), profile.scope == scope else { throw ZCloudFailure.keychain }
            if enabled && !allowed {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                guard allowed else { throw ZCloudFailure.permission }
            }
            profile.since = enabled ? Date() : nil
            try ZPhotoVault.store(profile)
            show(profile)
            if enabled {
                observe()
                schedule()
            } else {
                unschedule()
            }
        } catch { failure = (error as? ZCloudFailure) ?? .keychain }
        busy = false
    }

    private func observe() {
        if !observing && allowed {
            PHPhotoLibrary.shared().register(watcher)
            observing = true
        }
    }
    private func unschedule() {
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(watcher) }
        observing = false
        queued = false
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.job)
        scheduled = false
        scheduleDate = nil
    }
    private func schedule() {
        guard registered, since != nil else { return }
        if let date = scheduleDate, scheduled, Date().timeIntervalSince(date) < 1800 { return }
        let request = BGProcessingTaskRequest(identifier: Self.job)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 900)
        do {
            try BGTaskScheduler.shared.submit(request)
            scheduled = true
            scheduleDate = Date()
        } catch { scheduled = false }
    }
    private func background(_ task: BGTask) {
        scheduled = false
        restore()
        guard since != nil, allowed else {
            task.setTaskCompleted(success: true)
            return
        }
        schedule()
        guard !busy, let current = begin(auto: true) else {
            task.setTaskCompleted(success: true)
            return
        }
        task.expirationHandler = { current.cancel() }
        Task { @MainActor in
            let result = await current.value
            task.setTaskCompleted(success: result)
        }
    }
    func foreground() {
        if !connected { restore() }
        guard since != nil else { return }
        guard allowed else { failure = .permission; return }
        schedule()
        observe()
        if busy { queued = true; return }
        _ = begin(auto: true)
    }
    func cancel() {
        queued = false
        work?.cancel()
        activeClient?.close()
    }
    func startSelected() { _ = begin(auto: false) }
    func tryAgain() { _ = begin(auto: true) }

    @discardableResult
    private func begin(auto: Bool) -> Task<Bool, Never>? {
        guard connected, !busy, (auto ? since != nil : !selection.isEmpty) else { return nil }
        busy = true
        progress = 0
        total = 0
        failure = nil
        let current = Task { @MainActor in
            let result = await self.transfer(auto: auto)
            self.busy = false
            self.work = nil
            if self.queued {
                self.queued = false
                if UIApplication.shared.applicationState == .active && result {
                    _ = self.begin(auto: true)
                }
            }
            return result
        }
        work = current
        return current
    }

    private static func newAssets(since: Date, seen: Set<String>) async -> [PHAsset] {
        await Task.detached(priority: .utility) {
            let options = PHFetchOptions()
            options.includeHiddenAssets = false
            options.predicate = NSPredicate(format: "creationDate >= %@", since as NSDate)
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let photos = PHAsset.fetchAssets(with: .image, options: options)
            var found: [PHAsset] = []
            photos.enumerateObjects { asset, _, stop in
                if !seen.contains(ZCloudProfile.hash(asset.localIdentifier)) {
                    found.append(asset)
                    if found.count >= 24 { stop.pointee = true }
                }
            }
            return found
        }.value
    }

    private func transfer(auto: Bool) async -> Bool {
        var log = ZPhotoJournal()
        var bytes = 0, skipped = 0
        do {
            guard let p = try ZPhotoVault.load(), p.scope == scope else { throw ZCloudFailure.keychain }
            do { log = try ZPhotoJournal.restore(scope) } catch { failure = .storage; return false }
            var assets: [PHAsset] = []
            if auto {
                guard let start = p.since, allowed else { throw ZCloudFailure.permission }
                assets = await Self.newAssets(since: start, seen: log.sent)
                total = assets.count
            } else {
                total = selection.count
            }
            guard total > 0 else { return true }
            try Task.checkCancellation()
            let client = ZPhotoDAV(p)
            activeClient = client
            defer { client.close(); activeClient = nil }
            try await client.prepare()
            for index in 0..<total {
                try Task.checkCancellation()
                let item: ZPhotoSelection
                if auto {
                    guard allowed else { throw ZCloudFailure.permission }
                    do { item = try await ZPhotoSelection.original(assets[index], allowCloud: p.cellular) }
                    catch { failure = .photo; continue }
                } else {
                    guard let next = selection.first,
                          let picked = try await next.loadTransferable(type: ZPhotoSelection.self) else {
                        throw ZCloudFailure.photo
                    }
                    item = picked
                }
                defer { try? FileManager.default.removeItem(at: item.file) }
                do {
                    try Task.checkCancellation()
                    bytes += try await client.upload(item.file, ext: item.ext)
                } catch ZCloudFailure.duplicate {
                    skipped += 1
                }
                if auto {
                    log.sent.insert(ZCloudProfile.hash(assets[index].localIdentifier))
                } else { selection.removeFirst() }
                progress += 1
                if progress % 8 == 0 { try log.save(scope) }
            }
        } catch {
            failure = Task.isCancelled ? .cancelled : (error as? ZCloudFailure) ?? .offline
            if total == 0 { return false }
        }
        let row = ZPhotoLog(id: UUID(), time: Date(), count: progress - skipped,
                            bytes: bytes, skipped: skipped, issue: failure?.rawValue)
        log.entries.insert(row, at: 0)
        log.entries = Array(log.entries.prefix(12))
        history = log.entries
        do { try log.save(scope) } catch { failure = .storage }
        return failure == nil
    }
}
#endif
