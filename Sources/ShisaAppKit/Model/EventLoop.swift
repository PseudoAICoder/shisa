import Foundation
import ShisaCore

@MainActor
public final class EventLoop {
    private let model: AppModel
    private let board: NoticeBoard
    private var refresh: Task<Void, Never>?
    private var installation: UUID?
    private var lastReceived = 0
    private var previousByPendingID: [Int: Int] = [:]

    public init(model: AppModel, board: NoticeBoard) {
        self.model = model
        self.board = board
    }

    public func run(_ feed: EventFeed) async {
        await withTaskCancellationHandler {
            await feed.run(refresh: {
                await model.refresh()
                return !model.protocolIncompatible
            }, resume: { installation in
                model.preferences.lastEvent(for: installation)
            }, connected: { installation in
                guard self.installation != installation else { return }
                self.installation = installation
                lastReceived = model.preferences.lastEvent(for: installation)
                previousByPendingID.removeAll()
                board.setInstallation(installation)
            }, handle: { installation, event in
                guard event.id > lastReceived else { return }
                let id = event.id
                previousByPendingID[id] = lastReceived
                lastReceived = id
                await board.handle(event) { [weak self] in
                    self?.handled(id, for: installation)
                }
                refresh = Task { [model] in await model.refresh() }
            })
            await refresh?.value
        } onCancel: {
            feed.stop()
        }
    }

    private func handled(_ id: Int, for installation: UUID) {
        guard self.installation == installation else { return }
        previousByPendingID.removeValue(forKey: id)
        let cursor = previousByPendingID.values.min() ?? lastReceived
        if cursor > model.preferences.lastEvent(for: installation) {
            model.preferences.saveLastEvent(cursor, for: installation)
        }
    }
}
