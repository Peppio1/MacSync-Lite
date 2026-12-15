import Foundation
import XCTest
@testable import MacSyncLiteCore

final class LiteCalendarPlanTests:XCTestCase {
    func testWeekendShutdownSkipsMissedAutomaticOccurrences()throws {
        var calendar=Calendar(identifier:.gregorian)
        calendar.timeZone=try XCTUnwrap(TimeZone(identifier:"Europe/Rome"))
        func date(_ day:Int,_ hour:Int,_ minute:Int=0)throws->Date {
            try XCTUnwrap(calendar.date(from:DateComponents(year:2026,month:12,day:day,hour:hour,minute:minute)))
        }
        let friday=try date(11,10)
        let monday=try date(14,8)
        let mondayLate=try date(14,11)
        let mondayAudit=try date(14,9)
        let mondaySync=try date(14,10)
        let tuesdayAudit=try date(15,9)
        let tuesdaySync=try date(15,10)
        var plan=LiteCalendarPlan()
        plan.weekdays=[2,3,4,5,6];plan.syncHour=10
        plan.auditDays=1;plan.auditHour=9
        XCTAssertEqual(plan.nextAudit(after:monday,last:friday,calendar:calendar),mondayAudit)
        XCTAssertEqual(plan.nextUnconsumedSync(after:monday,consumed:nil,calendar:calendar),mondaySync)
        XCTAssertEqual(plan.nextAudit(after:mondayLate,last:friday,calendar:calendar),tuesdayAudit)
        XCTAssertEqual(plan.nextUnconsumedSync(after:mondayLate,consumed:nil,calendar:calendar),tuesdaySync)
        XCTAssertEqual(plan.nextAudit(after:mondayAudit,last:friday,calendar:calendar),tuesdayAudit)
        XCTAssertEqual(plan.nextAudit(after:monday,last:nil,calendar:calendar),mondayAudit)
        // Preserve the phase of a multi-day interval, rather than resetting
        // it to Monday or replaying a missed weekend occurrence.
        plan.auditDays=2
        XCTAssertEqual(plan.nextAudit(after:monday,last:friday,calendar:calendar),tuesdayAudit)
        plan.auditDays=7
        let missedSaturday=try date(5,10)
        let nextSaturday=try date(19,9)
        XCTAssertEqual(plan.nextAudit(after:monday,last:missedSaturday,calendar:calendar),nextSaturday)
        // A coordinated weekend reservation left in any nonterminal phase
        // must not run on Monday, nor consume Monday's own scheduled slot.
        plan.auditDays=1;plan.weekdays=Set(1...7)
        let sunday=try date(13,9)
        for phase in 0..<3 {
            var old=try XCTUnwrap(plan.coordinatedCycle(auditDue:sunday,consumed:nil,calendar:calendar))
            if phase>=1 {XCTAssertTrue(old.beginAudit())}
            if phase>=2 {XCTAssertTrue(old.finishAudit(success:true))}
            old=try JSONDecoder().decode(LiteCoordinatedCycle.self,from:JSONEncoder().encode(old))
            old.restoreAfterRestart(at:monday)
            XCTAssertTrue(old.terminal)
            XCTAssertEqual(old.phase,.blocked)
            XCTAssertEqual(plan.nextUnconsumedSync(after:monday,consumed:old.syncSlot,calendar:calendar),mondaySync)
            guard case .reserve(let fresh)=plan.coordinatedDispatch(now:monday,auditDue:mondayAudit,consumed:old.syncSlot,cycle:old,auditEnabled:true,syncEnabled:true,hasCompletePair:true,destinationReady:true,sourceAndTargetReady:true,calendar:calendar) else{return XCTFail("Expected today's fresh reservation")}
            XCTAssertEqual(fresh.auditDue,mondayAudit)
            XCTAssertEqual(fresh.syncSlot,mondaySync)
        }
        // Today's audit can still be reserved even if the nominal sync
        // hour is earlier, as long as that audit is genuinely in the future.
        plan.syncHour=7
        var future=try XCTUnwrap(plan.coordinatedCycle(auditDue:mondayAudit,consumed:nil,calendar:calendar))
        future.restoreAfterRestart(at:monday)
        XCTAssertEqual(future.phase,.awaitingAudit)
        future.restoreAfterRestart(at:mondayAudit)
        XCTAssertEqual(future.phase,.blocked)
        print("LITE_V016_NO_STARTUP_CATCHUP weekend=true daily=true multi_day=true weekly=true stale_chain_blocked=true future_chain_preserved=true")
    }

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

    func testCoordinatedSameDaySlotsIndependentOfHourAndBackwardCompatible()throws {
        var calendar=Calendar(identifier:.gregorian)
        calendar.timeZone=try XCTUnwrap(TimeZone(identifier:"Europe/Rome"))
        let old=Data(#"{"weekdays":[6],"syncHour":8,"syncMinute":0,"auditDays":7,"auditHour":17,"auditMinute":0}"#.utf8)
        var plan=try JSONDecoder().decode(LiteCalendarPlan.self,from:old)
        XCTAssertTrue(plan.coordinatesSameDay)
        let day=try XCTUnwrap(calendar.date(from:DateComponents(year:2026,month:12,day:11,hour:17)))
        for hour in [8,17,22] {
            plan.syncHour=hour
            let cycle=try XCTUnwrap(plan.coordinatedCycle(auditDue:day,consumed:nil,calendar:calendar))
            XCTAssertEqual(calendar.component(.hour,from:cycle.syncSlot),hour)
            XCTAssertTrue(calendar.isDate(cycle.syncSlot,inSameDayAs:day))
            XCTAssertNil(plan.coordinatedCycle(auditDue:day,consumed:cycle.syncSlot,calendar:calendar))
            let next=try XCTUnwrap(plan.nextUnconsumedSync(after:day,consumed:cycle.syncSlot,calendar:calendar))
            XCTAssertEqual(calendar.component(.day,from:next),18)
        }
        let saturday=try XCTUnwrap(calendar.date(byAdding:.day,value:1,to:day))
        XCTAssertNil(plan.coordinatedCycle(auditDue:saturday,consumed:nil,calendar:calendar))
        plan.coordinateSameDay=false
        XCTAssertNil(plan.coordinatedCycle(auditDue:day,consumed:nil,calendar:calendar))
    }

    func testCoordinatedCycleDurableTransitionsAndMidnight()throws {
        var calendar=Calendar(identifier:.gregorian)
        calendar.timeZone=try XCTUnwrap(TimeZone(identifier:"Europe/Rome"))
        var plan=LiteCalendarPlan();plan.weekdays=Set(1...7);plan.syncHour=8
        let audit=try XCTUnwrap(calendar.date(from:DateComponents(year:2026,month:12,day:11,hour:23,minute:50)))
        let tomorrow=try XCTUnwrap(calendar.date(byAdding:.minute,value:30,to:audit))
        var cycle=try XCTUnwrap(plan.coordinatedCycle(auditDue:audit,consumed:nil,calendar:calendar))
        XCTAssertFalse(cycle.claimSync())
        XCTAssertTrue(cycle.beginAudit())
        cycle=try JSONDecoder().decode(LiteCoordinatedCycle.self,from:JSONEncoder().encode(cycle))
        // A running audit interrupted by an application restart is not
        // replayed. A continuous session still supports midnight completion.
        var interrupted=cycle
        interrupted.restoreAfterRestart(at:tomorrow)
        XCTAssertEqual(interrupted.phase,.blocked)
        XCTAssertTrue(cycle.finishAudit(success:true))
        cycle=try JSONDecoder().decode(LiteCoordinatedCycle.self,from:JSONEncoder().encode(cycle))
        var waitingAfterRestart=cycle
        waitingAfterRestart.restoreAfterRestart(at:tomorrow)
        XCTAssertEqual(waitingAfterRestart.phase,.blocked)
        XCTAssertEqual(cycle.phase,.awaitingSync)
        XCTAssertTrue(cycle.claimSync())
        XCTAssertTrue(cycle.terminal)
        XCTAssertFalse(cycle.claimSync())
        cycle.restoreAfterRestart(at:tomorrow)
        XCTAssertFalse(cycle.claimSync())
        let next=try XCTUnwrap(plan.nextUnconsumedSync(after:tomorrow,consumed:cycle.syncSlot,calendar:calendar))
        XCTAssertEqual(calendar.component(.day,from:next),12)
        XCTAssertEqual(calendar.component(.hour,from:next),8)
        var failed=try XCTUnwrap(plan.coordinatedCycle(auditDue:audit,consumed:nil,calendar:calendar))
        XCTAssertTrue(failed.beginAudit())
        XCTAssertTrue(failed.finishAudit(success:false))
        XCTAssertTrue(failed.terminal)
        XCTAssertFalse(failed.claimSync())
        print("LITE_COORDINATED_CALENDAR same_day=true durable=true failure_blocked=true no_duplicate=true midnight=true")
    }

    func testSchedulerDispatchReservesAuditDayAndWaitsForConnections()throws {
        var calendar=Calendar(identifier:.gregorian)
        calendar.timeZone=try XCTUnwrap(TimeZone(identifier:"Europe/Rome"))
        var p=LiteCalendarPlan();p.weekdays=Set(1...7);p.syncHour=8
        let audit=try XCTUnwrap(calendar.date(from:DateComponents(year:2026,month:12,day:11,hour:17)))
        let morning=try XCTUnwrap(calendar.date(byAdding:.hour,value:-9,to:audit))
        let finished=try XCTUnwrap(calendar.date(byAdding:.minute,value:12,to:audit))
        func decide(_ now:Date,_ cycle:LiteCoordinatedCycle?=nil,destination:Bool=true,both:Bool=true,complete:Bool=true,enabled:Bool=true,consumed:Date?=nil)->LiteCalendarPlan.Dispatch {
            p.coordinatedDispatch(now:now,auditDue:audit,consumed:consumed,cycle:cycle,
                auditEnabled:enabled,syncEnabled:true,hasCompletePair:complete,
                destinationReady:destination,sourceAndTargetReady:both,calendar:calendar)
        }
        XCTAssertEqual(decide(morning,complete:false),.independent)
        XCTAssertEqual(decide(morning,enabled:false),.independent)
        for hour in [8,17,22] {
            p.syncHour=hour
            guard case .reserve(let reserved)=decide(morning) else{return XCTFail("Expected reservation")}
            XCTAssertEqual(decide(morning,reserved),.wait)
            XCTAssertEqual(decide(audit,reserved,destination:false),.wait)
            guard case .audit(var running)=decide(audit,reserved,both:false) else{return XCTFail("Expected destination audit")}
            XCTAssertEqual(decide(finished,running),.wait)
            XCTAssertTrue(running.finishAudit(success:true))
            XCTAssertEqual(decide(finished,running,both:false),.wait)
            guard case .sync(let claimed)=decide(finished,running) else{return XCTFail("Expected immediate sync")}
            XCTAssertTrue(claimed.terminal)
            XCTAssertEqual(decide(finished,claimed,consumed:claimed.syncSlot),.independent)
            var failed=reserved
            XCTAssertTrue(failed.beginAudit());XCTAssertTrue(failed.finishAudit(success:false))
            XCTAssertEqual(decide(finished,failed,consumed:failed.syncSlot),.independent)
        }
        p.coordinateSameDay=false
        XCTAssertEqual(decide(audit),.independent)
        print("LITE_COORDINATED_DISPATCH actual_policy=true earlier_later_equal=true offline_wait=true incomplete_independent=true no_duplicate=true")
    }
}
