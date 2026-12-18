import Foundation

/// Finds `property == constant`, comparisons such as `property < constant`, `string.hasPrefix(constant)`, and
/// `array.contains(constant)` terms, combined with `&&` and `||`, in a `#Predicate`. Plans only narrow candidates:
/// the full predicate still filters every candidate.
enum PredicatePlanner {
    static func plan(for predicate: Predicate<some Any>) -> IndexPlan? {
        (predicate.expression as? PlannableExpression)?.indexPlan(for: predicate.variable.key)?.simplified()
    }
}

protocol PlannableExpression {
    func indexPlan(for variable: PredicateExpressions.VariableID) -> IndexPlan?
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
    func indexPlan(for variable: PredicateExpressions.VariableID) -> IndexPlan? {
        if let path = (lhs as? PredicatePathOperand)?.path(from: variable),
           let constant = (rhs as? PredicateConstantOperand)?.constant
        {
            return .term(IndexTerm(path: IndexPath(path, elements: false), key: IndexKey(erased: constant)))
        }
        if let path = (rhs as? PredicatePathOperand)?.path(from: variable),
           let constant = (lhs as? PredicateConstantOperand)?.constant
        {
            return .term(IndexTerm(path: IndexPath(path, elements: false), key: IndexKey(erased: constant)))
        }
        return nil
    }
}

extension PredicateExpressions.Comparison: PlannableExpression {
    func indexPlan(for variable: PredicateExpressions.VariableID) -> IndexPlan? {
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
            return nil
        }
        if below {
            range.upper = IndexKey(erased: constant)
            range.upperInclusive = inclusive
        } else {
            range.lower = IndexKey(erased: constant)
            range.lowerInclusive = inclusive
        }
        return .term(IndexTerm(path: IndexPath(path, elements: false), range: range))
    }
}

extension PredicateExpressions.SequenceContains: PlannableExpression {
    func indexPlan(for variable: PredicateExpressions.VariableID) -> IndexPlan? {
        guard let path = (sequence as? PredicatePathOperand)?.path(from: variable),
              let constant = (element as? PredicateConstantOperand)?.constant
        else { return nil }
        return .term(IndexTerm(path: IndexPath(path, elements: true), key: IndexKey(erased: constant)))
    }
}

extension PredicateExpressions.Conjunction: PlannableExpression {
    /// Either side alone narrows an `&&`, so unplannable sides are dropped.
    func indexPlan(for variable: PredicateExpressions.VariableID) -> IndexPlan? {
        let plans = [lhs, rhs].compactMap { ($0 as? PlannableExpression)?.indexPlan(for: variable) }
        return plans.isEmpty ? nil : .all(plans)
    }
}

extension PredicateExpressions.Disjunction: PlannableExpression {
    /// An `||` narrows only when both sides do.
    func indexPlan(for variable: PredicateExpressions.VariableID) -> IndexPlan? {
        guard let left = (lhs as? PlannableExpression)?.indexPlan(for: variable),
              let right = (rhs as? PlannableExpression)?.indexPlan(for: variable)
        else { return nil }
        return .any([left, right])
    }
}

extension PredicateExpressions.SequenceStartsWith: PlannableExpression {
    /// `string.starts(with:)` becomes the range of strings from the prefix up to the next prefix of the same length.
    func indexPlan(for variable: PredicateExpressions.VariableID) -> IndexPlan? {
        guard let path = (base as? PredicatePathOperand)?.path(from: variable),
              let text = (prefix as? PredicateConstantOperand)?.constant?.base as? String,
              let range = IndexRange(prefix: text)
        else { return nil }
        return .term(IndexTerm(path: IndexPath(path, elements: false), range: range))
    }
}
