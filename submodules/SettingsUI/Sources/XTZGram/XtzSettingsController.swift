import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext
import AlertUI

private final class XtzSettingsControllerArguments {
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
    case ghost
    case content
    case archive
    case about
}

private enum XtzSettingsEntry: ItemListNodeEntry {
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
        case .ghostHeader: return 0
        case .ghostMaster: return 1
        case .suppressOnline: return 2
        case .suppressTyping: return 3
        case .suppressReadReceipts: return 4
        case .suppressStoryViews: return 5
        case .ghostFooter: return 6
        case .contentHeader: return 10
        case .allowProtectedCopy: return 11
        case .keepViewOnce: return 12
        case .contentFooter: return 13
        case .archiveHeader: return 20
        case .archiveDeleted: return 21
        case .archiveEdited: return 22
        case .openArchive: return 23
        case .clearArchive: return 24
        case .archiveFooter: return 25
        case .aboutFooter: return 30
        }
    }

    static func <(lhs: XtzSettingsEntry, rhs: XtzSettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! XtzSettingsControllerArguments
        switch self {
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
            return ItemListTextItem(presentationData: presentationData, text: .plain("XTZGram for iOS 13.5-xtz.1 — Built from official Telegram-iOS."), sectionId: self.section)
        }
    }
}

private func xtzSettingsEntries(archiveCount: Int) -> [XtzSettingsEntry] {
    let ghost = XtzConfig.ghostModeEnabled
    var entries: [XtzSettingsEntry] = []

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
    var presentControllerImpl: ((ViewController) -> Void)?

    let arguments = XtzSettingsControllerArguments(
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
            presentControllerImpl?(alert)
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
    presentControllerImpl = { [weak controller] target in
        controller?.present(target, in: .window(.root))
    }
    return controller
}
