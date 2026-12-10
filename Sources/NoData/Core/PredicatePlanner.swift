import Foundation

/// Finds `property == constant` and `array.contains(constant)` terms in the top-level `&&` chain of a `#Predicate`.
/// Any term can narrow candidates through a matching index; the full predicate still filters every candidate.
enum PredicatePlanner {
    static func terms(in predicate: Predicate<some Any>) -> [(path: IndexPath, key: IndexKey)] {
        (predicate.expression as? PlannableExpression)?.indexTerms(for: predicate.variable.key) ?? []
    }
}

protocol PlannableExpression {
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [(path: IndexPath, key: IndexKey)]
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
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [(path: IndexPath, key: IndexKey)] {
        if let path = (lhs as? PredicatePathOperand)?.path(from: variable),
           let constant = (rhs as? PredicateConstantOperand)?.constant
        {
            return [(IndexPath(path, elements: false), IndexKey(erased: constant))]
        }
        if let path = (rhs as? PredicatePathOperand)?.path(from: variable),
           let constant = (lhs as? PredicateConstantOperand)?.constant
        {
            return [(IndexPath(path, elements: false), IndexKey(erased: constant))]
        }
        return []
    }
}

extension PredicateExpressions.SequenceContains: PlannableExpression {
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [(path: IndexPath, key: IndexKey)] {
        guard let path = (sequence as? PredicatePathOperand)?.path(from: variable),
              let constant = (element as? PredicateConstantOperand)?.constant
        else { return [] }
        return [(IndexPath(path, elements: true), IndexKey(erased: constant))]
    }
}

extension PredicateExpressions.Conjunction: PlannableExpression {
    func indexTerms(for variable: PredicateExpressions.VariableID) -> [(path: IndexPath, key: IndexKey)] {
        ((lhs as? PlannableExpression)?.indexTerms(for: variable) ?? [])
            + ((rhs as? PlannableExpression)?.indexTerms(for: variable) ?? [])
    }
}
