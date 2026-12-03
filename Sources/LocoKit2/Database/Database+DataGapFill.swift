//
//  Database+DataGapFill.swift
//  LocoKit2
//
//  Created by Claude on 2026-12-03
//

import Foundation
import GRDB

// BIG-1062: gives `TimelineItemBase.isDataGap` to the rows that have none.
//
// A row has no value when it predates the column (the migration adds it with no default, so every
// existing row reads NULL: nothing has computed it), or when a build from before the column inserted
// it. The data-gap triggers keep a value right once it exists and give one to a NULL row whenever
// one of its samples is inserted, moved or deleted; this pass reaches the rows nothing touches.
//
// Deliberately NOT part of the migration (the review on BIG-1062): the rule reads the samples index
// once per trip, so its cost grows with the database where a column add does not, and while the
// column's migration is unapplied every insert of an item row fails (GRDB's insert names every
// column of the record). A migration that can fail on more than its ALTER, or that takes seconds on
// a launch iOS made in the background, puts recording behind the fill. Out here a failure costs
// staleness: the rows stay NULL, `TimelineItem.isDataGap` throws for them without samples as it did
// before the column existed, and the next launch takes up whatever rows are still NULL.
//
// What it is not invisible to (the second review): each chunk's commit is a change to
// `TimelineItemBase` for anything observing that table. `TimelineObserver` hears every filled row,
// so where the fill overlaps a running app the visible segments refetch (debounced) and the app's
// activity summaries overlapping those items are marked stale, to be recomputed when next shown.

extension Database {

    /// What one run of `fillMissingDataGapFlags` did.
    public struct DataGapFillResult: Sendable, Equatable {
        /// Rows given a value by this run.
        public var rows = 0
        /// How many of those the rule called data gaps.
        public var gaps = 0
        public var chunks = 0
        /// Chunks that threw and were stepped over; their rows keep no value until a later run.
        public var failedChunks = 0
        /// Why the run stopped early, if it did: a missing column or trigger, or a thrown error.
        public var stopped: String?
    }

    /// Gives every `TimelineItemBase` row with no `isDataGap` its value, in chunks of `chunkSize` rows,
    /// one short transaction each, so the writer is never held for long and a run that is suspended
    /// or killed keeps what it finished. (250: on a 4.3 GB database a cold 1000-row chunk held the
    /// writer for up to 0.4 s on a Mac mini, and the recorder's writes queue behind it.)
    ///
    /// A chunk that throws is logged and stepped over, so one unreadable stretch of the samples index
    /// does not hold back every row after it at this launch and each one after; its rows stay NULL
    /// and are tried again by the next run. After `maxFailedChunks` the run stops (a full disk fails
    /// every chunk). Safe to run at any time and any number of times: it writes
    /// only rows whose value is NULL, by the triggers' own rule evaluated inside the transaction that
    /// writes it. With nothing to fill it costs one read of the item table.
    ///
    /// No row's `lastSaved` moves (see `fillDataGapFlagsChunk`).
    ///
    /// It refuses to run until the column and all four data-gap triggers exist: a value written with
    /// no trigger to keep it would go stale at the item's next sample change, and nothing would come
    /// back for a row that is no longer NULL.
    @discardableResult
    public func fillMissingDataGapFlags(chunkSize: Int = 250) async -> DataGapFillResult {
        precondition(chunkSize > 0, "fillMissingDataGapFlags: chunkSize must be positive")
        let maxFailedChunks = 5
        var result = DataGapFillResult()
        let start = Date()
        do {
            if let missing = try await pool.read({ try Database.dataGapFillPrerequisitesMissing(in: $0) }) {
                Log.error("TimelineItemBase.isDataGap fill: not run, \(missing)", subsystem: .database)
                result.stopped = missing
                return result
            }
            var cursor: Int64 = 0
            while !Task.isCancelled {
                let from = cursor
                do {
                    guard let chunk = try await pool.write({ db in
                        try Database.fillDataGapFlagsChunk(in: db, afterRowID: from, limit: chunkSize)
                    }) else { break }
                    result.rows += chunk.rows
                    result.gaps += chunk.gaps
                    result.chunks += 1
                    cursor = chunk.lastRowID
                } catch {
                    // the chunk's transaction rolled back whole; step over its rows and go on
                    result.failedChunks += 1
                    Log.error("TimelineItemBase.isDataGap fill: a chunk after rowid \(from) failed and is skipped until the next run: \(error)", subsystem: .database)
                    guard result.failedChunks < maxFailedChunks else {
                        result.stopped = "\(maxFailedChunks) chunks failed, the last with: \(error)"
                        break
                    }
                    guard let skipTo = try await pool.read({ db in
                        try Database.lastRowIDOfDataGapFillChunk(in: db, afterRowID: from, limit: chunkSize)
                    }) else { break }
                    cursor = skipTo
                }
                await Task.yield()
            }
        } catch {
            result.stopped = "\(error)"
            Log.error("TimelineItemBase.isDataGap fill: stopped, to be taken up at the next launch: \(error)", subsystem: .database)
        }
        if result.rows > 0 || result.failedChunks > 0 {
            Log.info("TimelineItemBase.isDataGap fill: \(result.rows) row(s) given a value, \(result.gaps) of them data gaps, in \(result.chunks) chunk(s), \(result.failedChunks) chunk(s) failed, \(String(format: "%.1f", -start.timeIntervalSinceNow)) s", subsystem: .database)
        }
        return result
    }

    /// nil when the fill may run; otherwise what is missing, for the log.
    static func dataGapFillPrerequisitesMissing(in db: GRDB.Database) throws -> String? {
        guard try db.columns(in: "TimelineItemBase").contains(where: { $0.name == "isDataGap" }) else {
            return "TimelineItemBase has no isDataGap column (its migration hasn't landed)"
        }
        let live = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'trigger'"))
        let missing = dataGapTriggers.map(\.name).filter { !live.contains($0) }
        guard missing.isEmpty else {
            return "missing trigger(s) \(missing.joined(separator: ", ")) (the schema repair creates them)"
        }
        return nil
    }

    /// The last rowid of the chunk that `fillDataGapFlagsChunk` would take after `afterRowID`, for
    /// stepping over a chunk that threw. nil when no row is left.
    static func lastRowIDOfDataGapFillChunk(in db: GRDB.Database, afterRowID: Int64, limit: Int) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT max(rowid) FROM (
                SELECT rowid FROM TimelineItemBase WHERE rowid > ? AND isDataGap IS NULL ORDER BY rowid LIMIT ?)
            """, arguments: [afterRowID, limit])
    }

    /// One chunk of the fill: the next `limit` rows after `afterRowID` whose `isDataGap` is NULL, given
    /// the value the rule computes. Returns nil when no such row is left. To be called inside one
    /// write transaction.
    ///
    /// `lastSaved` is put back on every row it writes. The base table's lastSaved trigger stamps any
    /// update that leaves `lastSaved` alone, and a stamp is what the incremental backup and the auto
    /// exports read as "this item changed": stamping every item once would re-export every item and
    /// every exported day. Giving a row its first `isDataGap` changes nothing about the item (the
    /// restore ignores the stored value and lets the triggers recompute it), so the stamp is undone
    /// in the same transaction: the write that restores the old value changes `lastSaved`, which is
    /// the one kind of update the trigger leaves alone. A row whose stamp already equals its old
    /// value (it was last saved in this same second) is not written back: that write would change
    /// nothing, so the trigger would take it for an update and stamp the row again, a second later
    /// if the clock had ticked (the second review's reproduction).
    ///
    /// Raw SQL on purpose: the rule is the triggers' own string (`isDataGapRule`), so the fill and the
    /// triggers cannot come to disagree about what a gap is.
    static func fillDataGapFlagsChunk(in db: GRDB.Database, afterRowID: Int64, limit: Int) throws -> (rows: Int, gaps: Int, lastRowID: Int64)? {
        let rows = try Row.fetchAll(db, sql: """
            SELECT rowid, id, lastSaved FROM TimelineItemBase
            WHERE rowid > ? AND isDataGap IS NULL
            ORDER BY rowid LIMIT ?
            """, arguments: [afterRowID, limit])
        guard let last = rows.last else { return nil }
        let ids: [String] = rows.map { $0["id"] }
        let marks = databaseQuestionMarks(count: ids.count)

        try db.execute(sql: """
            UPDATE TimelineItemBase SET isDataGap = \(isDataGapRule(itemId: "TimelineItemBase.id"))
            WHERE isDataGap IS NULL AND id IN (\(marks))
            """, arguments: StatementArguments(ids))

        let restore = try db.cachedStatement(sql: "UPDATE TimelineItemBase SET lastSaved = ? WHERE id = ? AND lastSaved IS NOT ?")
        for row in rows {
            let saved: DatabaseValue = row["lastSaved"]
            let id: String = row["id"]
            try restore.execute(arguments: [saved, id, saved])
        }

        let gaps = try Int.fetchOne(db, sql: """
            SELECT count(*) FROM TimelineItemBase WHERE isDataGap = 1 AND id IN (\(marks))
            """, arguments: StatementArguments(ids)) ?? 0
        return (rows.count, gaps, last["rowid"])
    }
}
