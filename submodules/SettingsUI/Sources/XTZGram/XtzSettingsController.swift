import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import ItemListUI
import PresentationDataUtils
import AccountContext
import AlertUI
import UndoUI

private final class XtzSettingsControllerArguments {
    let toggleWsProxy: (Bool) -> Void
    let restartWsProxy: () -> Void
    let applyBerryPlum: () -> Void
    let resetTheme: () -> Void
    let toggleHidePhone: (Bool) -> Void
    let toggleShowUserIds: (Bool) -> Void
    let toggleGhostMode: (Bool) -> Void
    let toggleSuppressOnline: (Bool) -> Void
    let toggleSuppressTyping: (Bool) -> Void
    let toggleSuppressReadReceipts: (Bool) -> Void
    let toggleSuppressStoryViews: (Bool) -> Void
    let toggleAllowProtectedCopy: (Bool) -> Void
    let toggleKeepViewOnce: (Bool) -> Void
    let toggleArchiveDeleted: (Bool) -> Void
    let toggleArchiveEdited: (Bool) -> Void
    let openArchive: () -> Void
    let clearArchive: () -> Void

    init(
        toggleWsProxy: @escaping (Bool) -> Void,
        restartWsProxy: @escaping () -> Void,
        applyBerryPlum: @escaping () -> Void,
        resetTheme: @escaping () -> Void,
        toggleHidePhone: @escaping (Bool) -> Void,
        toggleShowUserIds: @escaping (Bool) -> Void,
        toggleGhostMode: @escaping (Bool) -> Void,
        toggleSuppressOnline: @escaping (Bool) -> Void,
        toggleSuppressTyping: @escaping (Bool) -> Void,
        toggleSuppressReadReceipts: @escaping (Bool) -> Void,
        toggleSuppressStoryViews: @escaping (Bool) -> Void,
        toggleAllowProtectedCopy: @escaping (Bool) -> Void,
        toggleKeepViewOnce: @escaping (Bool) -> Void,
        toggleArchiveDeleted: @escaping (Bool) -> Void,
        toggleArchiveEdited: @escaping (Bool) -> Void,
        openArchive: @escaping () -> Void,
        clearArchive: @escaping () -> Void
    ) {
        self.toggleWsProxy = toggleWsProxy
        self.restartWsProxy = restartWsProxy
        self.applyBerryPlum = applyBerryPlum
        self.resetTheme = resetTheme
        self.toggleHidePhone = toggleHidePhone
        self.toggleShowUserIds = toggleShowUserIds
        self.toggleGhostMode = toggleGhostMode
        self.toggleSuppressOnline = toggleSuppressOnline
        self.toggleSuppressTyping = toggleSuppressTyping
        self.toggleSuppressReadReceipts = toggleSuppressReadReceipts
        self.toggleSuppressStoryViews = toggleSuppressStoryViews
        self.toggleAllowProtectedCopy = toggleAllowProtectedCopy
        self.toggleKeepViewOnce = toggleKeepViewOnce
        self.toggleArchiveDeleted = toggleArchiveDeleted
        self.toggleArchiveEdited = toggleArchiveEdited
        self.openArchive = openArchive
        self.clearArchive = clearArchive
    }
}

private enum XtzSettingsSection: Int32 {
    case wsProxy
    case appearance
    case ghost
    case content
    case archive
    case about
}

private enum XtzSettingsEntry: ItemListNodeEntry {
    case wsProxyHeader
    case wsProxyMaster(Bool)
    case wsProxyStatus(String)
    case wsProxyFooter

    case appearanceHeader
    case applyBerryPlum
    case resetTheme
    case hidePhone(Bool)
    case showUserIds(Bool)
    case appearanceFooter

    case ghostHeader
    case ghostMaster(Bool)
    case suppressOnline(Bool, enabled: Bool)
    case suppressTyping(Bool, enabled: Bool)
    case suppressReadReceipts(Bool, enabled: Bool)
    case suppressStoryViews(Bool, enabled: Bool)
    case ghostFooter

    case contentHeader
    case allowProtectedCopy(Bool)
    case keepViewOnce(Bool)
    case contentFooter

    case archiveHeader
    case archiveDeleted(Bool)
    case archiveEdited(Bool)
    case openArchive(Int)
    case clearArchive(Int)
    case archiveFooter

    case aboutFooter

    var section: ItemListSectionId {
        switch self {
        case .wsProxyHeader, .wsProxyMaster, .wsProxyStatus, .wsProxyFooter:
            return XtzSettingsSection.wsProxy.rawValue
        case .appearanceHeader, .applyBerryPlum, .resetTheme, .hidePhone, .showUserIds, .appearanceFooter:
            return XtzSettingsSection.appearance.rawValue
        case .ghostHeader, .ghostMaster, .suppressOnline, .suppressTyping, .suppressReadReceipts, .suppressStoryViews, .ghostFooter:
            return XtzSettingsSection.ghost.rawValue
        case .contentHeader, .allowProtectedCopy, .keepViewOnce, .contentFooter:
            return XtzSettingsSection.content.rawValue
        case .archiveHeader, .archiveDeleted, .archiveEdited, .openArchive, .clearArchive, .archiveFooter:
            return XtzSettingsSection.archive.rawValue
        case .aboutFooter:
            return XtzSettingsSection.about.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .wsProxyHeader: return 0
        case .wsProxyMaster: return 1
        case .wsProxyStatus: return 2
        case .wsProxyFooter: return 3
        case .appearanceHeader: return 10
        case .applyBerryPlum: return 11
        case .resetTheme: return 12
        case .hidePhone: return 13
        case .showUserIds: return 14
        case .appearanceFooter: return 15
        case .ghostHeader: return 20
        case .ghostMaster: return 21
        case .suppressOnline: return 22
        case .suppressTyping: return 23
        case .suppressReadReceipts: return 24
        case .suppressStoryViews: return 25
        case .ghostFooter: return 26
        case .contentHeader: return 30
        case .allowProtectedCopy: return 31
        case .keepViewOnce: return 32
        case .contentFooter: return 33
        case .archiveHeader: return 40
        case .archiveDeleted: return 41
        case .archiveEdited: return 42
        case .openArchive: return 43
        case .clearArchive: return 44
        case .archiveFooter: return 45
        case .aboutFooter: return 50
        }
    }

    static func <(lhs: XtzSettingsEntry, rhs: XtzSettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! XtzSettingsControllerArguments
        switch self {
        case .wsProxyHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "BUILT-IN WS-PROXY (NO VPN)", sectionId: self.section)
        case let .wsProxyMaster(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Enable WS-Proxy (tg-ws-proxy)", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleWsProxy(value)
            })
        case let .wsProxyStatus(status):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "Bridge Status / Restart", label: status, sectionId: self.section, style: .blocks, action: {
                arguments.restartWsProxy()
            })
        case .wsProxyFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Runs a native local MTProxy-to-WebSocket bridge on 127.0.0.1 tunneling MTProto through wss://kws*.web.telegram.org/apiws with automatic TCP fallback. Works without VPN."), sectionId: self.section)

        case .appearanceHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "XTZGRAM APPEARANCE", sectionId: self.section)
        case .applyBerryPlum:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "Apply Berry Plum Theme", kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.applyBerryPlum()
            })
        case .resetTheme:
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "Reset to Default Night Theme", kind: .neutral, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.resetTheme()
            })
        case let .hidePhone(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Hide Phone Number", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleHidePhone(value)
            })
        case let .showUserIds(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Show User & Chat IDs", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleShowUserIds(value)
            })
        case .appearanceFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Applies XTZGram Berry Plum (#1E1418 / #D4607A) dark accent theme and profile privacy tweaks."), sectionId: self.section)

        case .ghostHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "GHOST MODE", sectionId: self.section)
        case let .ghostMaster(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Ghost Mode", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleGhostMode(value)
            })
        case let .suppressOnline(value, enabled):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Hide Online Status", value: value, enabled: enabled, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleSuppressOnline(value)
            })
        case let .suppressTyping(value, enabled):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Hide Typing & Activity", value: value, enabled: enabled, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleSuppressTyping(value)
            })
        case let .suppressReadReceipts(value, enabled):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Hide Read Receipts & Views", value: value, enabled: enabled, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleSuppressReadReceipts(value)
            })
        case let .suppressStoryViews(value, enabled):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Hide Story Views", value: value, enabled: enabled, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleSuppressStoryViews(value)
            })
        case .ghostFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Suppresses outgoing online status, typing indicators, message read receipts, channel view increments, and story view receipts at the MTProto layer."), sectionId: self.section)

        case .contentHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "CONTENT & MEDIA", sectionId: self.section)
        case let .allowProtectedCopy(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Allow Protected Copy & Forward", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleAllowProtectedCopy(value)
            })
        case let .keepViewOnce(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Keep View-Once & Secret Media", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleKeepViewOnce(value)
            })
        case .contentFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Allows copying/saving content in copy-protected chats locally and prevents view-once media from burning after opening."), sectionId: self.section)

        case .archiveHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "LOCAL MESSAGE ARCHIVE", sectionId: self.section)
        case let .archiveDeleted(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Archive Deleted Messages", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleArchiveDeleted(value)
            })
        case let .archiveEdited(value):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: "Archive Edited Messages", value: value, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggleArchiveEdited(value)
            })
        case let .openArchive(count):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: "Open Message Archive", label: "\(count)", sectionId: self.section, style: .blocks, action: {
                arguments.openArchive()
            })
        case let .clearArchive(count):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: "Clear Local Archive", kind: count > 0 ? .destructive : .disabled, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                if count > 0 {
                    arguments.clearArchive()
                }
            })
        case .archiveFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("Deleted and edited message snapshots are stored locally on this device only, isolated per account."), sectionId: self.section)

        case .aboutFooter:
            return ItemListTextItem(presentationData: presentationData, text: .plain("XTZGram for iOS 13.5-xtz.4 by Fruzz • gram.xtzhub.tech\nBuilt cleanly from official Telegram-iOS."), sectionId: self.section)
        }
    }
}

private func xtzSettingsEntries(archiveCount: Int) -> [XtzSettingsEntry] {
    let ghost = XtzConfig.ghostModeEnabled
    var entries: [XtzSettingsEntry] = []

    entries.append(.wsProxyHeader)
    entries.append(.wsProxyMaster(XtzConfig.wsProxyEnabled))
    entries.append(.wsProxyStatus(XtzWsProxy.shared.statusText()))
    entries.append(.wsProxyFooter)

    entries.append(.appearanceHeader)
    entries.append(.applyBerryPlum)
    entries.append(.resetTheme)
    entries.append(.hidePhone(XtzConfig.hidePhoneNumber))
    entries.append(.showUserIds(XtzConfig.showUserIds))
    entries.append(.appearanceFooter)

    entries.append(.ghostHeader)
    entries.append(.ghostMaster(ghost))
    entries.append(.suppressOnline(XtzConfig.suppressOnline, enabled: ghost))
    entries.append(.suppressTyping(XtzConfig.suppressTyping, enabled: ghost))
    entries.append(.suppressReadReceipts(XtzConfig.suppressReadReceipts, enabled: ghost))
    entries.append(.suppressStoryViews(XtzConfig.suppressStoryViews, enabled: ghost))
    entries.append(.ghostFooter)

    entries.append(.contentHeader)
    entries.append(.allowProtectedCopy(XtzConfig.allowProtectedCopy))
    entries.append(.keepViewOnce(XtzConfig.keepViewOnceMedia))
    entries.append(.contentFooter)

    entries.append(.archiveHeader)
    entries.append(.archiveDeleted(XtzConfig.archiveDeletedMessages))
    entries.append(.archiveEdited(XtzConfig.archiveEditedMessages))
    entries.append(.openArchive(archiveCount))
    entries.append(.clearArchive(archiveCount))
    entries.append(.archiveFooter)

    entries.append(.aboutFooter)
    return entries
}

public func xtzSettingsController(context: AccountContext) -> ViewController {
    var pushControllerImpl: ((ViewController) -> Void)?
    var presentControllerImpl: ((ViewController, PresentationContextType) -> Void)?

    let showToast: (String) -> Void = { text in
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let undo = UndoOverlayController(
            presentationData: presentationData,
            content: .info(title: nil, text: text, timeout: nil, customUndoText: nil),
            elevatedLayout: false,
            action: { _ in return false }
        )
        presentControllerImpl?(undo, .current)
    }

    let arguments = XtzSettingsControllerArguments(
        toggleWsProxy: { value in
            XtzConfig.wsProxyEnabled = value
            XtzWsProxy.shared.syncWithConfig(accountManager: context.sharedContext.accountManager)
            showToast(value ? "WS-Proxy enabled" : "WS-Proxy stopped")
        },
        restartWsProxy: {
            if XtzConfig.wsProxyEnabled {
                XtzWsProxy.shared.restart(accountManager: context.sharedContext.accountManager)
                showToast("WS-Proxy restarted")
            } else {
                XtzConfig.wsProxyEnabled = true
                XtzWsProxy.shared.syncWithConfig(accountManager: context.sharedContext.accountManager)
                showToast("WS-Proxy enabled")
            }
        },
        applyBerryPlum: {
            let themeRef: PresentationThemeReference = .builtin(.nightAccent)
            let berryWallpaper = xtzBerryPlumWallpaper()
            let accent = PresentationThemeAccentColor(
                index: 777,
                baseColor: .custom,
                accentColor: 0xD4607A,
                bubbleColors: [0x6E273F, 0x8C3352],
                wallpaper: berryWallpaper
            )
            let _ = updatePresentationThemeSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                var accents = current.themeSpecificAccentColors
                accents[themeRef.index] = accent
                var wallpapers = current.themeSpecificChatWallpapers
                wallpapers[themeRef.index] = berryWallpaper
                wallpapers[coloredThemeIndex(reference: themeRef, accentColor: accent)] = berryWallpaper
                var autoSwitch = current.automaticThemeSwitchSetting
                autoSwitch.theme = themeRef
                autoSwitch.force = false
                return current
                    .withUpdatedTheme(themeRef)
                    .withUpdatedAutomaticThemeSwitchSetting(autoSwitch)
                    .withUpdatedThemeSpecificAccentColors(accents)
                    .withUpdatedThemeSpecificChatWallpapers(wallpapers)
            }).start()
            showToast("Berry Plum theme applied")
        },
        resetTheme: {
            let themeRef: PresentationThemeReference = .builtin(.night)
            let _ = updatePresentationThemeSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
                var autoSwitch = current.automaticThemeSwitchSetting
                autoSwitch.theme = themeRef
                return current
                    .withUpdatedTheme(themeRef)
                    .withUpdatedAutomaticThemeSwitchSetting(autoSwitch)
            }).start()
            showToast("Default Night theme restored")
        },
        toggleHidePhone: { value in
            XtzConfig.hidePhoneNumber = value
        },
        toggleShowUserIds: { value in
            XtzConfig.showUserIds = value
        },
        toggleGhostMode: { value in
            XtzConfig.ghostModeEnabled = value
        },
        toggleSuppressOnline: { value in
            XtzConfig.suppressOnline = value
        },
        toggleSuppressTyping: { value in
            XtzConfig.suppressTyping = value
        },
        toggleSuppressReadReceipts: { value in
            XtzConfig.suppressReadReceipts = value
        },
        toggleSuppressStoryViews: { value in
            XtzConfig.suppressStoryViews = value
        },
        toggleAllowProtectedCopy: { value in
            XtzConfig.allowProtectedCopy = value
        },
        toggleKeepViewOnce: { value in
            XtzConfig.keepViewOnceMedia = value
        },
        toggleArchiveDeleted: { value in
            XtzConfig.archiveDeletedMessages = value
        },
        toggleArchiveEdited: { value in
            XtzConfig.archiveEditedMessages = value
        },
        openArchive: {
            pushControllerImpl?(xtzArchiveController(context: context))
        },
        clearArchive: {
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            let alert = textAlertController(
                context: context,
                updatedPresentationData: nil,
                title: "Clear Local Archive",
                text: "Delete all locally archived deleted and edited messages for this account?",
                actions: [
                    TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
                    TextAlertAction(type: .defaultDestructiveAction, title: "Clear", action: {
                        XtzMessageArchive.shared.clear(accountPeerId: context.account.peerId)
                    })
                ]
            )
            presentControllerImpl?(alert, .window(.root))
        }
    )

    let signal = combineLatest(
        queue: .mainQueue(),
        context.sharedContext.presentationData,
        XtzConfig.changesSignal,
        XtzMessageArchive.shared.changesSignal
    )
    |> deliverOnMainQueue
    |> map { presentationData, _, _ -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let archiveCount = XtzMessageArchive.shared.count(accountPeerId: context.account.peerId)
        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text("XTZGram"),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: ItemListPresentationData(presentationData),
            entries: xtzSettingsEntries(archiveCount: archiveCount),
            style: .blocks,
            animateChanges: true
        )
        return (controllerState, (listState, arguments))
    }

    let controller = ItemListController(context: context, state: signal)
    pushControllerImpl = { [weak controller] target in
        controller?.push(target)
    }
    presentControllerImpl = { [weak controller] target, presentationContext in
        controller?.present(target, in: presentationContext)
    }
    return controller
}
