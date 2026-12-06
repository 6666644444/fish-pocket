/// Validates a page against the pinned DSH log cut before it can replace any UI state.
struct SessionHistoryPage {
    let events: [JSON]
    let hasMore: Bool

    init?(_ reply: JSON, before: Int, through: Int) {
        guard reply["cursor"].double == Double(through), let more = reply["hasMore"].bool,
              case .array(let records) = reply["records"] else { return nil }
        var previous = -1
        var events: [JSON] = []
        events.reserveCapacity(records.count)
        for record in records {
            let event = record["event"]
            guard let raw = event["seq"].double, let seq = Int(exactly: raw), seq > previous, seq < before, seq <= through,
                  event["type"].string != nil else { return nil }
            events.append(event)
            previous = seq
        }
        guard !more || !events.isEmpty else { return nil }
        self.events = events
        hasMore = more
    }
}
