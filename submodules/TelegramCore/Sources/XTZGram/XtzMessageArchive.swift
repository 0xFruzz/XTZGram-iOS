import Foundation
import Postbox
import SwiftSignalKit

public struct XtzArchivedMessage: Codable, Equatable {
    public let id: String
    public let kind: String
    public let peerId: Int64
    public let peerTitle: String
    public let senderName: String
    public let messageId: Int32
    public let originalText: String
    public let newText: String
    public let mediaSummary: String
    public let messageTimestamp: Int32
    public let archivedAt: Int64

    public init(
        id: String,
        kind: String,
        peerId: Int64,
        peerTitle: String,
        senderName: String,
        messageId: Int32,
        originalText: String,
        newText: String,
        mediaSummary: String,
        messageTimestamp: Int32,
        archivedAt: Int64
    ) {
        self.id = id
        self.kind = kind
        self.peerId = peerId
        self.peerTitle = peerTitle
        self.senderName = senderName
        self.messageId = messageId
        self.originalText = originalText
        self.newText = newText
        self.mediaSummary = mediaSummary
        self.messageTimestamp = messageTimestamp
        self.archivedAt = archivedAt
    }
}

private struct XtzMessageKey: Hashable {
    let peerId: Int64
    let messageId: Int32
}

public final class XtzMessageArchive {
    public static let shared = XtzMessageArchive()

    private let maxEntriesPerAccount = 2000
    private let queue = DispatchQueue(label: "tech.xtzhub.xtzgram.archive", qos: .utility)
    private let indexLock = NSLock()
    private var cache: [Int64: [XtzArchivedMessage]] = [:]
    private var deletedIndex: [Int64: Set<XtzMessageKey>] = [:]
    private var editIndex: [Int64: [XtzMessageKey: [XtzArchivedMessage]]] = [:]
    private var loadedIndexAccounts: Set<Int64> = []
    private let revisionPromise = ValuePromise<Int>(0, ignoreRepeated: false)
    private var revisionValue: Int = 0

    private init() {
    }

    private func ensureIndexLoadedLocked(accountKey: Int64) {
        if self.loadedIndexAccounts.contains(accountKey) {
            return
        }
        self.loadedIndexAccounts.insert(accountKey)
        let url = self.storageURL(accountKey: accountKey)
        var deletedSet = Set<XtzMessageKey>()
        var editsMap: [XtzMessageKey: [XtzArchivedMessage]] = [:]
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([XtzArchivedMessage].self, from: data) {
            for item in decoded {
                let key = XtzMessageKey(peerId: item.peerId, messageId: item.messageId)
                if item.kind == "deleted" {
                    deletedSet.insert(key)
                } else if item.kind == "edited" {
                    editsMap[key, default: []].append(item)
                }
            }
        }
        self.deletedIndex[accountKey] = deletedSet
        self.editIndex[accountKey] = editsMap
    }

    public func isDeleted(accountPeerId: PeerId, messageId: MessageId) -> Bool {
        guard messageId.namespace == Namespaces.Message.Cloud else {
            return false
        }
        let accountKey = accountPeerId.toInt64()
        let key = XtzMessageKey(peerId: messageId.peerId.toInt64(), messageId: messageId.id)
        self.indexLock.lock()
        defer { self.indexLock.unlock() }
        self.ensureIndexLoadedLocked(accountKey: accountKey)
        return self.deletedIndex[accountKey]?.contains(key) ?? false
    }

    public func editHistory(accountPeerId: PeerId, messageId: MessageId) -> [XtzArchivedMessage] {
        guard messageId.namespace == Namespaces.Message.Cloud else {
            return []
        }
        let accountKey = accountPeerId.toInt64()
        let key = XtzMessageKey(peerId: messageId.peerId.toInt64(), messageId: messageId.id)
        self.indexLock.lock()
        defer { self.indexLock.unlock() }
        self.ensureIndexLoadedLocked(accountKey: accountKey)
        return self.editIndex[accountKey]?[key] ?? []
    }

    public func editCount(accountPeerId: PeerId, messageId: MessageId) -> Int {
        guard messageId.namespace == Namespaces.Message.Cloud else {
            return 0
        }
        let accountKey = accountPeerId.toInt64()
        let key = XtzMessageKey(peerId: messageId.peerId.toInt64(), messageId: messageId.id)
        self.indexLock.lock()
        defer { self.indexLock.unlock() }
        self.ensureIndexLoadedLocked(accountKey: accountKey)
        return self.editIndex[accountKey]?[key]?.count ?? 0
    }

    public var changesSignal: Signal<Int, NoError> {
        return self.revisionPromise.get()
    }

    private func storageURL(accountKey: Int64) -> URL {
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = baseDir.appendingPathComponent("XTZGram", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
        return dir.appendingPathComponent("archive_\(accountKey).json", isDirectory: false)
    }

    private func loadLocked(accountKey: Int64) -> [XtzArchivedMessage] {
        if let cached = self.cache[accountKey] {
            return cached
        }
        let url = self.storageURL(accountKey: accountKey)
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([XtzArchivedMessage].self, from: data) {
            self.cache[accountKey] = decoded
            return decoded
        }
        self.cache[accountKey] = []
        return []
    }

    private func saveLocked(accountKey: Int64, entries: [XtzArchivedMessage]) {
        self.cache[accountKey] = entries
        let url = self.storageURL(accountKey: accountKey)
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
        self.revisionValue &+= 1
        let next = self.revisionValue
        self.revisionPromise.set(next)
    }

    private static func peerDisplayName(_ peer: Peer?) -> String {
        guard let peer = peer else {
            return ""
        }
        if let user = peer as? TelegramUser {
            let parts = [user.firstName, user.lastName].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty {
                return parts.joined(separator: " ")
            }
            if let address = user.addressName, !address.isEmpty {
                return "@\(address)"
            }
        } else if let group = peer as? TelegramGroup {
            if !group.title.isEmpty {
                return group.title
            }
        } else if let channel = peer as? TelegramChannel {
            if !channel.title.isEmpty {
                return channel.title
            }
        }
        return peer.debugDisplayTitle
    }

    private static func summarizeMedia(_ mediaList: [Media]) -> String {
        for media in mediaList {
            if media is TelegramMediaImage {
                return "[Photo]"
            } else if let file = media as? TelegramMediaFile {
                if file.isInstantVideo {
                    return "[Video Message]"
                } else if file.isVoice {
                    return "[Voice]"
                } else if file.isVideo {
                    return "[Video]"
                } else if file.isSticker || file.isAnimatedSticker {
                    return "[Sticker]"
                } else if file.isMusic {
                    return "[Audio]"
                } else if let name = file.fileName, !name.isEmpty {
                    return "[File: \(name)]"
                } else {
                    return "[File]"
                }
            } else if media is TelegramMediaMap {
                return "[Location]"
            } else if media is TelegramMediaContact {
                return "[Contact]"
            } else if media is TelegramMediaPoll {
                return "[Poll]"
            } else if media is TelegramMediaExpiredContent {
                return "[Expired Media]"
            }
        }
        return ""
    }

    @discardableResult
    internal func recordDeleted(accountPeerId: PeerId, message: Message, transaction: Transaction) -> Bool {
        guard XtzConfig.archiveDeletedMessages else {
            return false
        }
        guard message.id.namespace == Namespaces.Message.Cloud else {
            return false
        }
        if message.media.contains(where: { $0 is TelegramMediaAction }) {
            return false
        }
        let mediaSummary = XtzMessageArchive.summarizeMedia(message.media)
        if message.text.isEmpty && mediaSummary.isEmpty {
            return false
        }
        let peerTitle = XtzMessageArchive.peerDisplayName(transaction.getPeer(message.id.peerId))
        let senderName = XtzMessageArchive.peerDisplayName(message.author ?? transaction.getPeer(message.id.peerId))
        let accountKey = accountPeerId.toInt64()
        let now = Int64(Date().timeIntervalSince1970)
        let key = XtzMessageKey(peerId: message.id.peerId.toInt64(), messageId: message.id.id)
        self.indexLock.lock()
        self.ensureIndexLoadedLocked(accountKey: accountKey)
        self.deletedIndex[accountKey, default: []].insert(key)
        self.indexLock.unlock()

        let entry = XtzArchivedMessage(
            id: "del_\(message.id.peerId.toInt64())_\(message.id.id)_\(now)",
            kind: "deleted",
            peerId: message.id.peerId.toInt64(),
            peerTitle: peerTitle.isEmpty ? "Chat \(message.id.peerId.toInt64())" : peerTitle,
            senderName: senderName.isEmpty ? "Unknown" : senderName,
            messageId: message.id.id,
            originalText: message.text,
            newText: "",
            mediaSummary: mediaSummary,
            messageTimestamp: message.timestamp,
            archivedAt: now
        )
        self.queue.async {
            var list = self.loadLocked(accountKey: accountKey)
            if list.contains(where: { $0.kind == "deleted" && $0.peerId == entry.peerId && $0.messageId == entry.messageId }) {
                return
            }
            list.insert(entry, at: 0)
            if list.count > self.maxEntriesPerAccount {
                list = Array(list.prefix(self.maxEntriesPerAccount))
            }
            self.saveLocked(accountKey: accountKey, entries: list)
        }
        return true
    }

    internal func recordEdited(accountPeerId: PeerId, previous: Message, newText: String, transaction: Transaction) {
        guard XtzConfig.archiveEditedMessages else {
            return
        }
        guard previous.id.namespace == Namespaces.Message.Cloud else {
            return
        }
        if previous.text == newText {
            return
        }
        if previous.text.isEmpty && newText.isEmpty {
            return
        }
        let mediaSummary = XtzMessageArchive.summarizeMedia(previous.media)
        let peerTitle = XtzMessageArchive.peerDisplayName(transaction.getPeer(previous.id.peerId))
        let senderName = XtzMessageArchive.peerDisplayName(previous.author ?? transaction.getPeer(previous.id.peerId))
        let accountKey = accountPeerId.toInt64()
        let now = Int64(Date().timeIntervalSince1970)
        let entry = XtzArchivedMessage(
            id: "edit_\(previous.id.peerId.toInt64())_\(previous.id.id)_\(now)_\(UUID().uuidString.prefix(6))",
            kind: "edited",
            peerId: previous.id.peerId.toInt64(),
            peerTitle: peerTitle.isEmpty ? "Chat \(previous.id.peerId.toInt64())" : peerTitle,
            senderName: senderName.isEmpty ? "Unknown" : senderName,
            messageId: previous.id.id,
            originalText: previous.text,
            newText: newText,
            mediaSummary: mediaSummary,
            messageTimestamp: previous.timestamp,
            archivedAt: now
        )
        let key = XtzMessageKey(peerId: previous.id.peerId.toInt64(), messageId: previous.id.id)
        self.indexLock.lock()
        self.ensureIndexLoadedLocked(accountKey: accountKey)
        var existingEdits = self.editIndex[accountKey]?[key] ?? []
        existingEdits.insert(entry, at: 0)
        self.editIndex[accountKey, default: [:]][key] = existingEdits
        self.indexLock.unlock()

        self.queue.async {
            var list = self.loadLocked(accountKey: accountKey)
            list.insert(entry, at: 0)
            if list.count > self.maxEntriesPerAccount {
                list = Array(list.prefix(self.maxEntriesPerAccount))
            }
            self.saveLocked(accountKey: accountKey, entries: list)
        }
    }

    public func entries(accountPeerId: PeerId, query: String = "", kindFilter: String? = nil, limit: Int = 200) -> [XtzArchivedMessage] {
        let accountKey = accountPeerId.toInt64()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return self.queue.sync {
            let all = self.loadLocked(accountKey: accountKey)
            var result: [XtzArchivedMessage] = []
            result.reserveCapacity(min(all.count, limit))
            for item in all {
                if let kindFilter = kindFilter, !kindFilter.isEmpty, item.kind != kindFilter {
                    continue
                }
                if !trimmed.isEmpty {
                    let hay = "\(item.peerTitle) \(item.senderName) \(item.originalText) \(item.newText) \(item.mediaSummary)".lowercased()
                    if !hay.contains(trimmed) {
                        continue
                    }
                }
                result.append(item)
                if result.count >= limit {
                    break
                }
            }
            return result
        }
    }

    public func count(accountPeerId: PeerId) -> Int {
        let accountKey = accountPeerId.toInt64()
        return self.queue.sync {
            return self.loadLocked(accountKey: accountKey).count
        }
    }

    public func clear(accountPeerId: PeerId) {
        let accountKey = accountPeerId.toInt64()
        self.indexLock.lock()
        self.deletedIndex[accountKey] = []
        self.editIndex[accountKey] = [:]
        self.loadedIndexAccounts.insert(accountKey)
        self.indexLock.unlock()
        self.queue.async {
            self.saveLocked(accountKey: accountKey, entries: [])
        }
    }
}
