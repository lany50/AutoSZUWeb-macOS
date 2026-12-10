import Foundation

public struct LibraryTimeWindow: Equatable, Sendable {
    public let startMinutes: Int
    public let endMinutes: Int

    public init(startMinutes: Int, endMinutes: Int) {
        self.startMinutes = startMinutes
        self.endMinutes = endMinutes
    }
}

/// Converts raw IC `openTimes` + active `resvInfo` + `resvRule` (`earliestResvTime`, `latestResvTime`,
/// `minResvTime`) + `onlyView` into deterministic `LibraryTimeSlot` segments that faithfully match
/// the official SZU Library IC booking horizon.
public enum LibrarySlotBuilder {
    public static func buildSlots(
        devId: Int,
        openTimes: [ICOpenTimeDTO]?,
        fallbackOpenStart: String?,
        fallbackOpenEnd: String?,
        reservations: [ICReserveSpanDTO]?,
        resvRule: ICResvRuleDTO? = nil,
        onlyView: Bool = false,
        targetDate: Date,
        now: Date = Date(),
        timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    ) -> [LibraryTimeSlot] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        // 1. Collect open windows
        var windows: [LibraryTimeWindow] = []
        if let openTimes, !openTimes.isEmpty {
            for item in openTimes {
                if let s = item.openStartTime.flatMap(parseHHMM),
                   let e = item.openEndTime.flatMap(parseHHMM),
                   e > s {
                    windows.append(LibraryTimeWindow(startMinutes: s, endMinutes: e))
                }
            }
        } else if let s = fallbackOpenStart.flatMap(parseHHMM),
                  let e = fallbackOpenEnd.flatMap(parseHHMM),
                  e > s {
            windows.append(LibraryTimeWindow(startMinutes: s, endMinutes: e))
        }

        windows.sort { $0.startMinutes < $1.startMinutes }

        guard !windows.isEmpty else {
            return [
                LibraryTimeSlot(
                    id: "\(devId)-closed",
                    startTime: "00:00",
                    endTime: "23:59",
                    status: .unavailable,
                    note: "当日未开放"
                ),
            ]
        }

        let targetDayStart = calendar.startOfDay(for: targetDate)
        let todayStart = calendar.startOfDay(for: now)

        // 2. If official page marks this device/day as view-only, no slots are bookable
        if onlyView {
            return windows.enumerated().map { idx, win in
                LibraryTimeSlot(
                    id: "\(devId)-viewonly-\(idx)",
                    startTime: formatHHMM(win.startMinutes),
                    endTime: formatHHMM(win.endMinutes),
                    status: .unavailable,
                    note: "暂不可约"
                )
            }
        }

        // 3. Compute exact earliest/latest bookable boundaries from verified `chunk-470ff438` formula:
        //    - latestResvTime: minimum lead time before slot starts
        //    - earliestResvTime: maximum advance horizon ahead of `now`
        let minBookableDate: Date = {
            if let latest = resvRule?.latestResvTime, latest > 0 {
                if latest % 1440 == 0 {
                    let dayCutoff = calendar.date(byAdding: .day, value: latest / 1440, to: todayStart) ?? now
                    return max(now, dayCutoff)
                } else {
                    return now.addingTimeInterval(TimeInterval(latest * 60))
                }
            }
            return now
        }()

        let maxBookableDate: Date? = {
            guard let earliest = resvRule?.earliestResvTime else { return nil }
            if earliest % 1440 == 0 {
                // Verified: `a % 1440 === 0` -> `moment(today 00:00).add(parseInt(a / 1440) + 1, "days")`
                return calendar.date(byAdding: .day, value: (earliest / 1440) + 1, to: todayStart)
            } else {
                // Verified: `moment().add(a, "minutes")`
                return now.addingTimeInterval(TimeInterval(earliest * 60))
            }
        }()

        let minBookableMinutes = minutesRelativeToDay(minBookableDate, dayStart: targetDayStart)
        let maxBookableMinutes: Int? = maxBookableDate.map { minutesRelativeToDay($0, dayStart: targetDayStart) }
        let minDurationMinutes = max(15, resvRule?.minResvTime ?? 30)

        // 4. Extract and merge active reservations on targetDate
        let rawActiveSpans: [LibraryTimeWindow] = (reservations ?? [])
            .filter { !$0.isEndedOrInactive }
            .compactMap { span in
                guard let startDate = span.startTime?.date,
                      let endDate = span.endTime?.date,
                      endDate > startDate else {
                    return nil
                }
                let startMins = minutesRelativeToDay(startDate, dayStart: targetDayStart)
                let endMins = minutesRelativeToDay(endDate, dayStart: targetDayStart)
                let clampedStart = max(0, startMins)
                let clampedEnd = min(24 * 60, endMins)
                guard clampedEnd > clampedStart else { return nil }
                return LibraryTimeWindow(startMinutes: clampedStart, endMinutes: clampedEnd)
            }
        let mergedReserved = mergeIntervals(rawActiveSpans)

        // 5. Slice each open window into past / reserved / available / not-yet-open segments
        var result: [LibraryTimeSlot] = []
        var segmentIndex = 0

        func appendFreeRange(start: Int, end: Int) {
            guard end > start else { return }

            // Entire free range is beyond maxBookableMinutes (not open for booking yet)
            if let maxMins = maxBookableMinutes, start >= maxMins {
                result.append(
                    LibraryTimeSlot(
                        id: "\(devId)-seg-\(segmentIndex)",
                        startTime: formatHHMM(start),
                        endTime: formatHHMM(end),
                        status: .unavailable,
                        note: "未到开放时间"
                    )
                )
                segmentIndex += 1
                return
            }

            // Free range straddles maxBookableMinutes: split into bookable prefix + not-yet-open suffix
            if let maxMins = maxBookableMinutes, end > maxMins, maxMins > start {
                let bookableDuration = maxMins - start
                result.append(
                    LibraryTimeSlot(
                        id: "\(devId)-seg-\(segmentIndex)",
                        startTime: formatHHMM(start),
                        endTime: formatHHMM(maxMins),
                        status: bookableDuration >= minDurationMinutes ? .available : .unavailable,
                        note: bookableDuration >= minDurationMinutes ? nil : "时长不足"
                    )
                )
                segmentIndex += 1

                result.append(
                    LibraryTimeSlot(
                        id: "\(devId)-seg-\(segmentIndex)",
                        startTime: formatHHMM(maxMins),
                        endTime: formatHHMM(end),
                        status: .unavailable,
                        note: "未到开放时间"
                    )
                )
                segmentIndex += 1
                return
            }

            let duration = end - start
            result.append(
                LibraryTimeSlot(
                    id: "\(devId)-seg-\(segmentIndex)",
                    startTime: formatHHMM(start),
                    endTime: formatHHMM(end),
                    status: duration >= minDurationMinutes ? .available : .unavailable,
                    note: duration >= minDurationMinutes ? nil : "时长不足"
                )
            )
            segmentIndex += 1
        }

        for window in windows {
            var cursor = window.startMinutes

            if minBookableMinutes > cursor {
                let pastEnd = min(minBookableMinutes, window.endMinutes)
                if pastEnd > cursor {
                    result.append(
                        LibraryTimeSlot(
                            id: "\(devId)-seg-\(segmentIndex)",
                            startTime: formatHHMM(cursor),
                            endTime: formatHHMM(pastEnd),
                            status: .unavailable,
                            note: "已过时段"
                        )
                    )
                    segmentIndex += 1
                    cursor = pastEnd
                }
            }

            if cursor >= window.endMinutes {
                continue
            }

            for resv in mergedReserved {
                if resv.endMinutes <= cursor { continue }
                if resv.startMinutes >= window.endMinutes { break }

                let resvStart = max(resv.startMinutes, cursor)
                let resvEnd = min(resv.endMinutes, window.endMinutes)

                if resvStart > cursor {
                    appendFreeRange(start: cursor, end: resvStart)
                }

                if resvEnd > resvStart {
                    result.append(
                        LibraryTimeSlot(
                            id: "\(devId)-seg-\(segmentIndex)",
                            startTime: formatHHMM(resvStart),
                            endTime: formatHHMM(resvEnd),
                            status: .reserved,
                            note: nil
                        )
                    )
                    segmentIndex += 1
                }

                cursor = max(cursor, resvEnd)
            }

            if cursor < window.endMinutes {
                appendFreeRange(start: cursor, end: window.endMinutes)
            }
        }

        return result
    }

    public static func parseHHMM(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":")
        guard parts.count >= 2,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]),
              (0...24).contains(hour),
              (0...59).contains(minute) else {
            return nil
        }
        return min(hour * 60 + minute, 24 * 60)
    }

    public static func formatHHMM(_ totalMinutes: Int) -> String {
        let clamped = max(0, min(totalMinutes, 23 * 60 + 59))
        let h = clamped / 60
        let m = clamped % 60
        return String(format: "%02d:%02d", h, m)
    }

    public static func mergeIntervals(_ intervals: [LibraryTimeWindow]) -> [LibraryTimeWindow] {
        guard !intervals.isEmpty else { return [] }
        let sorted = intervals.sorted { $0.startMinutes < $1.startMinutes }
        var merged: [LibraryTimeWindow] = [sorted[0]]
        for item in sorted.dropFirst() {
            let last = merged[merged.count - 1]
            if item.startMinutes <= last.endMinutes {
                merged[merged.count - 1] = LibraryTimeWindow(
                    startMinutes: last.startMinutes,
                    endMinutes: max(last.endMinutes, item.endMinutes)
                )
            } else {
                merged.append(item)
            }
        }
        return merged
    }

    private static func minutesRelativeToDay(_ date: Date, dayStart: Date) -> Int {
        Int(floor(date.timeIntervalSince(dayStart) / 60.0))
    }
}
