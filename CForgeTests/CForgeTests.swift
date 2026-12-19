import Combine
import Foundation
import Testing
@testable import CForge

private actor MockProfileService: ProfileServiceProtocol {
    private var history: [RatingChange] = []
    private var shouldFail = false
    private(set) var requests = 0

    func publish(_ changes: [RatingChange]) { history = changes }
    func failNextRequest() { shouldFail = true }

    func fetchRatingHistory(handle: String) async throws -> [RatingChange] {
        requests += 1
        if shouldFail {
            shouldFail = false
            throw URLError(.notConnectedToInternet)
        }
        return history
    }

    func fetchProfile(handle: String) async throws -> CodeforcesUser { throw URLError(.unsupportedURL) }
    func fetchSolvedCount(handle: String) async throws -> Int { throw URLError(.unsupportedURL) }
}

private final class MockSocket: WebSocketServiceProtocol {
    let updates = PassthroughSubject<WebSocketEvent, Never>()
    var events: AnyPublisher<WebSocketEvent, Never> { updates.eraseToAnyPublisher() }
    var currentState: WebSocketConnectionState { .disconnected }
    var connectionState: AnyPublisher<WebSocketConnectionState, Never> { Just(currentState).eraseToAnyPublisher() }
    func connect(to url: URL) {}
    func disconnect() {}
    func send(_ message: String) async throws {}
}

@MainActor
struct RatingNotificationTests {
    private let service = MockProfileService()
    private let socket = MockSocket()
    private let ticks = PassthroughSubject<Void, Never>()
    private let suite: String
    private let defaults: UserDefaults
    private let model: RatingNotificationViewModel

    init() throws {
        let name = UUID().uuidString
        suite = name
        let storage = try #require(UserDefaults(suiteName: name))
        defaults = storage
        model = RatingNotificationViewModel(
            repository: ProfileRepository(profileService: service, wsService: socket,
                                          modelContainer: PersistenceController(inMemory: true).container),
            defaults: storage, ticks: ticks.eraseToAnyPublisher()
        )
    }

    private func cleanup() {
        model.update(handle: nil, active: false)
        defaults.removePersistentDomain(forName: suite)
    }

    private func change(_ id: Int, delta: Int = 10, handle: String = "Alice") -> RatingChange {
        RatingChange(contestId: id, contestName: "Round \(id)", handle: handle, rank: 5,
                     ratingUpdateTimeSeconds: id, oldRating: 1200, newRating: 1200 + delta)
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func start() async throws {
        model.update(handle: " Alice ", active: true)
        try await waitUntil { self.defaults.data(forKey: "ratingNotification.baseline.alice") != nil }
        #expect(model.alerts.isEmpty)
    }

    @Test(arguments: [15, -20, 0])
    func publishedChange(delta: Int) async throws {
        defer { cleanup() }
        await service.publish([change(1)])
        try await start()
        await service.publish([change(1), change(2, delta: delta)])
        ticks.send(())
        try await waitUntil { self.model.alerts.count == 1 }
        let signed = delta > 0 ? "+\(delta)" : String(delta)
        #expect(model.alerts.first?.message == "Round 2\n1200 → \(1200 + delta) (\(signed))")
        model.update(handle: "Bob", active: true)
        #expect(model.alerts.isEmpty)
    }

    @Test func firstRatingAfterEarlySocketEvent() async throws {
        defer { cleanup() }
        try await start()
        socket.updates.send(.ratingUpdate(handle: "ALICE", newRating: 1210))
        try await waitUntil { await self.service.requests == 2 }
        #expect(model.alerts.isEmpty)
        await service.publish([change(1)])
        ticks.send(())
        try await waitUntil { self.model.alerts.first?.id == 1 }
        model.dismissAlert()
        for expected in 4...5 {
            socket.updates.send(.ratingUpdate(handle: "Alice", newRating: 1210))
            try await waitUntil { await self.service.requests == expected }
        }
        model.update(handle: "alice", active: false)
        model.update(handle: "alice", active: true)
        model.update(handle: "alice", active: true)
        try await waitUntil { await self.service.requests == 6 }
        await service.publish([change(1), change(2)])
        ticks.send(())
        try await waitUntil { self.model.alerts.last?.id == 2 }
        #expect(model.alerts.map(\.id) == [2])
        #expect(await service.requests == 7)
    }

    @Test func failureKeepsBaselineAndOtherHandlesAreIgnored() async throws {
        defer { cleanup() }
        await service.publish([change(1)])
        try await start()
        await service.publish([change(3), change(2), change(2), change(4, handle: "Bob")])
        socket.updates.send(.ratingUpdate(handle: "Bob", newRating: 1210))
        try await Task.sleep(for: .milliseconds(150))
        #expect(await service.requests == 1)
        await service.failNextRequest()
        ticks.send(())
        try await waitUntil { await self.service.requests == 2 }
        #expect(model.alerts.isEmpty)
        ticks.send(())
        try await waitUntil { !self.model.alerts.isEmpty }
        #expect(model.alerts.map(\.id) == [2, 3])
    }
}
