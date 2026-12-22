import Foundation

var passedTests = 0
var failedTests = 0
var passedAssertions = 0

func check(_ condition: @autoclosure () -> Bool, _ message: String = "", file: String = #file, line: Int = #line) {
    if condition() {
        passedAssertions += 1
    } else {
        failedTests += 1
        let detail = message.isEmpty ? "assertion failed" : message
        print("FAIL [\(file):\(line)] : \(detail)")
    }
}

func checkEqual<T: Equatable>(_ actual: T, _ expected: T, file: String = #file, line: Int = #line) {
    check(actual == expected, "\(actual) != \(expected)", file: file, line: line)
}

func runTest(_ name: String, _ body: () throws -> Void) {
    let before = failedTests
    do {
        try body()
    } catch {
        failedTests += 1
        print("FAIL [\(name)] : \(error)")
    }
    if failedTests == before {
        passedTests += 1
    }
}
