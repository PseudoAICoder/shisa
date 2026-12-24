import Dispatch
import Foundation
import Synchronization

/// Shows `attention` events to the user (contract spec 5.3). The daemon asks the presenters of the platform in order.
public protocol EventPresenter: Sendable {
    func present(_ event: Event) async -> EventPresentation
}

public enum EventPresentation: Sendable {
    case shown
    case submitted
    case unavailable
}

/// The daemon's events: it gives each one an id, keeps the latest `bufferSize`, sends them to the subscribers, and gives
/// those of the level `attention` to the presenters. `report` never waits for a subscriber or a presenter.
public final class EventHub: EventReporter {
    public static let bufferSize = 100

    private struct Subscriber {
        let id: UUID
        let role: CallerRole
        let deliver: @Sendable (Event) -> Void
        let closed: @Sendable () -> Void
    }

    private struct State {
        var nextID: Int
        var upperBound: Int?
        var reserving = false
        var events: [Event] = []
        var subscribers: [Subscriber] = []
        var presenters: [any EventPresenter] = []
        var screenLocked = false
        var atUnlock: [Event] = []
    }

    /// The app, as a presenter sees it: whether it is subscribed, and its answers.
    public let app = AppAudience()

    private let clock: any TimeSource
    private let notShown: @Sendable (Event) -> Void
    private let state: Mutex<State>
    private let delivery = DispatchQueue(label: "shisa.events")

    private let reserve: (@Sendable (Int?) throws -> Range<Int>)?
    private let reservationFailed: @Sendable () -> Void
    private let worker = DispatchQueue(label: "shisa.event-reservations", qos: .utility)
    private let retryDelay: DispatchTimeInterval

    public convenience init(clock: any TimeSource = SystemTimeSource(),
                            notShown: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.init(clock: clock, reserve: nil, notShown: notShown)
    }

    package convenience init(paths: VaultPaths, reservationFailed: @escaping @Sendable () -> Void,
                             notShown: @escaping @Sendable (Event) -> Void) throws {
        let initial: EventIDStore?
        do {
            initial = try EventIDStore(paths: paths)
        } catch EventIDStore.Failure.alreadyOwned {
            throw EventIDStore.Failure.alreadyOwned
        } catch {
            initial = nil
        }
        let store = Mutex(initial)
        self.init(reserve: { bound in
            try store.withLock { ids in
                let owner = try ids ?? EventIDStore(paths: paths)
                ids = owner
                return try owner.reserve(after: bound)
            }
        }, reservationFailed: reservationFailed, notShown: notShown)
    }

    package init(clock: any TimeSource = SystemTimeSource(), reserve: (@Sendable (Int?) throws -> Range<Int>)?,
                 retryDelay: DispatchTimeInterval = .seconds(1), reservationFailed: @escaping @Sendable () -> Void = {},
                 notShown: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.clock = clock
        self.notShown = notShown
        self.reserve = reserve
        self.retryDelay = retryDelay
        self.reservationFailed = reservationFailed
        let initial = reserve.flatMap { try? $0(nil) }
        state = Mutex(State(nextID: initial?.lowerBound ?? 1,
                            upperBound: reserve == nil ? Event.maximumID + 1 : initial?.upperBound))
        if reserve != nil && initial == nil {
            reservationFailed()
            state.withLock { requestReservation(&$0) }
        }
    }

    public func setPresenters(_ presenters: [any EventPresenter]) {
        state.withLock { $0.presenters = presenters }
    }

    public func report(_ draft: EventDraft) {
        post(draft)
    }

    @discardableResult
    public func post(_ draft: EventDraft) -> Event? {
        state.withLock { state in
            guard let upperBound = state.upperBound, state.nextID < upperBound else { return nil }
            let event = Event(id: state.nextID, time: clock.now(), draft)
            state.nextID += 1
            state.events.append(event)
            if state.events.count > Self.bufferSize { state.events.removeFirst(state.events.count - Self.bufferSize) }
            let willPresent = event.level == .attention && !state.presenters.isEmpty
            if willPresent { app.expectAnswer(to: event.id) }
            let subscribers = state.subscribers
            if !subscribers.isEmpty {
                delivery.async { subscribers.forEach { $0.deliver(event) } }
            }
            if willPresent {
                if event.present == .atUnlock && state.screenLocked {
                    state.atUnlock.append(event)
                } else {
                    present(event, with: state.presenters)
                }
            }
            if upperBound - state.nextID <= EventIDStore.blockSize / 2 { requestReservation(&state) }
            if state.nextID == upperBound {
                state.subscribers.removeAll()
                for subscriber in subscribers where subscriber.role == .app { app.left() }
                delivery.async {
                    subscribers.forEach { $0.closed() }
                    self.reservationFailed()
                }
            }
            return event
        }
    }

    private func requestReservation(_ state: inout State) {
        guard reserve != nil, !state.reserving, state.upperBound != Event.maximumID + 1 else { return }
        state.reserving = true
        let upperBound = state.upperBound
        worker.async { [weak self] in self?.extendReservation(after: upperBound) }
    }

    private func extendReservation(after upperBound: Int?) {
        guard let reserve else { return }
        do {
            let range = try reserve(upperBound)
            state.withLock { state in
                if upperBound == nil { state.nextID = range.lowerBound }
                state.upperBound = range.upperBound
                state.reserving = false
            }
        } catch {
            worker.asyncAfter(deadline: .now() + retryDelay) { [weak self] in self?.extendReservation(after: upperBound) }
        }
    }

    /// Opens a stream, sends the retained events selected by `after`, then sends live events. Returns nil when no IDs
    /// are available. The callbacks run in order on the hub's delivery queue.
    public func subscribe(after: Int?, role: CallerRole, opened: @escaping @Sendable () -> Bool,
                          deliver: @escaping @Sendable (Event) -> Void, closed: @escaping @Sendable () -> Void = {}) -> UUID? {
        let id = UUID()
        let active = Mutex(false)
        return state.withLock { state in
            guard let upperBound = state.upperBound, state.nextID < upperBound else { return nil }
            let replay = after.map { after in
                after > (state.events.last?.id ?? 0) ? state.events : state.events.filter { $0.id > after }
            } ?? []
            let send: @Sendable (Event) -> Void = { event in
                if active.withLock({ $0 }) { deliver(event) }
            }
            delivery.async { [weak self] in
                guard opened() else {
                    self?.unsubscribe(id)
                    closed()
                    return
                }
                active.withLock { $0 = true }
                replay.forEach(send)
            }
            state.subscribers.append(Subscriber(id: id, role: role, deliver: send, closed: closed))
            if role == .app { app.arrived() }
            return id
        }
    }

    public func unsubscribe(_ id: UUID) {
        state.withLock { state in
            guard let position = state.subscribers.firstIndex(where: { $0.id == id }) else { return }
            if state.subscribers.remove(at: position).role == .app { app.left() }
        }
    }

    public func screenLocked(_ locked: Bool) {
        state.withLock { state in
            state.screenLocked = locked
            guard !locked else { return }
            for event in state.atUnlock { present(event, with: state.presenters) }
            state.atUnlock = []
        }
    }

    /// Waits until the events so far went to the subscribers' connections.
    public func flush() {
        delivery.sync {}
    }

    private func present(_ event: Event, with presenters: [any EventPresenter]) {
        Task.detached { [app, notShown] in
            defer { app.forget(event.id) }
            for presenter in presenters {
                switch await presenter.present(event) {
                case .shown, .submitted: return
                case .unavailable: continue
                }
            }
            notShown(event)
        }
    }
}

/// Whether the app is subscribed, and its answers to the events that wait for one.
public final class AppAudience: Sendable {
    private struct Question {
        var answer: Bool?
        var waiting: CheckedContinuation<Bool, Never>?
    }

    private struct State {
        var connections = 0
        var questions: [Int: Question] = [:]
    }

    private let state = Mutex(State())

    public var isSubscribed: Bool { state.withLock { $0.connections > 0 } }

    func arrived() {
        state.withLock { $0.connections += 1 }
    }

    func left() {
        state.withLock { $0.connections -= 1 }
    }

    func expectAnswer(to id: Int) {
        state.withLock { $0.questions[id] = Question() }
    }

    func forget(_ id: Int) {
        state.withLock { _ = $0.questions.removeValue(forKey: id) }
    }

    /// Takes the first answer to an event. An answer to an event that waits for none does nothing.
    public func answer(_ id: Int, visible: Bool) {
        let waiting = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard var question = state.questions[id], question.answer == nil else { return nil }
            question.answer = visible
            defer { state.questions[id] = question }
            return question.waiting
        }
        waiting?.resume(returning: visible)
    }

    /// The app's answer to event `id`, or false when none comes within `timeout`.
    func waitForAnswer(to id: Int, timeout: TimeInterval) async -> Bool {
        let limit = Task {
            guard (try? await Task.sleep(for: .seconds(timeout))) != nil else { return }
            answer(id, visible: false)
        }
        defer { limit.cancel() }
        return await withCheckedContinuation { continuation in
            let known = state.withLock { state -> Bool? in
                guard var question = state.questions[id] else { return false }
                if let answer = question.answer { return answer }
                question.waiting = continuation
                state.questions[id] = question
                return nil
            }
            if let known { continuation.resume(returning: known) }
        }
    }
}

/// The first presenter on the Mac (Mac app spec 4): the app gets the event on its subscription and answers with `shown`.
/// When the app is not subscribed, `wake` starts it.
public struct AppPresenter: EventPresenter {
    public static let answerTimeout: TimeInterval = 5

    private let app: AppAudience
    private let timeout: TimeInterval
    private let wake: @Sendable () -> Void

    public init(app: AppAudience, timeout: TimeInterval = answerTimeout, wake: @escaping @Sendable () -> Void) {
        self.app = app
        self.timeout = timeout
        self.wake = wake
    }

    public func present(_ event: Event) async -> EventPresentation {
        if !app.isSubscribed { wake() }
        return await app.waitForAnswer(to: event.id, timeout: timeout) ? .shown : .unavailable
    }
}

/// Submits the events that must never be silent when the app cannot show them.
public struct SecurityProblemPresenter: EventPresenter {
    private let submit: @Sendable (Event) async -> Bool

    public init(submit: @escaping @Sendable (Event) async -> Bool) {
        self.submit = submit
    }

    public func present(_ event: Event) async -> EventPresentation {
        guard event.kind.isSecurityProblem, await submit(event) else { return .unavailable }
        return .submitted
    }
}
