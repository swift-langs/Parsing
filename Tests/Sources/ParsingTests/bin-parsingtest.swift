import Foundation
import Testing

@main
enum ParsingTestCLI {
    static func main() async {
        await TestCLI.run(ParsingTestSuite.suite)
    }
}
