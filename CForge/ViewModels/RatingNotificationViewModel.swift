import Combine
import Foundation

@MainActor
final class RatingNotificationViewModel: ObservableObject {
    struct RatingAlert: Identifiable {
        let id: Int
        let message: String

        init(change: RatingChange) {
            id = change.contestId
            let difference = change.newRating - change.oldRating
            let signed = difference > 0 ? "+\(difference)" : String(difference)
            message = "\(change.contestName)\n\(change.oldRating) → \(change.newRating) (\(signed))"
        }
    }

    // Several contests may have the same second-resolution publication time.
    private struct Baseline: Codable {
        var timestamp = 0
        var contestIDs: Set<Int> = []
    }

    @Published private(set) var alerts: [RatingAlert] = []
    private let repository: ProfileRepository
    private let defaults: UserDefaults
    private let ticks: AnyPublisher<Void, Never>
    private var account: String?
    private var monitoring: Task<Void, Never>?
    private var isMonitoring = false

    init(
        repository: ProfileRepository = ProfileRepository(),
        defaults: UserDefaults = .standard,
        ticks: AnyPublisher<Void, Never> = Timer.publish(every: 60, on: .main, in: .common)
            .autoconnect().map { _ in () }.eraseToAnyPublisher()
    ) {
        self.repository = repository
        self.defaults = defaults
        self.ticks = ticks
    }

    deinit {
        monitoring?.cancel()
    }

    func dismissAlert() {
        if !alerts.isEmpty { alerts.removeFirst() }
    }

    func update(handle: String?, active: Bool) {
        let normalized = handle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let shouldMonitor = active && !normalized.isEmpty
        guard account != normalized || isMonitoring != shouldMonitor else { return }
        if account != normalized { alerts.removeAll() }
        account = normalized
        isMonitoring = shouldMonitor
        let previous = monitoring
        previous?.cancel()
        guard shouldMonitor else { return }

        monitoring = Task { [weak self, repository, ticks] in
            // Finish disconnecting the previous session before opening another socket.
            await previous?.value
            guard !Task.isCancelled else { return }
            let (checks, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let subscription = repository.ratingUpdated
                .filter { $0.0.lowercased() == normalized }
                .map { _ in () }
                .merge(with: ticks)
                .sink { continuation.yield(()) }
            await repository.connectWebSocket(handle: normalized)
            continuation.yield(())
            for await _ in checks {
                guard !Task.isCancelled else { break }
                do {
                    let history = try await repository.fetchPublishedRatingHistory(handle: normalized)
                    guard !Task.isCancelled else { break }
                    self?.process(history, handle: normalized)
                } catch {
                    // Keep the last successful baseline and retry on the next tick or event.
                    continue
                }
            }
            subscription.cancel()
            await repository.disconnectWebSocket()
        }
    }

    private func process(_ history: [RatingChange], handle: String) {
        let key = "ratingNotification.baseline.\(handle)"
        let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Baseline.self, from: $0) }
        var baseline = saved ?? Baseline()
        var pending: [RatingAlert] = []
        for change in history.sorted(by: { $0.ratingUpdateTimeSeconds < $1.ratingUpdateTimeSeconds }) {
            let time = change.ratingUpdateTimeSeconds
            guard change.handle.lowercased() == handle, time >= baseline.timestamp else { continue }
            if time > baseline.timestamp {
                baseline = Baseline(timestamp: time)
            }
            guard baseline.contestIDs.insert(change.contestId).inserted else { continue }
            if saved != nil { pending.append(RatingAlert(change: change)) }
        }
        guard saved == nil || !pending.isEmpty else { return }
        if let data = try? JSONEncoder().encode(baseline) {
            defaults.set(data, forKey: key)
        }
        if !pending.isEmpty { alerts.append(contentsOf: pending) }
    }
}
