import Foundation
import XCTest
@testable import MacSyncLiteCore

final class LiteCalendarPlanTests:XCTestCase {
    func testSelectedWeekdaysAndLocalAuditInterval()throws {
        var calendar=Calendar(identifier:.gregorian)
        calendar.timeZone=try XCTUnwrap(TimeZone(identifier:"Europe/Rome"))
        let now=try XCTUnwrap(calendar.date(from:DateComponents(year:2026,month:12,day:9,hour:10)))
        var p=LiteCalendarPlan()
        p.weekdays=[2,6];p.syncHour=9;p.syncMinute=15
        let next=try XCTUnwrap(p.nextSync(after:now,calendar:calendar))
        XCTAssertEqual(calendar.component(.weekday,from:next),6)
        XCTAssertEqual(calendar.component(.hour,from:next),9)
        XCTAssertEqual(calendar.component(.minute,from:next),15)
        p.auditDays=7;p.auditHour=8
        let audit=try XCTUnwrap(p.nextAudit(after:now,last:now,calendar:calendar))
        XCTAssertEqual(calendar.component(.day,from:audit),16)
        XCTAssertEqual(calendar.component(.hour,from:audit),8)
    }
}
