import SwiftUI
import XCTest
@testable import Tessera

final class TypographyTests: XCTestCase {
    func testTextStyleBoundariesAreInclusiveAndAdvanceImmediatelyAbove() {
        let boundaries: [(CGFloat, Font.TextStyle, Font.TextStyle)] = [
            (11.5, .caption2, .caption),
            (12.5, .caption, .footnote),
            (13.5, .footnote, .subheadline),
            (15.5, .subheadline, .callout),
            (16.5, .callout, .body),
            (18.5, .body, .title3),
            (21, .title3, .title2),
            (25, .title2, .title),
            (31, .title, .largeTitle)
        ]
        for (size, style, nextStyle) in boundaries {
            XCTAssertEqual(Typography.textStyle(for: size.nextDown), style, "below \(size)")
            XCTAssertEqual(Typography.textStyle(for: size), style, "at \(size)")
            XCTAssertEqual(Typography.textStyle(for: size.nextUp), nextStyle, "above \(size)")
        }
    }

    func testRepresentativeSizesAndOpenEndedRanges() {
        let examples: [(CGFloat, Font.TextStyle)] = [
            (-1, .caption2), (0, .caption2), (10, .caption2),
            (12, .caption), (13, .footnote), (15, .subheadline),
            (16, .callout), (17, .body), (20, .title3),
            (24, .title2), (28, .title), (34, .largeTitle),
            (100, .largeTitle)
        ]
        for (size, style) in examples {
            XCTAssertEqual(Typography.textStyle(for: size), style, "size \(size)")
        }
    }
}

/// `Btn` reads the chrome material from the design tokens, so tokens built
/// outside `AppearancePreferences.tokens` (terminal-theme chrome, fixed dark
/// tokens) must still carry the user's choice rather than the OS default.
@MainActor
final class NativeControlMaterialTests: XCTestCase {
    func testTokensBuiltAnywhereCarryTheChosenControlMaterial() {
        let saved = ChromeMaterial.controlsDefault
        defer { ChromeMaterial.controlsDefault = saved }
        for material in [ChromeMaterial.solid, .frosted] {
            ChromeMaterial.controlsDefault = material
            XCTAssertEqual(DesignTokens.make(mode: .dark, accent: .blue).controlMaterial, material)
            for (index, theme) in TerminalTheme.all.enumerated() {
                XCTAssertEqual(theme.chromeTokens().controlMaterial, material, "theme \(index)")
            }
        }
    }
}
