/// Live documents by ID. Each ID is stored once and keeps a stable number while it is live, so secondary indexes
/// refer to documents by number instead of repeating IDs. An open-addressing hash of numbers into parallel arrays
/// costs about 60 bytes per document, against about 75 for a `DocumentTable`.
struct DocumentTable: Sequence, ExpressibleByDictionaryLiteral {
    private var ids: [String] = []
    private var locations: [RecordLocation] = []
    /// `0` is empty; otherwise the document number plus one. The count is always a power of two.
    private var slots: [UInt32] = []
    private var freeNumbers: [UInt32] = []
    private(set) var count = 0
    /// Bytes of the journal that live documents occupy, used to estimate reclaimable space.
    private(set) var liveBytes: UInt64 = 0

    private static let placeholder = RecordLocation(offset: 0, length: 0, position: 0, revision: 0)

    init() {}

    init(dictionaryLiteral elements: (String, RecordLocation)...) {
        for (id, location) in elements {
            self[id] = location
        }
    }

    mutating func reserveCapacity(_ capacity: Int) {
        ids.reserveCapacity(capacity)
        locations.reserveCapacity(capacity)
        let needed = Self.slotCount(for: capacity)
        if needed > slots.count {
            rehash(to: needed)
        }
    }

    /// One past the highest document number ever assigned.
    var numberLimit: Int {
        ids.count
    }

    var keys: [String] {
        ids.filter { !$0.isEmpty }
    }

    /// Replaces every live location with the one in `relocated`, keeping document numbers, so indexes stay valid.
    /// `relocated` must hold exactly the live IDs.
    mutating func relocate(to relocated: DocumentTable) {
        liveBytes = 0
        for number in ids.indices where !ids[number].isEmpty {
            if let location = relocated[ids[number]] {
                locations[number] = location
                liveBytes += Self.size(of: location)
            }
        }
    }

    func number(of id: String) -> UInt32? {
        guard !slots.isEmpty else { return nil }
        let mask = slots.count - 1
        var slot = id.hashValue & mask
        while true {
            let stored = slots[slot]
            if stored == 0 {
                return nil
            }
            if ids[Int(stored - 1)] == id {
                return stored - 1
            }
            slot = (slot + 1) & mask
        }
    }

    /// Live documents in journal order, so scans read each record once. Sorts plain integers rather than
    /// tuples holding strings, which avoids reference counting during the sort.
    func fileOrder() -> [(id: String, location: RecordLocation)] {
        var order: [(offset: UInt64, position: UInt32, number: UInt32)] = []
        order.reserveCapacity(count)
        for number in ids.indices where !ids[number].isEmpty {
            order.append((locations[number].offset, UInt32(locations[number].position), UInt32(number)))
        }
        order.sort { ($0.offset, $0.position) < ($1.offset, $1.position) }
        return order.map { (id: ids[Int($0.number)], location: locations[Int($0.number)]) }
    }

    /// Checks `likely` first, which skips hashing when a cache lists documents in table order.
    func number(of id: String, likely: UInt32) -> UInt32? {
        if Int(likely) < ids.count, ids[Int(likely)] == id {
            return likely
        }
        return number(of: id)
    }

    func id(of number: UInt32) -> String {
        ids[Int(number)]
    }

    subscript(id: String) -> RecordLocation? {
        get {
            number(of: id).map { locations[Int($0)] }
        }
        set {
            if let newValue {
                upsert(id, newValue)
            } else {
                remove(id)
            }
        }
    }

    func makeIterator() -> AnyIterator<(key: String, value: RecordLocation)> {
        var number = 0
        return AnyIterator {
            while number < ids.count {
                defer { number += 1 }
                if !ids[number].isEmpty {
                    return (key: ids[number], value: locations[number])
                }
            }
            return nil
        }
    }

    private static func size(of location: RecordLocation) -> UInt64 {
        UInt64(location.element?.range.count ?? location.length)
    }

    private static func slotCount(for count: Int) -> Int {
        var slots = 8
        while slots * 3 < count * 4 + 4 {
            slots *= 2
        }
        return slots
    }

    /// One hash and one probe: the walk that looks for `id` ends at the empty slot it is inserted into.
    private mutating func upsert(_ id: String, _ location: RecordLocation) {
        if slots.count * 3 < (count + 1) * 4 {
            rehash(to: Self.slotCount(for: count + 1))
        }
        let mask = slots.count - 1
        var slot = id.hashValue & mask
        while slots[slot] != 0 {
            let existing = Int(slots[slot] - 1)
            if ids[existing] == id {
                liveBytes = liveBytes - Self.size(of: locations[existing]) + Self.size(of: location)
                locations[existing] = location
                return
            }
            slot = (slot + 1) & mask
        }
        let number: UInt32
        if let reused = freeNumbers.popLast() {
            number = reused
            ids[Int(number)] = id
            locations[Int(number)] = location
        } else {
            number = UInt32(ids.count)
            ids.append(id)
            locations.append(location)
        }
        slots[slot] = number + 1
        count += 1
        liveBytes += Self.size(of: location)
    }

    private mutating func remove(_ id: String) {
        guard !slots.isEmpty else { return }
        let mask = slots.count - 1
        var slot = id.hashValue & mask
        while true {
            let stored = slots[slot]
            if stored == 0 {
                return
            }
            if ids[Int(stored - 1)] == id {
                break
            }
            slot = (slot + 1) & mask
        }
        let number = Int(slots[slot] - 1)
        // Backward-shift deletion keeps every remaining entry reachable from its home slot without tombstones.
        var hole = slot
        var next = slot
        while true {
            next = (next + 1) & mask
            let stored = slots[next]
            if stored == 0 {
                break
            }
            let home = ids[Int(stored - 1)].hashValue & mask
            let stays = hole <= next ? (hole < home && home <= next) : (hole < home || home <= next)
            if !stays {
                slots[hole] = stored
                hole = next
            }
        }
        slots[hole] = 0
        liveBytes -= Self.size(of: locations[number])
        ids[number] = ""
        locations[number] = Self.placeholder
        freeNumbers.append(UInt32(number))
        count -= 1
    }

    private mutating func rehash(to slotCount: Int) {
        slots = Array(repeating: 0, count: slotCount)
        let mask = slotCount - 1
        for (number, id) in ids.enumerated() where !id.isEmpty {
            var slot = id.hashValue & mask
            while slots[slot] != 0 {
                slot = (slot + 1) & mask
            }
            slots[slot] = UInt32(number + 1)
        }
    }
}
