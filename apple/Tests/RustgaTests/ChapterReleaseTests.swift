import XCTest
@testable import Rustga

/// "Chapters 3+8" style uploads are hidden by default, so the name check has to
/// tell them apart from a plain "Chapter 3" — and from a range of volumes.
final class ChapterReleaseTests: XCTestCase {
    private func chapter(_ name: String) -> Chapter {
        Chapter(url: "https://example.com/ch/\(name)", name: name, number: nil, scanlator: nil, uploadedAt: 0)
    }

    func testCombinedNames() {
        for name in ["Chapters 3+8", "Chapter 3 + 8", "Ch 3 & 8", "chapters 3-8",
                     "Chapter 3 and 8", "3+8", "Ch. 12–14"] {
            XCTAssertTrue(chapter(name).isCombinedRelease, name)
        }
    }

    func testSingleChapterNames() {
        for name in ["Chapter 3", "Chapters 3", "Vol. 3 Chapter 8", "Chapter 3.5",
                     "Chapter 3 (end)", "Chapter 3 by Group 8", "Extra"] {
            XCTAssertFalse(chapter(name).isCombinedRelease, name)
        }
    }
}
