import Foundation
import Testing
@testable import RideCore

/// Synthetic geometry in metres east (x) / north (y) of a fixed origin.
private let origin = (lat: 12.97, lng: 77.59)

func at(_ x: Double, _ y: Double) -> Coordinate {
    Coordinate(latitude: origin.lat + y / 110_574,
               longitude: origin.lng + x / (cos(origin.lat * .pi / 180) * 111_320))!
}

/// North 500 m, right (east) 400 m, left (north) 400 m, arrive. Shaped like a real
/// MapKit route: a zero-length first step, and each instruction describing the
/// maneuver at the end of its step's line.
let cityRoute = PlannedRoute(steps: [
    PlannedStep(points: [at(0, 0)], instructions: ""),
    PlannedStep(points: [at(0, 0), at(0, 250), at(0, 500)], instructions: "Turn right onto First Cross"),
    PlannedStep(points: [at(0, 500), at(400, 500)], instructions: "Turn left onto Second Main"),
    PlannedStep(points: [at(400, 500), at(400, 900)], instructions: "Arrive at the destination"),
], expectedTravelSeconds: 260)

@Suite("Maneuver classifier")
struct ManeuverClassifierTests {
    typealias G = ManeuverClassifier.Geometry

    func classify(_ text: String, near: Double?, far: Double? = nil, side: DrivingSide = .left)
        -> (Maneuver, RoundaboutDirection?) {
        ManeuverClassifier.classify(ManeuverClassifier.cues(text), G(near: near, far: far), drivingSide: side)
    }

    @Test func readsEnglishCues() {
        #expect(ManeuverClassifier.cues("Turn right onto Left Bank Road") == .init(kind: .turn, side: .right))
        #expect(ManeuverClassifier.cues("Keep left at the fork") == .init(kind: .keep, side: .left))
        #expect(ManeuverClassifier.cues("At the roundabout, take the 2nd exit onto MG Road").kind == .roundabout)
        #expect(ManeuverClassifier.cues("Make a U-turn").kind == .uTurn)
        #expect(ManeuverClassifier.cues("The destination is on your left").kind == .arrive)
        #expect(ManeuverClassifier.cues("Take exit 4 toward Hosur").kind == .ramp)
        #expect(ManeuverClassifier.cues("Gire à direita").kind == nil)
    }

    @Test func readsSpanishCues() {
        #expect(ManeuverClassifier.cues("Gira a la derecha hacia Avenida Izquierda") == .init(kind: .turn, side: .right))
        #expect(ManeuverClassifier.cues("Gira a la izquierda por Calle Derecha") == .init(kind: .turn, side: .left))
        #expect(ManeuverClassifier.cues("Mantente a la izquierda en la bifurcación") == .init(kind: .keep, side: .left))
        let roundabout = ManeuverClassifier.cues("En la rotonda, toma la segunda salida hacia Av. Bolívar")
        #expect(roundabout.kind == .roundabout)
        #expect(roundabout.exit == 2)
        #expect(ManeuverClassifier.cues("En la redoma, continúa recto").continues)
        #expect(ManeuverClassifier.cues("Haz un cambio de sentido").kind == .uTurn)
        #expect(ManeuverClassifier.cues("El destino está a tu derecha").kind == .arrive)
        #expect(ManeuverClassifier.cues("Toma la salida 4 hacia Caracas").kind == .ramp)
        #expect(ManeuverClassifier.cues("Gira ligeramente a la derecha") == .init(kind: .slight, side: .right))
        #expect(ManeuverClassifier.cues("Gira pronunciadamente a la izquierda") == .init(kind: .sharp, side: .left))
        #expect(classify("Gira a la derecha hacia X", near: 88, side: .right).0 == .turnRight)
        #expect(classify("Gira a la izquierda hacia X", near: 88, side: .right).0 != .turnLeft)
    }

    @Test func geometryAndTextAgree() {
        #expect(classify("Turn right onto X", near: 88).0 == .turnRight)
        #expect(classify("Turn left onto X", near: -92).0 == .turnLeft)
        #expect(classify("Turn left onto X", near: -140).0 == .sharpLeft)
        #expect(classify("Bear right", near: 25).0 == .slightRight)
        #expect(classify("Keep left", near: -5).0 == .keepLeft)
        #expect(classify("Continue onto X", near: 8).0 == .straight)
    }

    /// Real Silk Board route (2026-11-12): "Keep right onto Outer Ring Road" where the road bends 35 degrees left.
    @Test func forkTextSideWinsOverRoadBend() {
        #expect(classify("Keep right onto Outer Ring Road", near: -35, far: -35).0 == .keepRight)
        #expect(classify("Take exit 2 on the left", near: 20).0 == .rampLeft)
        #expect(classify("Turn right onto X", near: -35).0 == .unsupported, "turns still need agreement")
    }

    @Test func conflictsAreSuppressed() {
        #expect(classify("Turn left onto X", near: 90).0 == .unsupported)
        #expect(classify("Continue onto X", near: 80).0 == .unsupported)
        #expect(classify("Turn onto X", near: 3).0 == .unsupported)
        #expect(classify("Keep onto X", near: 2).0 == .unsupported)
    }

    @Test func doubleBendsAreSuppressed() {
        #expect(classify("Turn left", near: -40, far: 20).0 == .unsupported)
        #expect(classify("", near: -40, far: -5).0 == .unsupported, "no text: unlabelled roundabout-like bend")
        #expect(classify("", near: -85, far: -80).0 == .turnLeft)
        #expect(classify("Gire", near: 30, far: 28).0 == .slightRight)
    }

    @Test func roundaboutDirectionFromFarAngle() {
        #expect(classify("At the roundabout, take the 2nd exit", near: -40, far: 4) == (.roundaboutClockwise, .straight))
        #expect(classify("At the roundabout, take the 3rd exit", near: -40, far: 95) == (.roundaboutClockwise, .right))
        #expect(classify("At the roundabout, take the 1st exit", near: -40, far: -70) == (.roundaboutClockwise, .left))
        #expect(classify("At the roundabout, take the exit", near: 20, far: -130, side: .right)
            == (.roundaboutCounterClockwise, .sharpLeft))
        #expect(classify("At the roundabout, take the exit", near: -40, far: nil).0 == .unsupported)
    }

    @Test func uTurnSideFollowsTrafficSide() {
        #expect(classify("Make a U-turn", near: 178).0 == .uTurnRight)
        #expect(classify("Make a U-turn", near: 178, side: .right).0 == .uTurnLeft)
        #expect(classify("Make a U-turn to the left", near: 178).0 == .uTurnLeft)
    }
}

@Suite("Guidance engine")
struct GuidanceEngineTests {
    let session = SessionID()
    var engine: GuidanceEngine { GuidanceEngine(route: cityRoute, session: session, generation: RouteGeneration(3))! }

    func fix(_ x: Double, _ y: Double, accuracy: Double = 5, t: Int) -> LocationFix {
        LocationFix(coordinate: at(x, y), horizontalAccuracy: accuracy,
                    observedAt: MonotonicInstant(offset: .seconds(t)))
    }

    @Test func plansManeuversFromGeometryAndText() {
        let e = engine
        #expect(e.maneuvers.map(\.maneuver) == [.turnRight, .turnLeft, .arrival])
        #expect(e.maneuvers.map { Int($0.along.rounded()) } == [500, 900, 1300])
        #expect(e.maneuvers.map(\.road) == ["First Cross", "Second Main", nil])
        #expect(abs(e.totalMetres - 1300) < 1)
    }

    @Test func tracksProgressStepAndEta() throws {
        let e = engine
        let s = e.update(fix(6, 200, t: 1)).snapshot
        #expect(s.state == .active)
        #expect(s.generation == RouteGeneration(3))
        let step = try #require(s.step)
        #expect(step.maneuver == .turnRight && step.distanceMetres == 300 && step.roadText == "First Cross")
        #expect(s.remainingMetres == 1100)
        #expect(s.remainingSeconds == 220)

        let after = e.update(fix(120, 497, t: 30)).snapshot
        #expect(after.step?.maneuver == .turnLeft)
        #expect(after.step?.distanceMetres == 280)
    }

    @Test(arguments: [50.0, 50.1])
    func fixesRespectTheAccuracyBoundary(_ accuracy: Double) {
        #expect(engine.update(fix(0, 200, accuracy: accuracy, t: 1)).snapshot.state == (accuracy == 50 ? .active : .noLocation))
    }

    @Test func progressNeverRunsBackwards() {
        let e = engine
        _ = e.update(fix(0, 300, t: 1))
        let back = e.update(fix(0, 280, t: 2)).snapshot
        #expect(back.step?.distanceMetres == 200)
    }

    @Test func leavingTheRouteRequestsThrottledReroute() {
        let e = engine
        _ = e.update(fix(0, 200, t: 0))
        #expect(e.update(fix(100, 250, t: 1)).snapshot.state == .active)
        #expect(e.update(fix(100, 260, t: 2)).requestReroute == false)
        let third = e.update(fix(100, 270, t: 3))
        #expect(third.snapshot.state == .rerouting && third.requestReroute)
        #expect(e.update(fix(110, 280, t: 4)).requestReroute == false)
        #expect(e.update(fix(110, 290, t: 17)).requestReroute == false)
        #expect(e.update(fix(110, 300, t: 18)).requestReroute)
        let back = e.update(fix(0, 320, t: 19)).snapshot
        #expect(back.state == .active)
    }

    @Test func refreshingOneMeasurementNeverCountsAsLeavingTheRoute() throws {
        let e = engine
        #expect(e.refresh(at: MonotonicInstant(offset: .seconds(1))) == nil, "nothing measured yet")
        _ = e.update(fix(0, 200, t: 0))
        let off = e.update(fix(100, 250, t: 1))
        #expect(off.snapshot.state == .active && !off.requestReroute)
        for t in 2...10 {
            let refreshed = try #require(e.refresh(at: MonotonicInstant(offset: .seconds(t))))
            #expect(refreshed.state == .active)
            #expect(refreshed.observedAt == MonotonicInstant(offset: .seconds(t)))
            #expect(refreshed.step == off.snapshot.step)
        }
        #expect(e.update(fix(100, 260, t: 11)).requestReroute == false, "only the second real off-route fix")
        #expect(e.update(fix(100, 270, t: 12)).requestReroute)
    }

    @Test func snappingIgnoresDistantPartsOfTheRoute() {
        let e = engine
        _ = e.update(fix(0, 10, t: 0))
        for t in 1...3 { _ = e.update(fix(400, 880, t: t)) }
        #expect(e.progressMetres < 20, "a fix near the destination must not teleport progress")
    }

    /// North 300 m, a U-turn, back south `separation` metres to the east, then left (east).
    func uTurnRoute(separation: Double) -> PlannedRoute {
        PlannedRoute(steps: [
            PlannedStep(points: [at(0, 0)], instructions: ""),
            PlannedStep(points: [at(0, 0), at(0, 300)], instructions: "Make a U-turn"),
            PlannedStep(points: [at(0, 300), at(separation, 300), at(separation, 100)],
                        instructions: "Turn left onto Second Main"),
            PlannedStep(points: [at(separation, 100), at(separation + 200, 100)], instructions: "Arrive at the destination"),
        ], expectedTravelSeconds: 60)
    }

    @Test(arguments: [12.0, 0.0])
    func aUTurnWhoseWayBackRunsBesideTheWayInIsNotSkipped(separation: Double) throws {
        // A median U-turn: the way back is inside the snapping window and only a few metres off.
        let e = try #require(GuidanceEngine(route: uTurnRoute(separation: separation), session: session,
                                            generation: RouteGeneration(0)))
        #expect(e.maneuvers.map(\.maneuver) == [.uTurnRight, .turnLeft, .arrival])
        let turnAt = try #require(e.maneuvers.first?.along)
        var t = 0
        // 15 m/s up to the turn; with the legs apart, the fix 150 m before it lands 7 m towards the way back.
        for y in stride(from: 0.0, to: 300, by: 15) {
            let x = separation > 0 && y == 150 ? 7.0 : 0
            let s = e.update(fix(x, y, t: t)).snapshot
            t += 1
            #expect(s.state == .active && s.step?.maneuver == .uTurnRight,
                    "y \(y): \(s.state), \(String(describing: s.step?.maneuver))")
            #expect(e.progressMetres <= turnAt, "y \(y): progress \(e.progressMetres)")
        }
        for down in stride(from: 0.0, to: 200, by: 15) {
            let update = e.update(fix(separation, 300 - down, t: t))
            t += 1
            #expect(update.snapshot.state == .active && !update.requestReroute, "\(down) m back")
            #expect(update.snapshot.step?.maneuver == .turnLeft, "\(down) m back")
        }
    }

    @Test func waitingAtAUTurnKeepsItAndAFixAlreadyRoundItMovesOn() throws {
        let e = try #require(GuidanceEngine(route: uTurnRoute(separation: 12), session: session,
                                            generation: RouteGeneration(0)))
        for (t, y) in stride(from: 0.0, through: 285, by: 15).enumerated() { _ = e.update(fix(0, y, t: t)) }
        // Waiting 15 m short of the turn, with fixes just behind the progress and 7 m towards the way back.
        for t in 20...22 {
            #expect(e.update(fix(7, 283, t: t)).snapshot.step?.maneuver == .uTurnRight, "t \(t)")
        }
        // The next fix is already 18 m back down the other side.
        let round = e.update(fix(12, 282, t: 23)).snapshot
        #expect(round.state == .active && round.step?.maneuver == .turnLeft)
    }

    @Test func arrivalIsStickyAndPoorFixesAreNoLocation() {
        let e = engine
        #expect(e.update(fix(0, 100, accuracy: -1, t: 0)).snapshot.state == .noLocation)
        #expect(e.update(fix(0, 100, accuracy: 80, t: 1)).snapshot.state == .noLocation)
        _ = e.update(fix(0, 400, t: 2))
        _ = e.update(fix(300, 500, t: 3))
        _ = e.update(fix(400, 700, t: 4))
        #expect(e.update(fix(400, 880, t: 5)).snapshot.state == .arrived)
        #expect(e.update(fix(0, 0, t: 6)).snapshot.state == .arrived)
    }

    @Test func roundaboutRouteGetsDirection() throws {
        let route = PlannedRoute(steps: [
            PlannedStep(points: [at(0, 0), at(0, 300)], instructions: "At the roundabout, take the 2nd exit onto Ring Road"),
            PlannedStep(points: [at(0, 300), at(-15, 315), at(0, 330), at(0, 500)],
                        instructions: "Arrive at the destination"),
        ], expectedTravelSeconds: 60)
        let e = try #require(GuidanceEngine(route: route, session: session, generation: RouteGeneration(0)))
        #expect(e.maneuvers.first?.maneuver == .roundaboutClockwise)
        #expect(e.maneuvers.first?.roundaboutDirection == .straight)
        #expect(e.maneuvers.first?.road == "Ring Road")
    }

    @Test func rejectsDegenerateRoutes() {
        #expect(GuidanceEngine(route: PlannedRoute(steps: [], expectedTravelSeconds: 10),
                               session: session, generation: RouteGeneration(0)) == nil)
        #expect(GuidanceEngine(route: PlannedRoute(steps: [PlannedStep(points: [at(0, 0)], instructions: "")],
                                                   expectedTravelSeconds: 10),
                               session: session, generation: RouteGeneration(0)) == nil)
    }

    @Test func replayDrivesDashboardAndOldRouteCannotResurrect() throws {
        let clock = ManualClock()
        let transport = FakeTransport()
        let c = SessionCoordinator(clock: clock)
        let pump = ClusterWritePump(transport: transport, clock: clock, link: ClusterLinkInfo(
            navigationWriteMode: .withoutResponse, statusWriteMode: nil, maximumWriteLength: 182))
        c.linkReady(pump)
        c.beginSession(session)
        let first = try #require(GuidanceEngine(route: cityRoute, session: session, generation: c.generation))

        let trace: [(Double, Double)] = (0...50).map { (0, Double($0) * 10) } + (1...40).map { (Double($0) * 10, 500) }
            + (1...40).map { (400, 500 + Double($0) * 10) }
        for (x, y) in trace {
            clock.advance(by: .seconds(1))
            c.receive(first.update(LocationFix(coordinate: at(x, y), horizontalAccuracy: 5, observedAt: clock.now)).snapshot)
        }
        let icons = Set(transport.navigationWrites.compactMap { TbtFrameSummary(frame: $0)?.icon })
        for icon in [ClusterIcon.turnRight, ClusterIcon.turnRight + 32, ClusterIcon.turnLeft,
                     ClusterIcon.turnLeft + 32, ClusterIcon.destinationReached] {
            #expect(icons.contains(icon), "icon \(icon)")
        }

        c.replaceRoute()
        let stale = first.update(LocationFix(coordinate: at(400, 899), horizontalAccuracy: 5, observedAt: clock.now))
        #expect(c.receive(stale.snapshot) == .failure(.obsoleteGeneration))
    }
}

@Suite("Guidance engine GPS gaps")
struct GuidanceGapTests {
    @Test func tunnelGapDoesNotLookLikeLeavingTheRoute() throws {
        let e = try #require(GuidanceEngine(route: cityRoute, session: SessionID(), generation: RouteGeneration(0)))
        _ = e.update(LocationFix(coordinate: at(0, 50), horizontalAccuracy: 5, observedAt: MonotonicInstant(offset: .seconds(0))))
        let out = e.update(LocationFix(coordinate: at(300, 500), horizontalAccuracy: 5,
                                       observedAt: MonotonicInstant(offset: .seconds(40))))
        #expect(out.snapshot.state == .active)
        #expect(out.snapshot.step?.maneuver == .turnLeft)
    }
}
