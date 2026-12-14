import Foundation
import Parsing
import Testing

// Security scan 2026-12-12, F5/F32: `Cursor.offset` walked the string from the start,
// so `many` over n characters was O(n²).
// plans/code/depaix/libraries/issues/security/2026-12-12-parsing-quadratic-inputs.md

private func fastest(
    _ body: () throws -> Void
) rethrows -> Double {
    let clock = ContinuousClock()
    var best = Double.infinity

    for _ in 0..<3 {
        let started = clock.now
        try body()
        let elapsed = started.duration(to: clock.now)
        best = min(
            best,
            Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        )
    }

    return best
}

/// Time for `count` against `4 × count` characters; about 4 when linear, 16 when quadratic.
private func ratio(
    small count: Int,
    _ run: (String) throws -> Void
) throws -> (Double, Double, Double) {
    let small = String(repeating: "a", count: count) + "!"
    let large = String(repeating: "a", count: count * 4) + "!"
    let s = try fastest { try run(small) }
    let l = try fastest { try run(large) }
    return (s, l, l / max(s, 1e-6))
}

private struct StressFailure: Error {
    let message: String
}

private func consumed<O>(
    _ result: ParseResult<O>,
    _ expected: Int
) throws {
    switch result {
    case .success(_, let next):
        try Expect.equal(next.offset, expected, "consumed")
    case .failure(let diagnostic):
        throw StressFailure(message: diagnostic.description)
    }
}

extension ParsingTestSuite {
    static var parsingStressSuite: TestSuite {
        TestSuite("parsing-stress") {
            Test("many over 100k and 400k characters is linear") {
                let parser = Char(where: { $0 == "a" }).many()
                let (s, l, r) = try ratio(small: 100_000) { input in
                    try consumed(parser.parse(Cursor(input)), input.count - 1)
                }
                try Expect.true(r < 8, "many: 100k \(s)s, 400k \(l)s, ratio \(r)")
            }

            Test("Many with failing alternatives is linear") {
                let parser = Many(
                    ExpectString("ab").orElse(ExpectString("aa")).orElse(Char(where: { $0 == "a" }).map { String($0) }),
                    min: 0
                )
                let (s, l, r) = try ratio(small: 100_000) { input in
                    try consumed(parser.parse(Cursor(input)), input.count - 1)
                }
                try Expect.true(r < 8, "Many/orElse: 100k \(s)s, 400k \(l)s, ratio \(r)")
            }

            Test("failing at the end of a long TakeWhile is linear") {
                let run = TakeWhile(where: { $0 == "a" })
                let tail = Char(where: { $0 == "a" }).orElse(ExpectString("aa").map { _ in "a" })
                let (s, l, r) = try ratio(small: 250_000) { input in
                    guard case .success(_, let next) = run.parse(Cursor(input)),
                          case .failure = tail.parse(next)
                    else {
                        throw StressFailure(message: "expected failure at the end")
                    }
                }
                try Expect.true(r < 8, "TakeWhile: 250k \(s)s, 1M \(l)s, ratio \(r)")
            }

            Test("offsets stay exact across backtracking and ranges") {
                var cursor = Cursor("héllo, wörld")
                let start = cursor.mark()
                for _ in 0..<7 { cursor.advance() }
                try Expect.equal(cursor.offset, 7, "advanced")
                let range = cursor.range(from: start)
                try Expect.equal(range.start.offset, 0, "range start")
                try Expect.equal(range.end.offset, 7, "range end")
                let middle = cursor.mark()
                cursor.advance(while: { _ in true })
                try Expect.equal(cursor.offset, 12, "end")
                cursor.restore(middle)
                try Expect.equal(cursor.offset, 7, "restored")
                cursor.restore(start)
                try Expect.equal(cursor.offset, 0, "restored to start")
            }
        }
    }
}
