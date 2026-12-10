import Foundation

/// Each day is a separate in-memory selection for one room. Nothing is reserved by editing a draft.
struct CommunitySlotDrafts: Equatable, Sendable {
    enum ToggleResult: Equatable { case selected, removed, limitReached, unavailable }
    let venueID: Int
    private var dates = [String: [CommunityVenueSlot]]()

    init(venueID: Int) { self.venueID = venueID }

    func selected(on date: String) -> [CommunityVenueSlot] { dates[date] ?? [] }
    mutating func clear(on date: String) { dates.removeValue(forKey: date) }

    mutating func toggle(_ slot: CommunityVenueSlot, day: CommunityVenueDay, venue: CommunityVenue, now: Date) -> ToggleResult {
        guard venue.id == venueID else { return .unavailable }
        var chosen = selected(on: day.date)
        if let i = chosen.firstIndex(where: { $0.index == slot.index }) {
            chosen.remove(at: i)
            if chosen.isEmpty { clear(on: day.date) } else { dates[day.date] = chosen }
            return .removed
        }
        guard day.slots.contains(slot), slot.canBook(for: venue, at: now) else { return .unavailable }
        guard chosen.count < venue.dailySlotLimit else { return .limitReached }
        chosen.append(slot)
        dates[day.date] = chosen.sorted { $0.index < $1.index }
        return .selected
    }

    /// Recheck every draft on a successful timetable refresh. Ignore failed fetches to avoid losing drafts.
    @discardableResult
    mutating func reconcile(days: [CommunityVenueDay], venue: CommunityVenue, now: Date) -> Int {
        var replacement = [String: [CommunityVenueSlot]]()
        var removed = 0
        for (date, chosen) in dates {
            let live = venue.id == venueID ? days.first(where: { $0.date == date })?.slots ?? [] : []
            // A changed offset produces a different start time even if the original index remains available.
            let valid = chosen.filter { live.contains($0) && $0.canBook(for: venue, at: now) }
            let kept = Array(valid.prefix(venue.dailySlotLimit))
            if !kept.isEmpty { replacement[date] = kept }
            removed += chosen.count - kept.count
        }
        dates = replacement
        return removed
    }

    /// Return the complete group or nil, so a changed slot never results in a smaller silent booking.
    func confirmed(on day: CommunityVenueDay, venue: CommunityVenue, now: Date) -> [CommunityVenueSlot]? {
        let chosen = selected(on: day.date)
        guard venue.id == venueID, !chosen.isEmpty, chosen.count <= venue.dailySlotLimit,
              chosen.allSatisfy({ day.slots.contains($0) && $0.canBook(for: venue, at: now) }) else { return nil }
        return chosen
    }
}
