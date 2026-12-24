import Foundation
import enum Grammar.Grammar
import Lexing
import Parsing
import Position

/// Native, ordered-choice compiler for the supported non-left-recursive Grammar IR.
/// The older Parsing.Grammar DSL remains unchanged in its own module.
public struct GrammarParser: Sendable {
    public struct Node: Sendable {
        public let name: String
        public let field: String?
        public let text: String?
        public let children: [Node]
        public let range: Range<Position.Offset<Position.Unit.UTF8>>

        public init(
            name: String,
            field: String? = nil,
            text: String? = nil,
            children: [Node] = [],
            range: Range<Position.Offset<Position.Unit.UTF8>>
        ) {
            self.name = name
            self.field = field
            self.text = text
            self.children = children
            self.range = range
        }

        func isCounted(as member: Grammar.Count.Member) -> Bool {
            switch member {
            case .field(let name): field == name
            // A literal's node has the name of the token it was read as.
            case .symbol(.production(let name)): text == nil && self.name == name
            case .symbol(.terminal(let name)): text != nil && self.name == name
            }
        }

        func withField(_ name: String) -> Self {
            Self(name: self.name, field: name, text: text,
                 children: children, range: range)
        }
    }

    public enum Failure: Swift.Error, Sendable {
        case unsupported_left_recursion(String)
        case unsupported_precedence
        case lexical(LexicalDiagnostic)
        case syntax(Diagnostic)
    }

    public let language: Grammar.Language
    private let lexer: GrammarLexer
    private let inlinePatterns: [String: NSRegularExpression]

    public init(language: Grammar.Language) throws {
        let analysis = try language.analyze()
        if let name = analysis.left_recursive.sorted().first {
            throw Failure.unsupported_left_recursion(name)
        }
        if language.productions.contains(where: { Self.hasPrecedence($0.expression) }) {
            throw Failure.unsupported_precedence
        }
        var patterns: [String: NSRegularExpression] = [:]
        for production in language.productions {
            try Self.collectPatterns(production.expression, into: &patterns)
        }
        self.language = language
        self.lexer = try GrammarLexer(language: language)
        self.inlinePatterns = patterns
    }

    /// A standard Parsing.TokenParser, consuming the grammar's canonical LexingResult.
    public func parser() -> AnyTokenParser<Node> {
        production(language.start, Expectations())
    }

    public func parse(_ source: String, filePath: String? = nil) throws -> Node {
        let lexed = try lexer.lex(source)
        if let error = lexed.diagnostics.first {
            throw Failure.lexical(error)
        }
        let cursor = TokenCursor(lexing: lexed, selection: .significant, filePath: filePath)
        let expectations = Expectations()
        switch production(language.start, expectations).parse(cursor) {
        case .failure(let diagnostic):
            throw Failure.syntax(Self.located(expectations.diagnostic(replacing: diagnostic), in: cursor))
        case .success(let node, let next):
            guard next.isEOF else {
                throw Failure.syntax(Self.located(expectations.diagnostic(replacing: Diagnostic(
                    "Unexpected trailing grammar tokens",
                    range: next.currentRange,
                    utf8Range: next.currentUTF8Range
                )), in: cursor))
            }
            return node
        }
    }

    /// Failed alternatives carry only their byte range: most are discarded, and a line and column
    /// for each was most of the parser's time. The reported one gets its line and column here.
    private static func located(_ diagnostic: Diagnostic, in cursor: TokenCursor) -> Diagnostic {
        guard diagnostic.range == nil, let bytes = diagnostic.utf8Range, let textMap = cursor.textMap,
              let range = try? textMap.legacyRange(bytes) else {
            return diagnostic
        }
        return Diagnostic(
            diagnostic.message,
            severity: diagnostic.severity,
            range: range,
            utf8Range: bytes,
            committed: diagnostic.committed
        )
    }

    /// A production's parser, built the first time it is entered in a parse and reused after:
    /// building it again for every entry, line and value was most of the parser's allocations.
    private func production(_ name: String, _ expectations: Expectations) -> AnyTokenParser<Node> {
        AnyTokenParser { cursor in
            expectations.production(name) { built(name, expectations) }.parse(cursor)
        }
    }

    private func built(_ name: String, _ expectations: Expectations) -> AnyTokenParser<Node> {
        guard let definition = language.production(named: name) else {
            return AnyTokenParser { _ in
                .failure(Diagnostic("Undefined production '\(name)'", committed: true))
            }
        }
        let body = expression(definition.expression, expectations)
        return AnyTokenParser { cursor in
            switch body.parse(cursor) {
            case .failure(let diagnostic):
                return .failure(diagnostic)
            case .success(let children, let next):
                guard let range = next.utf8Range(from: cursor.index) else {
                    return .failure(Diagnostic(
                        "Missing UTF-8 range for production '\(name)'",
                        utf8Range: cursor.currentUTF8Range,
                        committed: true
                    ))
                }
                let node = Node(name: name, children: children, range: range)
                if let violation = Self.violation(of: definition.counts, in: node) {
                    return .failure(violation)
                }
                return .success(node, next)
            }
        }
    }

    /// The first member that occurs too often, at its place, or else one that is missing, at the node.
    /// Committed: the text is read, so another alternative or the end of a repetition isn't the answer.
    private static func violation(of counts: [Grammar.Count], in node: Node) -> Diagnostic? {
        guard !counts.isEmpty else { return nil }
        var tooMany: (message: String, range: Range<Position.Offset<Position.Unit.UTF8>>)?
        var missing: String?
        for count in counts {
            let found = node.children.filter { $0.isCounted(as: count.member) }
            if let maximum = count.maximum, found.count > maximum {
                let extra = found[maximum]
                if tooMany.map({ extra.range.lowerBound.offset < $0.range.lowerBound.offset }) ?? true {
                    tooMany = (
                        maximum == 1
                            ? "Second \(count.label) in \(node.name)"
                            : "More than \(maximum) times \(count.label) in \(node.name)",
                        extra.range
                    )
                }
            } else if found.count < count.minimum, missing == nil {
                missing = count.minimum == 1
                    ? "\(node.name) needs \(count.label)"
                    : "\(node.name) needs \(count.label) at least \(count.minimum) times"
            }
        }
        if let tooMany {
            return Diagnostic(tooMany.message, utf8Range: tooMany.range, committed: true)
        }
        return missing.map { Diagnostic($0, utf8Range: node.range, committed: true) }
    }

    private func expression(_ value: Grammar.Expression, _ expectations: Expectations) -> AnyTokenParser<[Node]> {
        switch value {
        case .blank:
            return AnyTokenParser { .success([], $0) }
        case .literal(let text):
            return terminal(expectations, expected: "literal '\(text)'", accepts: { _, raw in raw == text })
        case .pattern(let pattern):
            guard let regex = inlinePatterns[pattern] else {
                return AnyTokenParser { cursor in
                    .failure(Diagnostic("Uncompiled pattern '\(pattern)'",
                                        utf8Range: cursor.currentUTF8Range, committed: true))
                }
            }
            return terminal(expectations, expected: "pattern '\(pattern)'", accepts: { _, raw in
                let range = NSRange(location: 0, length: (raw as NSString).length)
                guard let result = regex.firstMatch(in: raw, options: [.anchored], range: range) else {
                    return false
                }
                return result.range == range
            })
        case .symbol(.terminal(let name)):
            return terminal(expectations, expected: "terminal '\(name)'", accepts: { found, _ in found == name })
        case .symbol(.production(let name)):
            return production(name, expectations).map { [$0] }
        case .sequence(let children):
            let parts = children.map { expression($0, expectations) }
            return AnyTokenParser { cursor in
                var current = cursor
                var all: [Node] = []
                for part in parts {
                    switch part.parse(current) {
                    case .failure(let diagnostic):
                        return .failure(diagnostic)
                    case .success(let nodes, let next):
                        all.append(contentsOf: nodes)
                        current = next
                    }
                }
                return .success(all, current)
            }
        case .choice(let children):
            let alternatives = children.map { expression($0, expectations) }
            return AnyTokenParser { cursor in
                var best: Diagnostic?
                for alternative in alternatives {
                    switch alternative.parse(cursor) {
                    case .success(let nodes, let next):
                        return .success(nodes, next)
                    case .failure(let diagnostic):
                        if diagnostic.committed { return .failure(diagnostic) }
                        let candidate = diagnostic.utf8Range?.lowerBound.offset ?? -1
                        let previous = best?.utf8Range?.lowerBound.offset ?? -1
                        if best == nil || candidate > previous { best = diagnostic }
                    }
                }
                return .failure(best ?? Diagnostic(
                    "No grammar alternative matched",
                    range: cursor.currentRange,
                    utf8Range: cursor.currentUTF8Range
                ))
            }
        case .optional(let child):
            return expression(child, expectations).optional().map { $0 ?? [] }
        case .repeat0(let child):
            return repeated(expression(child, expectations), min: 0)
        case .repeat1(let child):
            return repeated(expression(child, expectations), min: 1)
        case .statements(let child, let separators):
            return statements(expression(child, expectations), separators: separators)
        case .field(let name, let child):
            return expression(child, expectations).map { $0.map { $0.withField(name) } }
        case .precedence:
            return AnyTokenParser { cursor in
                .failure(Diagnostic("Native precedence is not compiled",
                                    utf8Range: cursor.currentUTF8Range, committed: true))
            }
        }
    }

    /// A repetition that needs a separator or a newline before every part but the first. A missing
    /// one is a committed failure: the text after it was read as another statement. A separator gives no
    /// node, so a tree is the same with newlines and with separators.
    private func statements(
        _ part: AnyTokenParser<[Node]>,
        separators: [String]
    ) -> AnyTokenParser<[Node]> {
        // Not in "Expected …": it can come after any statement, so it would be in every message.
        let separator = terminal(nil, expected: "separator", accepts: { _, raw in separators.contains(raw) })
        let one = repeated(part, min: 0, limit: 1)
        let choices = ["newline"] + separators.map { "'\($0)'" }
        let missing = "Missing " + choices.dropLast().joined(separator: ", ") + " or " + choices.last!
        return AnyTokenParser { cursor in
            var current = cursor
            var nodes: [Node] = []
            var separated = true
            while true {
                switch one.parse(current) {
                case .failure(let diagnostic):
                    return .failure(diagnostic)
                case .success(let matched, let next):
                    guard next.index > current.index else { return .success(nodes, current) }
                    if !separated, !current.startsLine {
                        let word = (current.peek()?.string() ?? "").prefix { !$0.isWhitespace && $0 != "{" }
                        return .failure(Diagnostic(
                            "\(missing) before '\(word)'",
                            utf8Range: current.currentUTF8Range,
                            committed: true
                        ))
                    }
                    nodes.append(contentsOf: matched)
                    current = next
                }
                if case .success(_, let next) = separator.parse(current) {
                    current = next
                    separated = true
                } else {
                    separated = false
                }
            }
        }
    }

    private func repeated(
        _ part: AnyTokenParser<[Node]>,
        min: Int,
        limit: Int = .max
    ) -> AnyTokenParser<[Node]> {
        AnyTokenParser { cursor in
            var current = cursor
            var nodes: [Node] = []
            var count = 0
            while count < limit {
                switch part.parse(current) {
                case .success(let matched, let next):
                    guard next.index > current.index else {
                        return .failure(Diagnostic(
                            "Repeated grammar expression consumed no input",
                            range: current.currentRange,
                            utf8Range: current.currentUTF8Range,
                            committed: true
                        ))
                    }
                    nodes.append(contentsOf: matched)
                    count += 1
                    current = next
                case .failure(let diagnostic):
                    let failedAt = diagnostic.utf8Range?.lowerBound.offset ?? -1
                    let startedAt = current.currentUTF8Range?.lowerBound.offset ?? -1
                    // A failed candidate that consumed part of a production
                    // must not be mistaken for the end of a repetition.
                    if diagnostic.committed || failedAt > startedAt {
                        return .failure(diagnostic)
                    }
                    return count >= min ? .success(nodes, current) : .failure(diagnostic)
                }
            }
            return .success(nodes, current)
        }
    }

    private func terminal(
        _ expectations: Expectations?,
        expected: String,
        accepts: @Sendable @escaping (String, String) -> Bool
    ) -> AnyTokenParser<[Node]> {
        let message = "Expected \(expected)"
        return AnyTokenParser { cursor in
            guard case .grammar_terminal(let name, let raw)? = cursor.peek(),
                  accepts(name, raw) else {
                expectations?.record(expected, at: cursor)
                return .failure(Diagnostic(message, utf8Range: cursor.currentUTF8Range))
            }
            var next = cursor
            next.advance()
            guard let range = next.utf8Range(from: cursor.index) else {
                return .failure(Diagnostic(
                    "Missing UTF-8 terminal range",
                    utf8Range: cursor.currentUTF8Range,
                    committed: true
                ))
            }
            return .success([Node(name: name, text: raw, range: range)], next)
        }
    }

    private static func hasPrecedence(_ value: Grammar.Expression) -> Bool {
        switch value {
        case .precedence: true
        case .sequence(let children), .choice(let children):
            children.contains(where: hasPrecedence)
        case .optional(let child), .repeat0(let child), .repeat1(let child), .field(_, let child):
            hasPrecedence(child)
        case .statements(let child, _): hasPrecedence(child)
        default: false
        }
    }

    private static func collectPatterns(
        _ value: Grammar.Expression,
        into result: inout [String: NSRegularExpression]
    ) throws {
        switch value {
        case .pattern(let source):
            guard result[source] == nil else { return }
            result[source] = try NSRegularExpression(pattern: source)
        case .sequence(let children), .choice(let children):
            for child in children { try collectPatterns(child, into: &result) }
        case .optional(let child), .repeat0(let child), .repeat1(let child),
             .field(_, let child), .precedence(_, _, let child):
            try collectPatterns(child, into: &result)
        case .statements(let child, _):
            try collectPatterns(child, into: &result)
        default:
            break
        }
    }
}

/// What was expected at the furthest place any alternative reached. A failed alternative stops a
/// repetition without an error, so its expectations would be lost; this keeps them, so that an
/// error lists everything that could have come there: "Expected 'details' or 'resolvable' or '}'".
private final class Expectations: @unchecked Sendable {
    private let lock = NSLock()
    private var offset = -1
    private var utf8Range: Range<Position.Offset<Position.Unit.UTF8>>?
    private var expected: [String] = []
    /// The productions built so far in this parse, by name.
    private var productions: [String: AnyTokenParser<GrammarParser.Node>] = [:]

    func production(
        _ name: String,
        build: () -> AnyTokenParser<GrammarParser.Node>
    ) -> AnyTokenParser<GrammarParser.Node> {
        lock.lock()
        if let found = productions[name] {
            lock.unlock()
            return found
        }
        lock.unlock()
        let parser = build()
        lock.lock()
        defer { lock.unlock() }
        if let found = productions[name] { return found }
        productions[name] = parser
        return parser
    }

    func record(_ what: String, at cursor: TokenCursor) {
        let at = cursor.currentUTF8Range?.lowerBound.offset ?? -1
        lock.lock()
        defer { lock.unlock() }
        if at > offset {
            offset = at
            utf8Range = cursor.currentUTF8Range
            expected = []
        }
        if at == offset, !expected.contains(what) {
            expected.append(what)
        }
    }

    /// The furthest expectations, unless the failure is committed or got further.
    func diagnostic(replacing failure: Diagnostic) -> Diagnostic {
        lock.lock()
        defer { lock.unlock() }
        let failed = failure.utf8Range?.lowerBound.offset ?? -1
        guard !failure.committed, !expected.isEmpty, offset >= failed else {
            return failure
        }
        return Diagnostic(
            "Expected " + expected.joined(separator: " or "),
            utf8Range: utf8Range
        )
    }
}
