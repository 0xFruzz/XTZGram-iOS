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
import UndoUI

private enum XtzArchiveFilter: Int {
    case all = 0
    case deleted = 1
    case edited = 2

    var title: String {
        switch self {
        case .all: return "Filter: All"
        case .deleted: return "Filter: Deleted Only"
        case .edited: return "Filter: Edited Only"
        }
    }

    var kindKey: String? {
        switch self {
        case .all: return nil
        case .deleted: return "deleted"
        case .edited: return "edited"
        }
    }

    var next: XtzArchiveFilter {
        switch self {
        case .all: return .deleted
        case .deleted: return .edited
        case .edited: return .all
        }
    }
}

private struct XtzArchiveState: Equatable {
    var query: String = ""
    var filter: XtzArchiveFilter = .all
}

private final class XtzArchiveControllerArguments {
    let updateQuery: (String) -> Void
    let cycleFilter: () -> Void
    let copyEntry: (XtzArchivedMessage) -> Void
    let clearArchive: () -> Void

    init(
        updateQuery: @escaping (String) -> Void,
        cycleFilter: @escaping () -> Void,
        copyEntry: @escaping (XtzArchivedMessage) -> Void,
        clearArchive: @escaping () -> Void
    ) {
        self.updateQuery = updateQuery
        self.cycleFilter = cycleFilter
        self.copyEntry = copyEntry
        self.clearArchive = clearArchive
    }
}

private enum XtzArchiveSection: Int32 {
    case controls
    case items
}

private enum XtzArchiveEntry: ItemListNodeEntry {
    case searchInput(String)
    case filterAction(XtzArchiveFilter)
    case clearAction(Int)
    case emptyNotice
    case message(Int32, XtzArchivedMessage)

    var section: ItemListSectionId {
        switch self {
        case .searchInput, .filterAction, .clearAction:
            return XtzArchiveSection.controls.rawValue
        case .emptyNotice, .message:
            return XtzArchiveSection.items.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .searchInput: return 0
        case .filterAction: return 1
        case .clearAction: return 2
        case .emptyNotice: return 3
        case let .message(index, _): return 100 + index
        }
    }

    static func <(lhs: XtzArchiveEntry, rhs: XtzArchiveEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! XtzArchiveControllerArguments
        switch self {
        case let .searchInput(query):
            return ItemListSingleLineInputItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: NSAttributedString(),
                text: query,
                placeholder: "Search archive...",
                type: .regular(capitalization: false, autocorrection: false),
                clearType: .always,
                sectionId: self.section,
                textUpdated: { text in
                    arguments.updateQuery(text)
                },
                action: {}
            )
        case let .filterAction(filter):
            return ItemListActionItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: filter.title,
                kind: .generic,
                alignment: .natural,
                sectionId: self.section,
                style: .blocks,
                action: {
                    arguments.cycleFilter()
                }
            )
        case let .clearAction(count):
            return ItemListActionItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: "Clear Archive (\(count))",
                kind: count > 0 ? .destructive : .disabled,
                alignment: .natural,
                sectionId: self.section,
                style: .blocks,
                action: {
                    if count > 0 {
                        arguments.clearArchive()
                    }
                }
            )
        case .emptyNotice:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain("No archived messages yet. Deleted and edited messages will appear here automatically."),
                sectionId: self.section
            )
        case let .message(_, entry):
            let formatted = xtzFormatArchivedEntry(entry)
            return ItemListMultilineTextItem(
                presentationData: presentationData,
                text: formatted,
                enabledEntityTypes: [],
                sectionId: self.section,
                style: .blocks,
                action: {
                    arguments.copyEntry(entry)
                }
            )
        }
    }
}

private func xtzFormatArchivedEntry(_ entry: XtzArchivedMessage) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    let dateString = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(entry.archivedAt)))
    let tag = entry.kind == "edited" ? "[EDITED]" : "[DELETED]"
    var header = "\(tag) \(entry.peerTitle)"
    if !entry.senderName.isEmpty && entry.senderName != entry.peerTitle {
        header += " • \(entry.senderName)"
    }
    header += " (\(dateString))"

    var lines: [String] = [header]
    if !entry.mediaSummary.isEmpty {
        lines.append(entry.mediaSummary)
    }
    if !entry.originalText.isEmpty {
        lines.append(entry.originalText)
    }
    if entry.kind == "edited" && !entry.newText.isEmpty {
        lines.append("→ \(entry.newText)")
    }
    return lines.joined(separator: "\n")
}

private func xtzArchiveEntries(state: XtzArchiveState, items: [XtzArchivedMessage], totalCount: Int) -> [XtzArchiveEntry] {
    var entries: [XtzArchiveEntry] = []
    entries.append(.searchInput(state.query))
    entries.append(.filterAction(state.filter))
    entries.append(.clearAction(totalCount))
    if items.isEmpty {
        entries.append(.emptyNotice)
    } else {
        for (idx, item) in items.enumerated() {
            entries.append(.message(Int32(idx), item))
        }
    }
    return entries
}

public func xtzArchiveController(context: AccountContext) -> ViewController {
    let statePromise = ValuePromise(XtzArchiveState(), ignoreRepeated: true)
    let stateValue = Atomic(value: XtzArchiveState())

    var presentControllerImpl: ((ViewController, PresentationContextType) -> Void)?

    let arguments = XtzArchiveControllerArguments(
        updateQuery: { text in
            let updated = stateValue.modify { current in
                var next = current
                next.query = text
                return next
            }
            statePromise.set(updated)
        },
        cycleFilter: {
            let updated = stateValue.modify { current in
                var next = current
                next.filter = current.filter.next
                return next
            }
            statePromise.set(updated)
        },
        copyEntry: { entry in
            let textToCopy = entry.originalText.isEmpty ? entry.mediaSummary : entry.originalText
            UIPasteboard.general.string = textToCopy
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            let undo = UndoOverlayController(
                presentationData: presentationData,
                content: .copy(text: "Copied to clipboard"),
                elevatedLayout: false,
                action: { _ in return false }
            )
            presentControllerImpl?(undo, .current)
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
        statePromise.get(),
        XtzMessageArchive.shared.changesSignal
    )
    |> deliverOnMainQueue
    |> map { presentationData, state, _ -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let items = XtzMessageArchive.shared.entries(
            accountPeerId: context.account.peerId,
            query: state.query,
            kindFilter: state.filter.kindKey,
            limit: 200
        )
        let totalCount = XtzMessageArchive.shared.count(accountPeerId: context.account.peerId)
        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text("Message Archive"),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: ItemListPresentationData(presentationData),
            entries: xtzArchiveEntries(state: state, items: items, totalCount: totalCount),
            style: .blocks,
            animateChanges: false
        )
        return (controllerState, (listState, arguments))
    }

    let controller = ItemListController(context: context, state: signal)
    presentControllerImpl = { [weak controller] target, presentationContext in
        controller?.present(target, in: presentationContext)
    }
    return controller
}

private final class XtzEditHistoryArguments {
    let copyText: (String) -> Void
    init(copyText: @escaping (String) -> Void) {
        self.copyText = copyText
    }
}

private enum XtzEditHistorySection: Int32 {
    case current
    case versions
}

private enum XtzEditHistoryEntry: ItemListNodeEntry {
    case currentHeader(String)
    case currentText(String, String)
    case versionsHeader(String)
    case version(Int32, String, String)

    var section: ItemListSectionId {
        switch self {
        case .currentHeader, .currentText:
            return XtzEditHistorySection.current.rawValue
        case .versionsHeader, .version:
            return XtzEditHistorySection.versions.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .currentHeader: return 0
        case .currentText: return 1
        case .versionsHeader: return 2
        case let .version(index, _, _): return 100 + index
        }
    }

    static func <(lhs: XtzEditHistoryEntry, rhs: XtzEditHistoryEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! XtzEditHistoryArguments
        switch self {
        case let .currentHeader(title), let .versionsHeader(title):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: title, sectionId: self.section)
        case let .currentText(display, raw), let .version(_, display, raw):
            return ItemListMultilineTextItem(
                presentationData: presentationData,
                text: display,
                enabledEntityTypes: [],
                sectionId: self.section,
                style: .blocks,
                action: {
                    arguments.copyText(raw)
                }
            )
        }
    }
}

public func xtzMessageEditHistoryController(context: AccountContext, currentText: String, history: [XtzArchivedMessage]) -> ViewController {
    var presentControllerImpl: ((ViewController, PresentationContextType) -> Void)?

    let arguments = XtzEditHistoryArguments(copyText: { text in
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let undo = UndoOverlayController(
            presentationData: presentationData,
            content: .copy(text: presentationData.strings.Conversation_MessageCopied),
            elevatedLayout: false,
            action: { _ in return false }
        )
        presentControllerImpl?(undo, .current)
    })

    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

    let signal = context.sharedContext.presentationData
    |> deliverOnMainQueue
    |> map { presentationData -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let isRu = presentationData.strings.baseLanguageCode.hasPrefix("ru")
        var entries: [XtzEditHistoryEntry] = []

        entries.append(.currentHeader(isRu ? "ТЕКУЩАЯ ВЕРСИЯ" : "CURRENT VERSION"))
        let currentBody = currentText.isEmpty ? (isRu ? "[Пусто]" : "[Empty]") : currentText
        entries.append(.currentText(currentBody, currentText))

        entries.append(.versionsHeader(isRu ? "ПРЕДЫДУЩИЕ ВЕРСИИ (\(history.count))" : "PREVIOUS VERSIONS (\(history.count))"))
        for (idx, item) in history.enumerated() {
            let dateStr = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(item.archivedAt)))
            let original = item.originalText.isEmpty ? item.mediaSummary : item.originalText
            let display = "[\(dateStr)]\n\(original)"
            entries.append(.version(Int32(idx), display, original))
        }

        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text(isRu ? "История изменений" : "Edit History"),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: ItemListPresentationData(presentationData),
            entries: entries,
            style: .blocks,
            animateChanges: false
        )
        return (controllerState, (listState, arguments))
    }

    let controller = ItemListController(context: context, state: signal)
    presentControllerImpl = { [weak controller] target, presentationContext in
        controller?.present(target, in: presentationContext)
    }
    return controller
}
