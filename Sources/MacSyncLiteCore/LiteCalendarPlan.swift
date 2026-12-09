import Foundation

/// Calendar-based schedule; never uses fixed 24-hour seconds for local dates.
public struct LiteCalendarPlan: Codable, Equatable, Sendable {
    public var weekdays:Set<Int> = [2,3,4,5,6]
    public var syncHour=9
    public var syncMinute=0
    public var auditDays=7
    public var auditHour=9
    public var auditMinute=0
    public init(){}
    public func nextSync(after now:Date,calendar:Calendar = .current)->Date? {
        guard !weekdays.isEmpty,(0...23).contains(syncHour),(0...59).contains(syncMinute) else{return nil}
        return weekdays.compactMap{day -> Date? in
            guard (1...7).contains(day) else{return nil}
            return calendar.nextDate(after:now,matching:DateComponents(hour:syncHour,minute:syncMinute,second:0,weekday:day),matchingPolicy:.nextTime,repeatedTimePolicy:.first,direction:.forward)
        }.min()
    }
    public func nextAudit(after now:Date,last:Date?,calendar:Calendar = .current)->Date? {
        guard (1...365).contains(auditDays),(0...23).contains(auditHour),(0...59).contains(auditMinute) else{return nil}
        let base=calendar.startOfDay(for:last ?? now)
        guard let day=calendar.date(byAdding:.day,value:last == nil ? 0:auditDays,to:base),
              let due=calendar.date(bySettingHour:auditHour,minute:auditMinute,second:0,of:day) else{return nil}
        if due>now{return due}
        // A missed audit becomes due once, at the next scheduler tick.
        if last != nil{return now}
        guard let tomorrow=calendar.date(byAdding:.day,value:1,to:base) else{return nil}
        return calendar.date(bySettingHour:auditHour,minute:auditMinute,second:0,of:tomorrow)
    }
}
