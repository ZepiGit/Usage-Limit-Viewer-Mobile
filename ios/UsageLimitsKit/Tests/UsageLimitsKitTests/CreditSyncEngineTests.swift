import XCTest
@testable import UsageLimitsKit

/// An automatic credit sync that joins a running pass, when that pass is cancelled by its owner.
///
/// The background task and the app's own refresh both reach `CreditSyncEngine.sync`; the later
/// one joins the running pass. When the system ends the background task, the pass is cancelled
/// for its owner only: the app's refresh that joined it still has to get balances, or that pass
/// loses its credits and alerts. A provider read held until the test lets it go fixes the order.
final class CreditSyncEngineTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("credit-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Holds the first balance read until released and answers every later one at once. Once
    /// let through, a read whose task was cancelled ends with that cancellation, as a request
    /// does when the task that sent it is cancelled.
    private actor HeldProvider: CreditProvider {
        nonisolated let providerID = CreditProviderID.deepseek
        private(set) var arrivals = 0
        private var released = false
        private var held: CheckedContinuation<Void, Never>?
        private var arrivalWaiter: CheckedContinuation<Void, Never>?

        func fetchBalances(key: String, attributes: [String: String]) async throws -> [CreditBalance] {
            arrivals += 1
            arrivalWaiter?.resume()
            arrivalWaiter = nil
            if !released { await withCheckedContinuation { held = $0 } }
            try Task.checkCancellation()
            return [CreditBalance(currency: "USD", amount: 12)]
        }

        /// Returns once the first read has reached the provider.
        func waitForFirstArrival() async {
            guard arrivals == 0 else { return }
            await withCheckedContinuation { arrivalWaiter = $0 }
        }

        func release() {
            released = true
            held?.resume()
            held = nil
        }
    }

    private func world() async throws -> (CreditSyncEngine, HeldProvider, CreditRepository) {
        let provider = HeldProvider()
        let repository = CreditRepository(directory: directory)
        try await repository.upsert(CreditAccount(
            id: "credit-deepseek", provider: .deepseek, label: "DeepSeek",
            credentialReference: "ref-credit", createdAt: Date(timeIntervalSince1970: 0)))
        let engine = CreditSyncEngine(
            providers: [.deepseek: provider],
            credentials: InMemoryCredentialStore(credentials: ["ref-credit": OAuthCredentials(accessToken: "key")]),
            repository: repository, now: { Date(timeIntervalSince1970: 1_757_000_000) })
        return (engine, provider, repository)
    }

    private static func outcome(_ task: Task<Void, any Error>) async -> (any Error)? {
        do {
            try await task.value
            return nil
        } catch {
            return error
        }
    }

    func testAJoinerRunsItsOwnPassWhenThePassItJoinedIsCancelledByItsOwner() async throws {
        let (engine, provider, repository) = try await world()

        await SerialScheduling.run {
            let background = Task { try await engine.sync(automatic: true) }
            await provider.waitForFirstArrival()
            let joiner = Task { try await engine.sync(automatic: true) }
            await SerialScheduling.settle()
            // The system ends the background task while the app's refresh waits on its pass.
            background.cancel()
            await provider.release()

            let backgroundError = await Self.outcome(background)
            let joinerError = await Self.outcome(joiner)
            XCTAssertTrue(backgroundError is CancellationError, "the owner's pass ends cancelled")
            XCTAssertNil(joinerError, "the joiner was not cancelled and must not inherit it")
        }

        let arrivals = await provider.arrivals
        XCTAssertEqual(arrivals, 2, "the joiner reads the balance in a pass of its own")
        let entry = await repository.entries().first
        XCTAssertEqual(entry?.snapshot?.status, .ok)
        XCTAssertEqual(entry?.snapshot?.balances, [CreditBalance(currency: "USD", amount: 12)])
    }

    func testACancelledJoinerStillEndsCancelled() async throws {
        let (engine, provider, repository) = try await world()

        await SerialScheduling.run {
            let background = Task { try await engine.sync(automatic: true) }
            await provider.waitForFirstArrival()
            let joiner = Task { try await engine.sync(automatic: true) }
            await SerialScheduling.settle()
            background.cancel()
            joiner.cancel()
            await provider.release()

            let backgroundError = await Self.outcome(background)
            let joinerError = await Self.outcome(joiner)
            XCTAssertTrue(backgroundError is CancellationError)
            XCTAssertTrue(joinerError is CancellationError, "a cancelled caller ends cancelled")
        }

        let arrivals = await provider.arrivals
        XCTAssertEqual(arrivals, 1, "a cancelled joiner starts no pass of its own")
        let entry = await repository.entries().first
        XCTAssertNil(entry?.snapshot, "no pass recorded a balance")
    }

    /// The other way round: the app's refresh owns the pass and the background task joins it,
    /// then expires. The pass succeeds for its owner; the expired waiter must not report that
    /// success as its own and go on to publish and alert.
    func testAWaiterCancelledWhileThePassItJoinedSucceedsEndsCancelled() async throws {
        let (engine, provider, repository) = try await world()

        await SerialScheduling.run {
            let foreground = Task { try await engine.sync(automatic: true) }
            await provider.waitForFirstArrival()
            let background = Task { try await engine.sync(automatic: true) }
            await SerialScheduling.settle()
            background.cancel()
            await provider.release()

            let foregroundError = await Self.outcome(foreground)
            let backgroundError = await Self.outcome(background)
            XCTAssertNil(foregroundError, "the owner was not cancelled and completes its pass")
            XCTAssertTrue(backgroundError is CancellationError, "the expired waiter ends cancelled")
        }

        let arrivals = await provider.arrivals
        XCTAssertEqual(arrivals, 1, "the waiter starts no pass of its own")
        let entry = await repository.entries().first
        XCTAssertEqual(entry?.snapshot?.status, .ok, "the owner's balance is stored")
        XCTAssertEqual(entry?.snapshot?.balances, [CreditBalance(currency: "USD", amount: 12)])
    }
}
