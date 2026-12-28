import BuddiesUI
import BuddiesWire
import Foundation
import SwiftUI
import Testing

@Suite("AvatarView & RelativeTimestampText")
struct AvatarAndFormattingTests {
    @Test("AvatarView.initials handles single, two, multi-word, separated, and empty names")
    func initialsFormatting() {
        #expect(AvatarView.initials(for: "Atlas") == "A")
        #expect(AvatarView.initials(for: "Atlas Prime") == "AP")
        #expect(AvatarView.initials(for: "Ada Grace Lovelace") == "AL")
        #expect(AvatarView.initials(for: "code-reviewer") == "CR")
        #expect(AvatarView.initials(for: "qa_bot") == "QB")
        #expect(AvatarView.initials(for: "") == "?")
        #expect(AvatarView.initials(for: "   \t\n  ") == "?")
    }

    @Test("AvatarView.color is deterministic and case-insensitive")
    func deterministicColors() {
        let first = AvatarView.color(for: "buddy-alpha")
        let second = AvatarView.color(for: "buddy-alpha")
        let upper = AvatarView.color(for: "BUDDY-ALPHA")
        let other = AvatarView.color(for: "buddy-omega")

        #expect(first == second)
        #expect(first == upper)
        #expect(first != other)
    }

    @Test("AvatarStatus.from maps every RunState case")
    func avatarStatusMapping() {
        #expect(AvatarStatus.from(.idle) == .idle)
        #expect(AvatarStatus.from(.queued) == .queued)
        #expect(AvatarStatus.from(.running) == .running)
        #expect(AvatarStatus.from(.streaming) == .streaming)
    }

    @Test("RelativeTimestampText.formatted covers just now, minutes, hours, days, and older dates")
    func relativeTimestampFormatting() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))

        // Use a fixed anchor date in the past so calendar.isDateInYesterday never overlaps test runs.
        let now = try #require(calendar.date(from: DateComponents(year: 2025, month: 6, day: 15, hour: 12, minute: 0, second: 0)))

        let tenSecondsAgo = now.addingTimeInterval(-10)
        #expect(RelativeTimestampText.formatted(tenSecondsAgo, relativeTo: now, style: .compact, calendar: calendar) == "now")
        #expect(RelativeTimestampText.formatted(tenSecondsAgo, relativeTo: now, style: .relative, calendar: calendar) == "just now")

        let future = now.addingTimeInterval(30)
        #expect(RelativeTimestampText.formatted(future, relativeTo: now, style: .compact, calendar: calendar) == "now")
        #expect(RelativeTimestampText.formatted(future, relativeTo: now, style: .relative, calendar: calendar) == "just now")

        let fiveMinutesAgo = now.addingTimeInterval(-5 * 60)
        #expect(RelativeTimestampText.formatted(fiveMinutesAgo, relativeTo: now, style: .compact, calendar: calendar) == "5m")
        #expect(RelativeTimestampText.formatted(fiveMinutesAgo, relativeTo: now, style: .relative, calendar: calendar) == "5m ago")

        let threeHoursAgo = now.addingTimeInterval(-3 * 3_600)
        #expect(RelativeTimestampText.formatted(threeHoursAgo, relativeTo: now, style: .compact, calendar: calendar) == "3h")
        #expect(RelativeTimestampText.formatted(threeHoursAgo, relativeTo: now, style: .relative, calendar: calendar) == "3h ago")

        let threeDaysAgo = now.addingTimeInterval(-3 * 86_400)
        #expect(RelativeTimestampText.formatted(threeDaysAgo, relativeTo: now, style: .relative, calendar: calendar) == "3d ago")
        let compactDay = RelativeTimestampText.formatted(threeDaysAgo, relativeTo: now, style: .compact, calendar: calendar)
        #expect(!compactDay.isEmpty)
        #expect(compactDay != "3d ago")

        let sameYearOld = try #require(calendar.date(from: DateComponents(year: 2025, month: 2, day: 10, hour: 12)))
        #expect(RelativeTimestampText.formatted(sameYearOld, relativeTo: now, style: .compact, calendar: calendar) == "Feb 10")

        let priorYearOld = try #require(calendar.date(from: DateComponents(year: 2024, month: 12, day: 25, hour: 12)))
        #expect(RelativeTimestampText.formatted(priorYearOld, relativeTo: now, style: .compact, calendar: calendar) == "Dec 25, 2024")
    }
}
