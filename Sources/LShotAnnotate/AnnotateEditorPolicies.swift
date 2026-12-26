import Foundation
import LShotCore

/// Derives the next available step counter number independently for digit and letter pools.
/// Computing directly from `document.items` keeps number reuse consistent across delete, duplicate,
/// undo, redo, and reset without storing mutable counter state.
public enum StepCounterNumberPool {
    /// Smallest positive integer not used by step counters of the same style (`useLetters`),
    /// optionally excluding one item ID (e.g. when converting an existing counter's style).
    public static func nextAvailable(
        in items: [AnnotationItem],
        useLetters: Bool,
        excluding excludedID: UUID? = nil
    ) -> Int {
        var used = Set<Int>()
        for item in items {
            if item.id == excludedID { continue }
            if case let .stepCounter(_, _, num, letters, _, _) = item.payload, letters == useLetters {
                used.insert(num)
            }
        }
        var candidate = 1
        while used.contains(candidate) {
            candidate += 1
        }
        return candidate
    }

    /// Returns `true` if `items` contains at least one `.stepCounter` annotation.
    public static func containsCounters(_ items: [AnnotationItem]) -> Bool {
        items.contains { item in
            if case .stepCounter = item.payload { return true }
            return false
        }
    }
}

/// Default stroke width policy for stroke-capable annotation tools (S preset = 2.5pt).
public enum AnnotationStrokeDefaults {
    public static let defaultWidth: Double = 2.5

    /// Returns a family identifier for tools that expose stroke width, or `nil` otherwise.
    public static func family(of tool: AnnotationToolKind) -> String? {
        switch tool {
        case .arrow, .curvedArrow, .doubleArrow:
            return "arrow"
        case .rectangle:
            return "rectangle"
        case .filledRectangle:
            return "filledRectangle"
        case .ellipse:
            return "ellipse"
        case .line:
            return "line"
        case .pen:
            return "pen"
        case .highlighter:
            return "highlighter"
        default:
            return nil
        }
    }

    /// Resets stroke width to `defaultWidth` when switching to a different stroke-capable tool family
    /// with no annotation currently selected.
    public static func shouldResetWidth(
        from old: AnnotationToolKind,
        to new: AnnotationToolKind,
        hasSelection: Bool
    ) -> Bool {
        guard !hasSelection, let newFamily = family(of: new) else { return false }
        return family(of: old) != newFamily
    }
}
