import Foundation

/// Finds `property == constant`, `property < constant` (and the other comparisons), and `array.contains(constant)`
/// terms in the top-level `&&` chain of a `#Predicate`. Any term can narrow candidates through a matching index;
/// the full predicate still filters every candidate.
enum PredicatePlanner {
    static func terms(in predicate: Predicate<some Any>) -> [IndexTerm] {
        let terms = (predicate.expression as? PlannableExpression)?.indexTerms(for: predicate.variable.key) ?? []
        var merged: [IndexTerm] = []
        for term in terms {
            if term.key == nil, let index = merged.firstIndex(where: { $0.key == nil && $0.path == term.path }) {
                merged[index] = IndexTerm(path: term.path, range: merged[index].range.intersection(term.range))
            } else {
                merged.append(term)
            }
        }
        return merged
    }
}

protocol PlannableExpression {
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [IndexTerm]
}

protocol PredicateVariableOperand {
    var variableID: PredicateExpressions.VariableID { get }
}

protocol PredicatePathOperand {
    func path(from variable: PredicateExpressions.VariableID) -> AnyKeyPath?
}

protocol PredicateConstantOperand {
    var constant: AnyHashable? { get }
}

extension PredicateExpressions.Variable: PredicateVariableOperand {
    var variableID: PredicateExpressions.VariableID {
        key
    }
}

extension PredicateExpressions.KeyPath: PredicatePathOperand {
    func path(from variable: PredicateExpressions.VariableID) -> AnyKeyPath? {
        if let root = root as? PredicateVariableOperand {
            return root.variableID == variable ? keyPath : nil
        }
        return (root as? PredicatePathOperand)?.path(from: variable)?.appending(path: keyPath)
    }
}

extension PredicateExpressions.Value: PredicateConstantOperand {
    var constant: AnyHashable? {
        value as? AnyHashable
    }
}

extension PredicateExpressions.Equal: PlannableExpression {
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [IndexTerm] {
        if let path = (lhs as? PredicatePathOperand)?.path(from: variable),
           let constant = (rhs as? PredicateConstantOperand)?.constant
        {
            return [IndexTerm(path: IndexPath(path, elements: false), key: IndexKey(erased: constant))]
        }
        if let path = (rhs as? PredicatePathOperand)?.path(from: variable),
           let constant = (lhs as? PredicateConstantOperand)?.constant
        {
            return [IndexTerm(path: IndexPath(path, elements: false), key: IndexKey(erased: constant))]
        }
        return []
    }
}

extension PredicateExpressions.Comparison: PlannableExpression {
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [IndexTerm] {
        var range = IndexRange()
        let inclusive = op == .lessThanOrEqual || op == .greaterThanOrEqual
        var below = op == .lessThan || op == .lessThanOrEqual
        let path: AnyKeyPath
        let constant: AnyHashable
        if let left = (lhs as? PredicatePathOperand)?.path(from: variable),
           let value = (rhs as? PredicateConstantOperand)?.constant
        {
            (path, constant) = (left, value)
        } else if let right = (rhs as? PredicatePathOperand)?.path(from: variable),
                  let value = (lhs as? PredicateConstantOperand)?.constant
        {
            // `constant < property` bounds the property from below.
            (path, constant, below) = (right, value, !below)
        } else {
            return []
        }
        if below {
            range.upper = IndexKey(erased: constant)
            range.upperInclusive = inclusive
        } else {
            range.lower = IndexKey(erased: constant)
            range.lowerInclusive = inclusive
        }
        return [IndexTerm(path: IndexPath(path, elements: false), range: range)]
    }
}

extension PredicateExpressions.SequenceContains: PlannableExpression {
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [IndexTerm] {
        guard let path = (sequence as? PredicatePathOperand)?.path(from: variable),
              let constant = (element as? PredicateConstantOperand)?.constant
        else { return [] }
        return [IndexTerm(path: IndexPath(path, elements: true), key: IndexKey(erased: constant))]
    }
}

extension PredicateExpressions.Conjunction: PlannableExpression {
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [IndexTerm] {
        ((lhs as? PlannableExpression)?.indexTerms(for: variable) ?? [])
            + ((rhs as? PlannableExpression)?.indexTerms(for: variable) ?? [])
    }
}
