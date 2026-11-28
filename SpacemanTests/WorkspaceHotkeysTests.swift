import Carbon
import XCTest
@testable import Spaceman

final class WorkspaceHotkeysTests: XCTestCase {
    func testOnlyOptionTabCycles() {
        let tab = WorkspaceHotkeys.bindings.filter { $0.key == UInt32(kVK_Tab) }
        XCTAssertEqual(tab.map(\.modifiers), [UInt32(optionKey)])
        XCTAssertEqual(tab.map(\.action), [.cycleSpaces])
    }

    func testDigitsRegisterOnlyOptionAndOptionShift() {
        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                      kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        XCTAssertEqual(WorkspaceHotkeys.bindings.count, 19)
        for (index, digit) in digits.enumerated() {
            let bindings = WorkspaceHotkeys.bindings.filter { $0.key == UInt32(digit) }
            XCTAssertEqual(bindings.map(\.modifiers), [UInt32(optionKey), UInt32(optionKey | shiftKey)])
            XCTAssertEqual(bindings.map(\.action), [.switchToSpace(index + 1), .moveWindowToSpace(index + 1)])
        }
    }
}
