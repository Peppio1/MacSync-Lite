import Foundation

/// Calendar-based schedule; never uses fixed 24-hour seconds for local dates.
public struct LiteCalendarPlan: Codable, Equatable, Sendable {
    public var weekdays:Set<Int> = [2,3,4,5,6]
    public var syncHour=9
    public var syncMinute=0
    public var auditDays=7
    public var auditHour=9
    public var auditMinute=0
    // Optional for decoding existing calendar plans. Missing means enabled.
    public var coordinateSameDay:Bool?
    public var coordinatesSameDay:Bool {coordinateSameDay ?? true}
    public init(){}
    public func nextSync(after now:Date,calendar:Calendar = .current)->Date? {
        guard !weekdays.isEmpty,(0...23).contains(syncHour),(0...59).contains(syncMinute) else{return nil}
        return weekdays.compactMap{day -> Date? in
            guard (1...7).contains(day) else{return nil}
            return calendar.nextDate(after:now,matching:DateComponents(hour:syncHour,minute:syncMinute,second:0,weekday:day),matchingPolicy:.nextTime,repeatedTimePolicy:.first,direction:.forward)
        }.min()
    }
    /// The original wall-clock sync slot on the audit's local calendar day,
    /// even when the sync hour is earlier or later than the audit.
    public func syncSlot(on day:Date,calendar:Calendar = .current)->Date? {
        guard weekdays.contains(calendar.component(.weekday,from:day)),
              (0...23).contains(syncHour),(0...59).contains(syncMinute),
              let slot=calendar.date(bySettingHour:syncHour,minute:syncMinute,second:0,of:day,
                                    matchingPolicy:.nextTime,repeatedTimePolicy:.first,direction:.forward),
              calendar.isDate(slot,inSameDayAs:day) else{return nil}
        return slot
    }

    /// Keep a consumed slot consumed even if a coordinated sync ran early.
    public func nextUnconsumedSync(after now:Date,consumed:Date?,calendar:Calendar = .current)->Date? {
        guard let consumed else{return nextSync(after:now,calendar:calendar)}
        // A schedule edit after an early run must not create another automatic
        // occurrence on the same local calendar day.
        let end=calendar.date(byAdding:.day,value:1,to:calendar.startOfDay(for:consumed)) ?? consumed
        return nextSync(after:max(now,end.addingTimeInterval(-1)),calendar:calendar)
    }

    public func coordinatedCycle(auditDue:Date,consumed:Date?,calendar:Calendar = .current)->LiteCoordinatedCycle? {
        guard coordinatesSameDay,let slot=syncSlot(on:auditDue,calendar:calendar),
              consumed.map({$0 < slot && !calendar.isDate($0,inSameDayAs:slot)}) ?? true else{return nil}
        return LiteCoordinatedCycle(auditDue:auditDue,syncSlot:slot)
    }

    /// Single decision used by the application's scheduler. No filesystem,
    /// process or persistence work here: the app commits the returned state
    /// before launching either operation.
    public enum Dispatch:Equatable,Sendable {
        case independent,wait,reserve(LiteCoordinatedCycle),audit(LiteCoordinatedCycle),sync(LiteCoordinatedCycle)
    }

    public func coordinatedDispatch(now:Date,auditDue:Date?,consumed:Date?,
                                    cycle:LiteCoordinatedCycle?,auditEnabled:Bool,syncEnabled:Bool,
                                    hasCompletePair:Bool,destinationReady:Bool,sourceAndTargetReady:Bool,
                                    calendar:Calendar = .current)->Dispatch {
        guard coordinatesSameDay,auditEnabled,syncEnabled,hasCompletePair else{return .independent}
        if var active=cycle,!active.terminal {
            switch active.phase {
            case .awaitingAudit:
                guard active.auditDue<=now,destinationReady,active.beginAudit() else{return .wait}
                return .audit(active)
            case .awaitingSync:
                guard sourceAndTargetReady,active.claimSync() else{return .wait}
                return .sync(active)
            case .auditRunning:return .wait
            case .syncClaimed,.blocked:return .independent
            }
        }
        guard let auditDue,(auditDue<=now || calendar.isDate(auditDue,inSameDayAs:now)),
              let candidate=coordinatedCycle(auditDue:auditDue,consumed:consumed,calendar:calendar) else{return .independent}
        return .reserve(candidate)
    }

    public func nextAudit(after now:Date,last:Date?,calendar:Calendar = .current)->Date? {
        guard (1...365).contains(auditDays),(0...23).contains(auditHour),(0...59).contains(auditMinute) else{return nil}
        let base=calendar.startOfDay(for:last ?? now)
        let today=calendar.startOfDay(for:now)
        // Keep the configured calendar cadence anchored to the last known
        // audit, but discard all occurrences elapsed while the app was off.
        // Never manufacture an immediate due date from an old occurrence.
        let elapsed=calendar.dateComponents([.day],from:base,to:today).day ?? 0
        let firstOffset=last == nil ? 0:max(1,max(0,elapsed)/auditDays)*auditDays
        func slot(_ offset:Int)->Date? {
            guard let day=calendar.date(byAdding:.day,value:offset,to:base),
                  let due=calendar.date(bySettingHour:auditHour,minute:auditMinute,second:0,of:day,
                                        matchingPolicy:.nextTime,repeatedTimePolicy:.first,direction:.forward),
                  calendar.isDate(due,inSameDayAs:day) else{return nil}
            return due
        }
        guard let first=slot(firstOffset) else{return nil}
        if first>now{return first}
        return slot(firstOffset+(last == nil ? 1:auditDays)).flatMap{$0>now ? $0:nil}
    }
}

/** Durable identity for a coordinated automatic pair. The original slot is
 retained even if the audit finishes after midnight or before syncHour.
 The app persists each transition before launching work. */
public struct LiteCoordinatedCycle:Codable,Equatable,Sendable {
    public enum Phase:String,Codable,Sendable {case awaitingAudit,auditRunning,awaitingSync,syncClaimed,blocked}
    public let auditDue:Date
    public let syncSlot:Date
    public private(set) var phase:Phase
    public init(auditDue:Date,syncSlot:Date){
        self.auditDue=auditDue;self.syncSlot=syncSlot;phase = .awaitingAudit
    }
    public var terminal:Bool {phase == .syncClaimed || phase == .blocked}
    public mutating func beginAudit()->Bool {
        guard phase == .awaitingAudit else{return false}
        phase = .auditRunning;return true
    }
    public mutating func finishAudit(success:Bool)->Bool {
        guard phase == .auditRunning else{return false}
        phase=success ? .awaitingSync:.blocked;return true
    }
    public mutating func claimSync()->Bool {
        guard phase == .awaitingSync else{return false}
        phase = .syncClaimed;return true
    }
    /// On a new app session, keep only a reservation whose audit is
    /// still in the future. Interrupted or overdue automatic chains are
    /// terminal: no catch-up audit or sync after a shutdown/restart.
    /// The caller consumes the original sync slot when a chain is blocked.
    public mutating func restoreAfterRestart(at now:Date){
        guard !terminal else{return}
        if phase != .awaitingAudit || auditDue<=now {phase = .blocked}
    }
}
