import XCTest
@testable import MacSyncLiteCore

final class ScheduleTests:XCTestCase {
    func testIntervalsDoNotCreateCatchUpBurst()throws {
        let schedule=SyncSchedule.standard
        let now=Date(timeIntervalSince1970:10000)
        let first=try XCTUnwrap(schedule.next(after:now))
        XCTAssertEqual(first.timeIntervalSince(now),300)
        let after=try XCTUnwrap(schedule.nextSlot(after:first,completedAt:first.addingTimeInterval(780)))
        XCTAssertEqual(after.timeIntervalSince(first),900)
    }
    func testIndependentWeeklyScheduleUsesLocalCalendar()throws {
        var calendar=Calendar(identifier:.gregorian)
        calendar.timeZone=try XCTUnwrap(TimeZone(identifier:"Europe/Rome"))
        let now=try XCTUnwrap(calendar.date(from:DateComponents(year:2026,month:12,day:7,hour:10)))
        let schedule=SyncSchedule(frequency:.weekly,interval:1,hour:9,minute:0,weekday:2)
        let next=try XCTUnwrap(schedule.next(after:now,calendar:calendar))
        XCTAssertEqual(calendar.component(.day,from:next),14)
        XCTAssertEqual(calendar.component(.hour,from:next),9)
    }
}
