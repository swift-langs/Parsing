import Errors
import Foundation
import enum Grammar.Grammar
import GrammarParsing
import GrammarSyntax
import Parsing
import Position
import Syntax
import SyntaxLSP
import Testing

@main
enum GrammarParsingTestCLI {
    static func main() async {
        let reporter = PlainTextTestReporter(
            verbose: CommandLine.arguments.contains("--verbose"),
            output: ClosureTestTextOutput { text in
                FileHandle.standardOutput.write(Data(text.utf8))
            }
        )
        let result = await TestRunner.run(suite, sink: reporter)
        Foundation.exit(result.isFailure ? 1 : 0)
    }

    static let suite = TestSuite("grammar-native-parsing") {
        Test("Grammar.Language drives lexing and native token combinators") {
            let compiled = try GrammarParser(language: language())
            let source = "let alpha = beta\r\nlet gamma = delta"
            let document = try compiled.parse(source)
            try Expect.equal(document.name, "file", "root production")
            try Expect.equal(document.children.count, 2, "two assignments")
            try Expect.equal(document.range.upperBound.offset, source.utf8.count,
                             "source-backed root range")
            let first = document.children[0]
            try Expect.equal(first.name, "assignment", "production node")
            try Expect.equal(first.children[1].field, "name", "declared field")
            try Expect.equal(first.children[1].text, "alpha", "matched source text")
            try Expect.equal(first.children[3].field, "value", "value field")
        }
        Test("structured bridge retains fields, repetitions and canonical hierarchy") {
            let compiled = try GrammarParser(language: language())
            let source = "let alpha = beta\nlet gamma = delta"
            let result = try compiled.parseStructured(source)
            try Expect.equal(result.root.children.count, 2, "original hierarchy retained")
            try Expect.equal(result.match.range.offsets, 0..<source.count, "exact source match")
            try Expect.equal(result.match.captures.map(\.name),
                             ["name", "value", "name", "value"], "repeated field ordering")
            try Expect.equal(result.match.captures.map(\.value),
                             ["alpha", "beta", "gamma", "delta"], "source-backed values")
        }
        Test("structured bridge rejects partial-grapheme legacy spans") {
            let lower = try Position.Offset<Position.Unit.UTF8>(0)
            let upper = try Position.Offset<Position.Unit.UTF8>(1)
            let partial = GrammarParser.Node(name: "token", field: "part", text: "e",
                                             range: lower..<upper)
            try Expect.throwsError("Character bridge never rounds a combining sequence") {
                _ = try partial.structuredMatch(in: "e\u{301}")
            }
        }
        Test("grammar roles and exact UTF-16 LSP spans derive from one language") {
            let grammar = try emojiLanguage()
            let source = "\u{1F415}alpha\r\n\u{1F415}beta"
            let output = try GrammarSyntaxProjection(language: grammar, source: source)
            try Expect.equal(output.tree.children.count, 2, "two parsed items")
            let lexical = output.document.captures.filter {
                $0.layer == .lexical && $0.kind.name != "@extra"
            }
            let fields = output.document.captures.filter {
                $0.layer == .syntactic && $0.kind.name == "@field:name"
            }
            try Expect.equal(lexical.count, 4, "four significant lexemes")
            try Expect.equal(fields.count, 2, "two field captures")
            let legend = try SyntaxLSP.Legend(types: ["keyword", "variable"])
            let tokens = try SyntaxLSP.project(document: output.document, legend: legend, rules: [
                .init(selector: .init(role: .keyword, layer: .lexical), type: "keyword"),
                .init(selector: .init(role: .identifier, layer: .lexical), type: "variable")
            ])
            try Expect.equal(SyntaxLSP.encode(tokens), [
                0, 0, 2, 0, 0,
                0, 2, 5, 1, 0,
                1, 0, 2, 0, 0,
                0, 2, 4, 1, 0
            ], "emoji UTF-16 units and CRLF split")
        }
        Test("Tree-sitter and native parsing agree on supported grammar fixtures") {
            try GrammarBackendParity.run(language())
        }
        Test("syntax failure includes exact UTF-8 source range") {
            let compiled = try GrammarParser(language: language())
            do {
                _ = try compiled.parse("let = value")
                try Expect.true(false, "expected failed identifier")
            } catch let failure as GrammarParser.Failure {
                guard case .syntax(let diagnostic) = failure else { throw failure }
                try Expect.equal(diagnostic.utf8Range?.lowerBound.offset, 4,
                                 "failure at equals token")
                let report = failure.report
                try Expect.equal(report.diagnostic.identity?.raw, "parsing.grammar.syntax", "code")
                try Expect.equal(report.diagnostic[field: "source.offset"]?.value, .integer(4), "offset")
                try Expect.equal(report.presentation.reason, diagnostic.message, "the diagnostic is the reason")
                try Expect.equal(report.effectiveDisposition, .invalid_input, "the source must change")
            }
        }
        Test("repetition preserves partially matched production diagnostics") {
            let compiled = try GrammarParser(language: language())
            do {
                _ = try compiled.parse("let a = b\nlet = c")
                try Expect.true(false, "malformed second statement must fail")
            } catch GrammarParser.Failure.syntax(let diagnostic) {
                try Expect.equal(diagnostic.utf8Range?.lowerBound.offset, 14,
                                 "failure at second assignment equals")
            }
        }
        Test("a failure lists everything that could have come there") {
            let grammar = try Grammar.Language(name: "fields", start: "root", productions: [
                .init(name: "root", expression: .sequence([
                    .literal("{"),
                    .repeat0(.choice([
                        .sequence([.literal("a"), .literal("="), .symbol(.terminal("word"))]),
                        .sequence([.literal("b"), .literal("="), .symbol(.terminal("word"))])
                    ])),
                    .literal("}")
                ]))
            ], terminals: [
                .init(name: "word", pattern: .regex("[a-z]+"))
            ], extras: [.pattern("[ ]+")], word: "word")
            let compiled = try GrammarParser(language: grammar)
            do {
                _ = try compiled.parse("{ a = x c = y }")
                try Expect.true(false, "an unknown field must fail")
            } catch GrammarParser.Failure.syntax(let diagnostic) {
                try Expect.equal(diagnostic.utf8Range?.lowerBound.offset, 8, "at the unknown field")
                try Expect.equal(
                    diagnostic.message,
                    "Expected literal 'a' or literal 'b' or literal '}'",
                    "the fields the repetition could have read, and the end"
                )
            }
            do {
                _ = try compiled.parse("{ a = }")
                try Expect.true(false, "a missing value must fail")
            } catch GrammarParser.Failure.syntax(let diagnostic) {
                try Expect.equal(diagnostic.message, "Expected terminal 'word'", "the furthest place wins")
            }
        }
        Test("counts are checked where a production ends") {
            let compiled = try GrammarParser(language: countedLanguage())
            func failure(_ source: String) throws -> Diagnostic {
                let result = Result { try compiled.parse(source) }
                guard case .failure(GrammarParser.Failure.syntax(let diagnostic)) = result else {
                    throw CountFailure.unexpected(source)
                }
                return diagnostic
            }
            let entries = try compiled.parse("entry { tag b id = a tag c }\nentry { id = d tag e }")
            try Expect.equal(entries.children.count, 2, "any order, any number of tags")

            let second = try failure("entry { id = a tag b id = c id = d }")
            try Expect.equal(second.message, "Second id in entry", "one too many")
            try Expect.equal(second.utf8Range?.lowerBound.offset, 26, "at the second value")
            try Expect.true(second.range != nil, "with its line and column")

            let missing = try failure("entry { id = a tag b }\nentry { tag c }")
            try Expect.equal(missing.message, "entry needs id", "missing")
            try Expect.equal(missing.utf8Range?.lowerBound.offset, 23, "at the second entry")

            try Expect.equal(try failure("entry { id = a }").message, "entry needs a tag", "the label as written")
            try Expect.equal(
                try failure("entry { tag a id = b tag c tag d }").message, "More than 2 times a tag in entry", "a higher limit"
            )
        }
        Test("statements need a newline or a separator between them") {
            let compiled = try GrammarParser(language: statementLanguage())
            func failure(_ source: String) throws -> Diagnostic {
                let result = Result { try compiled.parse(source) }
                guard case .failure(GrammarParser.Failure.syntax(let diagnostic)) = result else {
                    throw CountFailure.unexpected(source)
                }
                return diagnostic
            }
            func tags(_ source: String) throws -> Int {
                let body: GrammarParser.Node = try compiled.parse(source)
                return body.children.filter { $0.name == "tag" }.count
            }
            try Expect.equal(try tags("{ }"), 0, "none")
            try Expect.equal(try tags("{ tag a }"), 1, "nothing after the last")
            try Expect.equal(try tags("{ tag a; }"), 1, "a separator after the last")
            try Expect.equal(try tags("{ tag a; tag b;tag c }"), 3, "on one line")
            try Expect.equal(try tags("{ tag a\n tag b // tag x\n tag\nc\n}"), 3, "on lines, also within one and after a comment")
            try Expect.equal(try tags("{ tag a;\n tag b\r\n; tag c }"), 3, "both")
            try Expect.equal(try tags("{ tag { tag a; tag b }\n tag c }"), 2, "nested")

            let onOneLine = try compiled.parse("{ tag a; tag b; }")
            try Expect.equal(onOneLine.children.map { $0.text ?? $0.name }, ["{", "tag", "tag", "}"], "a separator gives no node")

            let missing = try failure("{ tag a; tag b tag c }")
            try Expect.equal(missing.message, "Missing newline or ';' before 'tag'", "neither")
            try Expect.equal(missing.utf8Range?.lowerBound.offset, 15, "at the next statement")
            try Expect.true(missing.range != nil, "with its line and column")
            try Expect.equal(
                try failure("{ tag { tag a } tag b }").message, "Missing newline or ';' before 'tag'", "also after a block"
            )
            try Expect.equal(
                try failure("{ tag a; ; }").message, "Expected literal 'tag' or literal '}'", "one separator, not listed"
            )
            try Expect.equal(try failure("{ tag a tag }").message.hasPrefix("Expected"), true, "a broken statement goes first")
        }
        Test("unrecognized scalar is returned as lexical failure") {
            let compiled = try GrammarParser(language: language())
            do {
                _ = try compiled.parse("let x = 🐕")
                try Expect.true(false, "expected lexical error")
            } catch GrammarParser.Failure.lexical(let diagnostic) {
                try Expect.equal(diagnostic.range.lowerBound.offset, 8, "start")
                try Expect.equal(diagnostic.range.upperBound.offset, 12, "end")
            }
        }
        Test("left recursion is refused before parsing") {
            let grammar = try Grammar.Language(name: "recursive", start: "root", productions: [
                .init(name: "root", expression: .choice([
                    .symbol(.production("root")), .literal("x")
                ]))
            ])
            do {
                _ = try GrammarParser(language: grammar)
                try Expect.true(false, "left recursion cannot use ordered-choice compiler")
            } catch GrammarParser.Failure.unsupported_left_recursion("root") {}
        }
        Test("precedence is refused rather than silently ignored") {
            let grammar = try Grammar.Language(name: "precedence", start: "root", productions: [
                .init(name: "root", expression: .precedence(1, .left, .literal("x")))
            ])
            do {
                _ = try GrammarParser(language: grammar)
                try Expect.true(false, "precedence requires a dedicated native lowering")
            } catch GrammarParser.Failure.unsupported_precedence {}
        }
    }

    private enum CountFailure: Swift.Error { case unexpected(String) }

    private static func countedLanguage() throws -> Grammar.Language {
        try Grammar.Language(name: "counted", start: "file", productions: [
            .init(name: "file", expression: .repeat0(.symbol(.production("entry")))),
            .init(
                name: "entry",
                expression: .sequence([
                    .literal("entry"), .literal("{"),
                    .repeat0(.choice([
                        .sequence([.literal("id"), .literal("="), .field("id", .symbol(.terminal("word")))]),
                        .symbol(.production("tag"))
                    ])),
                    .literal("}")
                ]),
                counts: [
                    .init(.field("id"), minimum: 1, maximum: 1),
                    .init(.symbol(.production("tag")), label: "a tag", minimum: 1, maximum: 2)
                ]
            ),
            .init(name: "tag", expression: .sequence([.literal("tag"), .symbol(.terminal("word"))]))
        ], terminals: [
            .init(name: "word", pattern: .regex("[a-z]+"))
        ], extras: [.pattern("[ \\n]+")], word: "word")
    }

    private static func statementLanguage() throws -> Grammar.Language {
        try Grammar.Language(name: "statements", start: "body", productions: [
            .init(name: "body", expression: .sequence([
                .literal("{"), .statements(.symbol(.production("tag")), separators: [";"]), .literal("}")
            ])),
            .init(name: "tag", expression: .sequence([
                .literal("tag"), .choice([.symbol(.production("body")), .symbol(.terminal("word"))])
            ]))
        ], terminals: [
            .init(name: "word", pattern: .regex("[a-z]+")),
            .init(name: "comment", pattern: .regex("//[^\\n]*"))
        ], extras: [.pattern("[ \\r\\n]+"), .symbol(.terminal("comment"))], word: "word")
    }

    private static func emojiLanguage() throws -> Grammar.Language {
        try Grammar.Language(name: "emoji_assignments", start: "file", productions: [
            .init(name: "file", expression: .repeat1(.symbol(.production("item")))),
            .init(name: "item", expression: .sequence([
                .symbol(.terminal("glyph")),
                .field("name", .symbol(.terminal("identifier")))
            ]))
        ], terminals: [
            .init(name: "glyph", pattern: .literal("\u{1F415}"), role: "keyword"),
            .init(name: "identifier", pattern: .regex("[a-z]+"), role: "variable")
        ], extras: [.pattern("[ \\t\\r\\n]+")])
    }

    private static func language() throws -> Grammar.Language {
        try Grammar.Language(name: "assignment", start: "file", productions: [
            .init(name: "file", expression: .repeat1(.symbol(.production("assignment")))),
            .init(name: "assignment", expression: .sequence([
                .symbol(.terminal("let_keyword")),
                .field("name", .symbol(.terminal("identifier"))),
                .literal("="),
                .field("value", .symbol(.terminal("identifier")))
            ]))
        ], terminals: [
            .init(name: "let_keyword", pattern: .literal("let"), role: "keyword"),
            .init(name: "identifier", pattern: .regex("[a-z]+"), role: "variable")
        ], extras: [.pattern("[ \\t\\r\\n]+")], word: "identifier")
    }
}
