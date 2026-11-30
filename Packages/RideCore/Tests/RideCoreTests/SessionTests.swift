import Foundation
import Testing
@testable import RideCore

@Suite("Navigation state machine")
struct NavigationStateMachineTests {
    let session = SessionID()

    func snapshot(_ state: NavigationState, generation: Int = 0, at seconds: Int, session: SessionID? = nil) -> NavigationSnapshot {
        NavigationSnapshot(session: session ?? self.session, generation: RouteGeneration(generation),
                           observedAt: MonotonicInstant(offset: .seconds(seconds)), state: state)
    }

    @Test func happyPathPreviewActiveArrivalStopped() {
        var machine = NavigationStateMachine()
        #expect(machine.state == .idle)
        machine.begin(session)
        #expect(machine.state == .preview)
        for (i, state) in [NavigationState.preview, .active, .arrived, .stopped].enumerated() {
            #expect(machine.accept(snapshot(state, at: i)) == .success(snapshot(state, at: i)))
            #expect(machine.state == state)
        }
        #expect(machine.accept(snapshot(.active, at: 9)) == .failure(.sessionAlreadyStopped))
    }

    @Test func delayedOldCallbacksAreRejected() {
        var machine = NavigationStateMachine()
        machine.begin(session)
        _ = machine.accept(snapshot(.active, at: 1))
        let next = machine.advanceGeneration()
        #expect(next == RouteGeneration(1))
        #expect(machine.accept(snapshot(.active, generation: 0, at: 5)) == .failure(.obsoleteGeneration))
        #expect(machine.accept(snapshot(.active, generation: 1, at: 3)).isSuccess)
        #expect(machine.accept(snapshot(.active, generation: 1, at: 2)) == .failure(.outOfOrder))
        #expect(machine.accept(snapshot(.active, generation: 1, at: 4, session: SessionID())) == .failure(.wrongSession))
        machine.end()
        #expect(machine.accept(snapshot(.active, generation: 1, at: 6)) == .failure(.noActiveSession))
    }

    @Test func deniedPermissionIsExplicitState() {
        var machine = NavigationStateMachine()
        machine.begin(session)
        _ = machine.accept(snapshot(.failed(.locationPermissionDenied), at: 1))
        #expect(machine.state == .failed(.locationPermissionDenied))
        #expect(!machine.state.allowsGuidance)
    }
}

extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

@Suite("Session coordinator safety rules")
struct SessionCoordinatorTests {
    let clock = ManualClock(wallNow: ISO8601DateFormatter().date(from: "2026-11-11T09:00:00Z")!)
    let transport = FakeTransport()
    let utc = TimeZone(identifier: "UTC")!

    func makeCoordinator(profile: GeneralStatusProfile? = nil) -> (SessionCoordinator, ClusterWritePump) {
        let coordinator = SessionCoordinator(clock: clock, configuration: SessionConfiguration(statusProfile: profile, timeZone: utc))
        let pump = ClusterWritePump(transport: transport, clock: clock, link: responseLink)
        return (coordinator, pump)
    }

    func active(_ c: SessionCoordinator, _ maneuver: Maneuver = .turnLeft, step: Int = 400,
                generation: RouteGeneration? = nil, state: NavigationState = .active) -> NavigationSnapshot {
        NavigationSnapshot(
            session: c.session!, generation: generation ?? c.generation, observedAt: clock.now, state: state,
            step: GuidanceStep(maneuver: maneuver, distanceMetres: step, roadText: "MG Road"),
            remainingMetres: 4_200, remainingSeconds: 600
        )
    }

    /// Completes the outstanding acknowledged write, as CoreBluetooth would.
    func ack(_ pump: ClusterWritePump, _ channel: ClusterChannel = .navigation) {
        pump.didCompleteWrite(on: channel, success: true)
    }

    @Test func newLinkClearsBeforeFreshGuidance() throws {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.receive(active(c))
        c.linkReady(pump)
        ack(pump)
        #expect(transport.navigationWrites.count == 2)
        #expect(transport.navigationWrites[0] == TbtFrame.stop())
        let summary = try #require(TbtFrameSummary(frame: transport.navigationWrites[1]))
        #expect(summary.icon == ClusterIcon.turnLeft)
        #expect(summary.etaHour == 9 && summary.etaMinute == 10 && !summary.isPM)
        #expect(summary.text == "MG Road")
        #expect(c.clearAcknowledged)
    }

    @Test(arguments: [NavigationState.rerouting, .noLocation, .stopped, .failed(.travelModeUnsupported)])
    func nonGuidingStatesClearImmediately(state: NavigationState) {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        ack(pump)
        c.receive(active(c))
        ack(pump)
        clock.advance(by: .milliseconds(100))
        c.receive(NavigationSnapshot(session: c.session!, generation: c.generation, observedAt: clock.now, state: state))
        ack(pump)
        #expect(transport.navigationWrites.last == TbtFrame.stop())
        #expect(c.intent == .clear(.notGuiding(state)))
    }

    @Test func authorizedReroutePacketIsFreshScopedAndClearsBeforeNewGuidance() throws {
        let (c, pump) = makeCoordinator()
        let session = SessionID()
        let id = UUID()
        c.beginSession(session)
        c.linkReady(pump)
        ack(pump)
        var snapshot = active(c)
        snapshot.measurementAt = clock.now
        c.receive(snapshot)
        ack(pump)
        c.beginReroute(id: id, session: SessionID())
        #expect(TbtFrameSummary(frame: transport.navigationWrites.last!)?.icon == ClusterIcon.turnLeft)
        c.beginReroute(id: id, session: session)
        #expect(TbtFrameSummary(frame: transport.navigationWrites.last!)?.icon == ClusterIcon.turnLeft,
                "a recalculation requested on the route keeps the valid turn")
        snapshot.state = .rerouting
        c.receive(snapshot)
        let frame = try #require(transport.navigationWrites.last)
        #expect(frame.count == 48 && frame[1] == 66 && TbtFrame.hasValidChecksum(frame))
        let summary = try #require(TbtFrameSummary(frame: frame))
        #expect(summary.stepText == "0 m" && summary.totalText == "0 m" && summary.text.isEmpty)
        c.endReroute(id: UUID())
        #expect(transport.navigationWrites.last == frame)
        c.endReroute(id: id)
        ack(pump)
        #expect(transport.navigationWrites.last == TbtFrame.stop())
        ack(pump)
        snapshot.state = .active
        c.receive(snapshot)
        #expect(transport.navigationWrites.last == TbtFrame.stop())
        clock.advance(by: .milliseconds(1))
        snapshot.observedAt = clock.now
        snapshot.measurementAt = clock.now
        c.receive(snapshot)
        #expect(TbtFrameSummary(frame: transport.navigationWrites.last!)?.icon == ClusterIcon.turnLeft)
    }

    @Test func rerouteNeedsActualFreshMeasurementAndCannotOutliveSession() {
        let (c, pump) = makeCoordinator()
        let session = SessionID()
        let id = UUID()
        c.beginSession(session)
        c.linkReady(pump)
        ack(pump)
        var snapshot = active(c, state: .rerouting)
        c.receive(snapshot)
        c.beginReroute(id: id, session: session)
        #expect(c.intent == .clear(.stale))
        snapshot.measurementAt = clock.now
        c.receive(snapshot)
        #expect(TbtFrameSummary(frame: transport.navigationWrites.last!)?.icon == 66)
        ack(pump)
        clock.advance(by: .seconds(5))
        c.tick()
        #expect(c.intent == .clear(.stale))
        #expect(transport.navigationWrites.last == TbtFrame.stop())
        c.endSession()
        c.beginSession(SessionID())
        snapshot.session = c.session!
        snapshot.observedAt = clock.now
        snapshot.measurementAt = clock.now
        c.receive(snapshot)
        #expect(c.intent == .clear(.notGuiding(.rerouting)))
    }

    @Test func missingStepAndUnsupportedManeuverClearInsteadOfGuessing() {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        ack(pump)
        c.receive(active(c, .unsupported))
        #expect(c.intent == .clear(.unsupportedManeuver))
        var noStep = active(c)
        noStep.step = nil
        c.receive(noStep)
        #expect(c.intent == .clear(.noStep))
        #expect(transport.navigationWrites == [TbtFrame.stop()], "clear is sent once, not repeated")
    }

    @Test func watchdogClearsStaleGuidanceAndResumesOnFreshData() {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        ack(pump)
        c.receive(active(c))
        ack(pump)
        clock.advance(by: .milliseconds(4_999))
        c.tick()
        ack(pump)
        #expect(c.intent != .clear(.stale), "just under five seconds is still fresh")
        clock.advance(by: .milliseconds(1))
        c.tick()
        ack(pump)
        #expect(c.intent == .clear(.stale), "a measurement exactly five seconds old is stale")
        #expect(transport.navigationWrites.last == TbtFrame.stop())
        c.receive(active(c, .turnRight))
        #expect(TbtFrameSummary(frame: transport.navigationWrites.last!)?.icon == ClusterIcon.turnRight)
    }

    @Test func validQuietGuidanceIsResentNotCleared() {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        ack(pump)
        c.receive(active(c))
        ack(pump)
        let before = transport.navigationWrites.count
        clock.advance(by: .milliseconds(800))
        c.tick()
        ack(pump)
        #expect(transport.navigationWrites.count == before + 1)
        #expect(transport.navigationWrites.last != TbtFrame.stop())
    }

    @Test func lateOldRouteNeverResurrectsArrows() {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        ack(pump)
        let old = active(c, .turnLeft)
        c.replaceRoute()
        #expect(c.receive(old) == .failure(.obsoleteGeneration))
        #expect(c.intent == .clear(.notGuiding(.preview)))
        #expect(transport.navigationWrites == [TbtFrame.stop()])
        #expect(c.rejectedSnapshots == 1)
    }

    @Test func linkLossPurgesAndNeverClaimsClear() {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        c.receive(active(c))
        c.linkLost()
        ack(pump)
        #expect(!c.clearAcknowledged)
        #expect(c.output == .unknownLinkDown)
        c.endSession()
        #expect(transport.navigationWrites == [TbtFrame.stop()], "nothing is written without a link")

        let newPump = ClusterWritePump(transport: transport, clock: clock, link: responseLink)
        c.linkReady(newPump)
        #expect(transport.navigationWrites == [TbtFrame.stop(), TbtFrame.stop()])
    }

    @Test func arrivalShowsDestinationThenStopClears() throws {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        ack(pump)
        c.receive(NavigationSnapshot(session: c.session!, generation: c.generation, observedAt: clock.now, state: .arrived))
        ack(pump)
        #expect(TbtFrameSummary(frame: transport.navigationWrites.last!)?.icon == ClusterIcon.destinationReached)
        c.endSession()
        ack(pump)
        #expect(transport.navigationWrites.last == TbtFrame.stop())
    }

    @Test func outOfRangeValuesAreSuppressed() {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        ack(pump)
        c.receive(active(c, step: -5))
        #expect(c.intent == .clear(.invalidValues(.distanceOutOfRange(-5))))
    }

    @Test func statusHeartbeatOnlyWithProvenProfile() {
        let (c, pump) = makeCoordinator(profile: .v2_89)
        c.linkReady(pump)
        ack(pump)
        #expect(transport.writes.last?.channel == .status)
        #expect(transport.writes.last?.bytes[54] == 1)
        ack(pump, .status)
        clock.advance(by: .seconds(5))
        c.tick()
        #expect(transport.writes.last?.bytes[54] == 2)

        let plain = FakeTransport()
        let quiet = SessionCoordinator(clock: clock)
        quiet.linkReady(ClusterWritePump(transport: plain, clock: clock, link: responseLink))
        #expect(plain.writes.allSatisfy { $0.channel == .navigation })
    }

    @Test func pausedStatusSendsNothingUntilResumed() {
        let (c, pump) = makeCoordinator(profile: .legacy55)
        c.linkReady(pump)
        ack(pump)
        ack(pump, .status)
        let before = transport.writes.count
        c.statusPaused = true
        for _ in 0..<4 {
            clock.advance(by: .seconds(5))
            c.tick()
        }
        #expect(transport.writes.count == before, "no status packet while paused")
        c.statusPaused = false
        #expect(transport.writes.count == before + 1, "resuming sends one straight away")
        #expect(transport.writes.last?.channel == .status)
    }

    @Test func pausingDropsAStatusPacketQueuedBehindAnotherWrite() {
        let (c, pump) = makeCoordinator(profile: .legacy55)
        c.linkReady(pump)
        #expect(transport.writes.map(\.channel) == [.navigation], "the clear is in flight; status waits behind it")
        c.statusPaused = true
        ack(pump)
        #expect(!transport.writes.contains { $0.channel == .status }, "the queued 'no call' packet never goes out")
        c.statusPaused = false
        #expect(transport.writes.last?.channel == .status, "resuming sends a fresh one")
    }

    @Test func riderDisconnectSendsStopLastAndWaitsForItsAcknowledgement() {
        let (c, pump) = makeCoordinator()
        c.beginSession(SessionID())
        c.linkReady(pump)
        ack(pump)
        c.receive(active(c))
        var writesAtRelease: [[UInt8]]?
        c.clearForLinkRelease { writesAtRelease = transport.navigationWrites; c.linkLost() }
        clock.advance(by: .milliseconds(850))
        c.receive(active(c, step: 100))
        c.tick()
        ack(pump) // the guidance in flight, not the final stop
        #expect(writesAtRelease == nil && transport.navigationWrites.last == TbtFrame.stop())
        ack(pump)
        #expect(writesAtRelease?.count == 3 && writesAtRelease?.last == TbtFrame.stop())
        #expect(c.session != nil && c.output == .unknownLinkDown)
    }

    @Test(arguments: [true, false])
    func riderDisconnectWithoutResponseWaitsForHandoffOrOneSecond(_ ready: Bool) {
        let c = SessionCoordinator(clock: clock)
        let pump = ClusterWritePump(transport: transport, clock: clock, link: .init(
            navigationWriteMode: .withoutResponse, statusWriteMode: nil, maximumWriteLength: 244))
        c.beginSession(SessionID())
        c.linkReady(pump)
        c.receive(active(c))
        transport.canSendWriteWithoutResponse = false
        var deliveries: [DashboardDelivery] = []
        c.clearForLinkRelease { deliveries.append(c.delivery); c.linkLost() }
        clock.advance(by: .milliseconds(999))
        c.tick()
        #expect(deliveries.isEmpty)
        if ready { transport.canSendWriteWithoutResponse = true; pump.transportReadyForWriteWithoutResponse() }
        clock.advance(by: .milliseconds(1))
        c.tick()
        #expect(deliveries == [ready ? .clearHandedOffWithoutResponse : .clearPending])
        if ready { #expect(transport.navigationWrites.last == TbtFrame.stop()) }
    }

    @Test func releaseClearDoesNotAnswerAnEarlierBenchRequest() throws {
        let (c, pump) = makeCoordinator()
        c.linkReady(pump)
        ack(pump)
        let id = try #require(c.requestFreshClear())
        c.clearForLinkRelease { c.linkLost() }
        ack(pump)
        ack(pump)
        #expect(c.clearRequestOutcome(id) == .deliveryUncertain)
    }

    @Test func rejectedStatusPacketsDoNotChangeNavigationDeliveryOrTriggerReconnect() {
        let (c, pump) = makeCoordinator(profile: .legacy55)
        var events: [ClusterWriteEvent] = []
        c.onWriteEvent = { events.append($0) }
        c.linkReady(pump)
        ack(pump)
        events = []
        for i in 0..<3 {
            if i != 0 { clock.advance(by: .seconds(5)); c.tick() }
            #expect(pump.inFlightChannel == .status)
            pump.didCompleteWrite(on: .status, success: false)
            #expect(c.delivery == .clearTransportAcknowledged)
        }
        #expect(events == [.failed(.status), .failed(.status), .failed(.status)])
        #expect(transport.navigationWrites == [TbtFrame.stop()])
    }
}
