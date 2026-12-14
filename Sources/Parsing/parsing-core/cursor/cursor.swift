import Foundation
import Position

public struct Cursor: Sendable {
    public let input: String
    public private(set) var index: String.Index
    /// Characters from the start of `input` to `index`. Kept up to date by every move,
    /// so reading it is O(1); repetition and diagnostics read it on every step.
    public private(set) var offset: Int

    public init(_ s: String) { self.input = s; self.index = s.startIndex; self.offset = 0 }

    public var isEOF: Bool { index >= input.endIndex }

    public func peek() -> Character? {
        isEOF ? nil : input[index]
    }

    public mutating func advance() {
        guard !isEOF else { return }
        index = input.index(after: index)
        offset += 1
    }

    public mutating func advance(while predicate: (Character)->Bool) {
        while let c = peek(), predicate(c) { advance() }
    }

    public mutating func skipWhitespace() {
        advance { $0.isWhitespace || $0.isNewline }
    }

    public func mark() -> String.Index { index }
    /// Moves back (or forward) to a mark. Costs the distance moved, which the cursor
    /// already walked to get there, so backtracking stays linear overall.
    public mutating func restore(_ m: String.Index) {
        guard m != index else { return }
        offset += input.distance(from: index, to: m)
        index = m
    }

    public mutating func slice(from start: String.Index) -> String {
        String(input[start..<index])
    }

    // public func range(from start: String.Index) -> SourceRange {
    //     SourceRange(input.distance(from: input.startIndex, to: start), offset)
    // }
    public func range(
        from start: String.Index
    ) -> PositionRange {
        PositionRange(
            uncheckedStart: .init(
                offset - input.distance(from: start, to: index)
            ),
            uncheckedEnd: .init(offset)
        )
    }
}
