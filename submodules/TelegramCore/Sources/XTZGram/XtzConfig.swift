import Foundation
import Security
import SwiftSignalKit

public final class XtzConfig {
    private static let defaults = UserDefaults.standard
    private static let revisionPromise = ValuePromise<Int>(0, ignoreRepeated: false)
    private static let lock = NSLock()
    private static var revisionValue: Int = 0

    private enum Keys {
        static let ghostModeEnabled = "xtzgram.ghost_mode_enabled"
        static let suppressOnline = "xtzgram.suppress_online"
        static let suppressTyping = "xtzgram.suppress_typing"
        static let suppressReadReceipts = "xtzgram.suppress_read_receipts"
        static let suppressStoryViews = "xtzgram.suppress_story_views"
        static let allowProtectedCopy = "xtzgram.allow_protected_copy"
        static let keepViewOnceMedia = "xtzgram.keep_view_once_media"
        static let archiveDeletedMessages = "xtzgram.archive_deleted_messages"
        static let archiveEditedMessages = "xtzgram.archive_edited_messages"
        static let hidePhoneNumber = "xtzgram.hide_phone_number"
        static let showUserIds = "xtzgram.show_user_ids"
        static let wsProxyEnabled = "xtzgram.ws_proxy_enabled"
        static let wsProxyPort = "xtzgram.ws_proxy_port"
        static let wsProxySecret = "xtzgram.ws_proxy_secret"
    }

    private static func bool(forKey key: String, defaultValue: Bool) -> Bool {
        if defaults.object(forKey: key) == nil {
            return defaultValue
        }
        return defaults.bool(forKey: key)
    }

    private static func setBool(_ value: Bool, forKey key: String) {
        defaults.set(value, forKey: key)
        notifyChanged()
    }

    public static func notifyChanged() {
        lock.lock()
        revisionValue &+= 1
        let next = revisionValue
        lock.unlock()
        revisionPromise.set(next)
    }

    public static var changesSignal: Signal<Int, NoError> {
        return revisionPromise.get()
    }

    public static var ghostModeEnabled: Bool {
        get { return bool(forKey: Keys.ghostModeEnabled, defaultValue: false) }
        set { setBool(newValue, forKey: Keys.ghostModeEnabled) }
    }

    public static var suppressOnline: Bool {
        get { return bool(forKey: Keys.suppressOnline, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.suppressOnline) }
    }

    public static var suppressTyping: Bool {
        get { return bool(forKey: Keys.suppressTyping, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.suppressTyping) }
    }

    public static var suppressReadReceipts: Bool {
        get { return bool(forKey: Keys.suppressReadReceipts, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.suppressReadReceipts) }
    }

    public static var suppressStoryViews: Bool {
        get { return bool(forKey: Keys.suppressStoryViews, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.suppressStoryViews) }
    }

    public static var allowProtectedCopy: Bool {
        get { return bool(forKey: Keys.allowProtectedCopy, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.allowProtectedCopy) }
    }

    public static var keepViewOnceMedia: Bool {
        get { return bool(forKey: Keys.keepViewOnceMedia, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.keepViewOnceMedia) }
    }

    public static var archiveDeletedMessages: Bool {
        get { return bool(forKey: Keys.archiveDeletedMessages, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.archiveDeletedMessages) }
    }

    public static var archiveEditedMessages: Bool {
        get { return bool(forKey: Keys.archiveEditedMessages, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.archiveEditedMessages) }
    }

    public static var hidePhoneNumber: Bool {
        get { return bool(forKey: Keys.hidePhoneNumber, defaultValue: false) }
        set { setBool(newValue, forKey: Keys.hidePhoneNumber) }
    }

    public static var showUserIds: Bool {
        get { return bool(forKey: Keys.showUserIds, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.showUserIds) }
    }

    public static var wsProxyEnabled: Bool {
        get { return bool(forKey: Keys.wsProxyEnabled, defaultValue: false) }
        set { setBool(newValue, forKey: Keys.wsProxyEnabled) }
    }

    public static var wsProxyPort: Int32 {
        get {
            let val = defaults.integer(forKey: Keys.wsProxyPort)
            return (val >= 1024 && val <= 65000) ? Int32(val) : 1443
        }
        set {
            defaults.set(Int(newValue), forKey: Keys.wsProxyPort)
            notifyChanged()
        }
    }

    public static func getOrCreateWsProxySecret() -> Data {
        if let existing = defaults.string(forKey: Keys.wsProxySecret), existing.count == 32, let data = xtzDataFromHex(existing), data.count == 16 {
            return data
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let data = Data(bytes)
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        defaults.set(hex, forKey: Keys.wsProxySecret)
        return data
    }

    public static var shouldSuppressOnline: Bool {
        return ghostModeEnabled && suppressOnline
    }

    public static var shouldSuppressTyping: Bool {
        return ghostModeEnabled && suppressTyping
    }

    public static var shouldSuppressReadReceipts: Bool {
        return ghostModeEnabled && suppressReadReceipts
    }

    public static var shouldSuppressStoryViews: Bool {
        return ghostModeEnabled && suppressStoryViews
    }
}

private func xtzDataFromHex(_ hex: String) -> Data? {
    let chars = Array(hex)
    guard chars.count % 2 == 0 else {
        return nil
    }
    var out = Data(capacity: chars.count / 2)
    var i = 0
    while i < chars.count {
        guard let byte = UInt8(String(chars[i ..< i + 2]), radix: 16) else {
            return nil
        }
        out.append(byte)
        i += 2
    }
    return out
}
