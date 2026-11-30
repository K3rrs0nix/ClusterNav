import Foundation
import Observation
import RideCore

/// The journey journal for "resume after an interruption". Off until the rider
/// accepts the disclosure. Stores intent only (destination, stop, leg, preferences),
/// never a route, instructions or a position. An expired record (24 hours) is
/// removed the next time recovery is checked.
@MainActor
@Observable
final class RecoveryStore {
    private(set) var enabled: Bool
    /// Set when the journal could not be read or written; recovery is then unavailable.
    private(set) var problem: String?
    private(set) var journal = RecoveryJournal()

    @ObservationIgnored private let file: RecordFile<RecoveryJournal>
    @ObservationIgnored private let defaults: UserDefaults
    private static let enabledKey = "recoveryEnabled"
    private static let finishedKey = "recoveryFinishedRides"

    init(directory: URL, defaults: UserDefaults, io: RecordIO = .real) {
        file = RecordFile(directory: directory, name: "recovery.json", schemaVersion: RecoveryJournal.schemaVersion,
                          maxBytes: 64 * 1_024, io: io)
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.enabledKey)
        if !enabled { defaults.removeObject(forKey: Self.finishedKey) }
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        defaults.set(on, forKey: Self.enabledKey)
        if !on {
            defaults.removeObject(forKey: Self.finishedKey)
            discard()
        }
    }

    /// Reads the journal at launch. Never requests a route or starts anything.
    func offer(now: Date) -> RecoveryOffer? {
        guard enabled else { return nil }
        do {
            journal = try file.load() ?? RecoveryJournal()
            problem = nil
        } catch .unknownSchema {
            problem = "A saved ride from a newer version can't be read. Discard it to continue."
            return nil
        } catch .unavailable {
            problem = "Saved ride unavailable until the phone is unlocked."
            return nil
        } catch {
            problem = "The saved ride was damaged. Discard it to continue."
            return nil
        }
        if pruneExpired(now: now) {
            if journal.isEmpty { discard() } else { write() }
        }
        return RecoveryPolicy.offer(for: journal, now: now, suppressed: finished(now: now))
    }

    /// Best effort, before the start commits. A failure is reported, never blocking.
    func recordPendingStart(_ context: RideContext, reason: String, now: Date) {
        guard enabled else { return }
        pruneExpired(now: now)
        journal.pendingStart = PendingStart(context: context, reason: reason, recordedAt: now)
        write()
    }

    func commit(_ context: RideContext, startedAt: Date, now: Date) {
        guard enabled else { return }
        journal = RecoveryJournal(lastCommitted: RideIntent(context: context, startedAt: startedAt, checkpointAt: now))
        write()
    }

    func clearPendingStart() {
        guard enabled, journal.pendingStart != nil else { return }
        journal.pendingStart = nil
        write()
    }

    /// The ride is over (arrived or ended): it must never be offered again.
    func finish(_ ride: RideID, now: Date) {
        guard enabled else { return }
        var list = finishedList(now: now)
        list.append(FinishedRide(id: ride.raw, at: now))
        defaults.set(try? JSONEncoder().encode(list), forKey: Self.finishedKey)
        journal = RecoveryJournal()
        // Look at the file itself before deleting: an unreadable journal is kept until
        // the rider explicitly discards it, even if it was never checked this session.
        _ = try? file.load()
        if !isBlocked { discard() }
    }

    /// Keep a still-current pending/committed entry if only the other one expired.
    @discardableResult
    private func pruneExpired(now: Date) -> Bool {
        let before = journal
        if let intent = journal.lastCommitted, now.timeIntervalSince(intent.checkpointAt) >= RecoveryPolicy.lifetime {
            journal.lastCommitted = nil
        }
        if let pending = journal.pendingStart, now.timeIntervalSince(pending.recordedAt) >= RecoveryPolicy.lifetime {
            journal.pendingStart = nil
        }
        return before != journal
    }

    /// A saved ride exists but can't be read; it is preserved until an explicit discard.
    var isBlocked: Bool { file.blocked != nil }

    func discard() {
        journal = RecoveryJournal()
        do {
            try file.delete()
            problem = nil
        } catch {
            problem = "Couldn't delete the saved ride. It won't be resumed automatically."
        }
    }

    private func write() {
        do {
            try file.save(journal)
            problem = file.backupExclusionFailed ? "The saved ride may be included in phone backups." : nil
        } catch {
            problem = file.blocked == nil
                ? "Ride recovery unavailable: the ride couldn't be saved."
                : "A saved ride can't be read, so nothing new is saved. Discard it to use recovery."
        }
    }

    private struct FinishedRide: Codable {
        let id: UUID
        let at: Date
    }

    private func finishedList(now: Date) -> [FinishedRide] {
        let list = defaults.data(forKey: Self.finishedKey)
            .flatMap { try? JSONDecoder().decode([FinishedRide].self, from: $0) } ?? []
        return list.filter { now.timeIntervalSince($0.at) < RecoveryPolicy.lifetime }
    }

    private func finished(now: Date) -> Set<RideID> {
        Set(finishedList(now: now).map { RideID($0.id) })
    }
}
