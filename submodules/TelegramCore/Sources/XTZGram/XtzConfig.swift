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
        static let streamerMode = "xtzgram.streamer_mode"
        static let timeWithSeconds = "xtzgram.time_with_seconds"
        static let disableNumberRounding = "xtzgram.disable_number_rounding"
        static let hideStories = "xtzgram.hide_stories"
        static let hideSponsored = "xtzgram.hide_sponsored"
        static let showMessageDetails = "xtzgram.show_message_details"
        static let showRepeatAction = "xtzgram.show_repeat_action"
        static let showRegDate = "xtzgram.show_reg_date"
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

    public static var effectiveHidePhone: Bool {
        return hidePhoneNumber || streamerMode
    }

    public static var showUserIds: Bool {
        get { return bool(forKey: Keys.showUserIds, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.showUserIds) }
    }

    public static var streamerMode: Bool {
        get { return bool(forKey: Keys.streamerMode, defaultValue: false) }
        set { setBool(newValue, forKey: Keys.streamerMode) }
    }

    public static var timeWithSeconds: Bool {
        get { return bool(forKey: Keys.timeWithSeconds, defaultValue: false) }
        set { setBool(newValue, forKey: Keys.timeWithSeconds) }
    }

    public static var disableNumberRounding: Bool {
        get { return bool(forKey: Keys.disableNumberRounding, defaultValue: false) }
        set { setBool(newValue, forKey: Keys.disableNumberRounding) }
    }

    public static var hideStories: Bool {
        get { return bool(forKey: Keys.hideStories, defaultValue: false) }
        set { setBool(newValue, forKey: Keys.hideStories) }
    }

    public static var hideSponsored: Bool {
        get { return bool(forKey: Keys.hideSponsored, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.hideSponsored) }
    }

    public static var showMessageDetails: Bool {
        get { return bool(forKey: Keys.showMessageDetails, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.showMessageDetails) }
    }

    public static var showRepeatAction: Bool {
        get { return bool(forKey: Keys.showRepeatAction, defaultValue: false) }
        set { setBool(newValue, forKey: Keys.showRepeatAction) }
    }

    public static var showRegDate: Bool {
        get { return bool(forKey: Keys.showRegDate, defaultValue: true) }
        set { setBool(newValue, forKey: Keys.showRegDate) }
    }

    public static func displayId(_ id: Int64) -> String {
        let raw = "\(id)"
        if streamerMode && raw.count > 4 {
            return "\(raw.prefix(2))••••\(raw.suffix(2))"
        }
        return raw
    }

    /// Estimates Telegram account registration month/year from numeric User ID.
    public static func estimateRegistrationDate(userId: Int64, isRussian: Bool) -> String? {
        guard userId > 0 else { return nil }
        let points: [(Int64, Int)] = [
            (1_000_000, 2013 * 12 + 8),
            (50_000_000, 2014 * 12 + 6),
            (100_000_000, 2015 * 12 + 4),
            (200_000_000, 2016 * 12 + 2),
            (350_000_000, 2017 * 12 + 1),
            (500_000_000, 2017 * 12 + 11),
            (750_000_000, 2018 * 12 + 11),
            (1_000_000_000, 2019 * 12 + 10),
            (1_500_000_000, 2020 * 12 + 11),
            (2_000_000_000, 2021 * 12 + 9),
            (5_000_000_000, 2022 * 12 + 1),
            (5_500_000_000, 2022 * 12 + 9),
            (6_000_000_000, 2023 * 12 + 5),
            (6_800_000_000, 2024 * 12 + 1),
            (7_500_000_000, 2024 * 12 + 10),
            (8_200_000_000, 2025 * 12 + 8),
            (9_000_000_000, 2026 * 12 + 6)
        ]
        var monthIndex = points.last!.1
        if userId <= points[0].0 {
            monthIndex = points[0].1
        } else {
            for i in 0 ..< (points.count - 1) {
                let (id0, m0) = points[i]
                let (id1, m1) = points[i + 1]
                if userId >= id0 && userId <= id1 {
                    let t = Double(userId - id0) / Double(max(1, id1 - id0))
                    monthIndex = m0 + Int((Double(m1 - m0) * t).rounded())
                    break
                }
            }
        }
        let year = (monthIndex - 1) / 12
        let month = ((monthIndex - 1) % 12) + 1
        let monthsRu = ["янв", "фев", "мар", "апр", "май", "июн", "июл", "авг", "сен", "окт", "ноя", "дек"]
        let monthsEn = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let mName = isRussian ? monthsRu[month - 1] : monthsEn[month - 1]
        return "~\(mName) \(year)"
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
