/// How a `#Predicate` can narrow candidates through indexes: a term, an intersection (`&&`), or a union (`||`).
/// A union is usable only when every branch is, since documents outside an indexed branch could still match.
indirect enum IndexPlan {
    case term(IndexTerm)
    case all([IndexPlan])
    case any([IndexPlan])

    /// Every term, for checking whether any index applies.
    var terms: [IndexTerm] {
        switch self {
        case let .term(term): [term]
        case let .all(plans), let .any(plans): plans.flatMap(\.terms)
        }
    }

    /// Merges comparisons on the same property inside an intersection into one range.
    func simplified() -> IndexPlan {
        switch self {
        case .term:
            return self
        case let .any(plans):
            return .any(plans.map { $0.simplified() })
        case let .all(plans):
            var merged: [IndexPlan] = []
            for plan in plans.map({ $0.simplified() }) {
                if case let .term(term) = plan, term.key == nil,
                   let index = merged.firstIndex(where: {
                       if case let .term(existing) = $0 { existing.key == nil && existing.path == term.path } else { false }
                   }),
                   case let .term(existing) = merged[index]
                {
                    merged[index] = .term(IndexTerm(path: term.path, range: existing.range.intersection(term.range)))
                } else {
                    merged.append(plan)
                }
            }
            return merged.count == 1 ? merged[0] : .all(merged)
        }
    }
}
