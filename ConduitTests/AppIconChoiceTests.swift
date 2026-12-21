import UIKit
import XCTest
@testable import Conduit

final class AppIconChoiceTests: XCTestCase {
    func testRestoresSystemSelectionAndReturnsToPrimaryIcon() {
        XCTAssertEqual(AppIconChoice.allCases, [.mark, .dark, .light])
        XCTAssertNil(AppIconChoice.mark.alternateIconName)
        XCTAssertEqual(AppIconChoice.light.alternateIconName, "Light")
        XCTAssertEqual(AppIconChoice.dark.alternateIconName, "Dark")
        XCTAssertEqual(AppIconChoice(alternateIconName: "Mark"), .mark)
        for choice in AppIconChoice.allCases {
            XCTAssertEqual(AppIconChoice(alternateIconName: choice.alternateIconName), choice)
        }
        XCTAssertEqual(AppIconChoice(alternateIconName: "unknown"), .mark)
    }

    @MainActor
    func testBuiltAppIncludesPreviewsAndAlternateIconsForBothDeviceFamilies() throws {
        for choice in AppIconChoice.allCases {
            XCTAssertNotNil(UIImage(named: choice.previewAssetName), choice.previewAssetName)
        }
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            let icons = try XCTUnwrap(info[key] as? [String: Any], key)
            let alternates = try XCTUnwrap(icons["CFBundleAlternateIcons"] as? [String: [String: Any]])
            for name in AppIconChoice.allCases.compactMap(\.alternateIconName) {
                let files = try XCTUnwrap(alternates[name]?["CFBundleIconFiles"] as? [String], name)
                let sizes = key == "CFBundleIcons" ? [120, 180] : [152, 167]
                for size in sizes {
                    let file = "icon-\(name.lowercased())-\(size)"
                    XCTAssertTrue(files.contains(file), "\(key) missing \(file)")
                    let path = try XCTUnwrap(Bundle.main.path(forResource: file, ofType: "png"), file)
                    let image = try XCTUnwrap(UIImage(contentsOfFile: path)?.cgImage, file)
                    XCTAssertEqual(image.width, size)
                    XCTAssertEqual(image.height, size)
                }
            }
        }
    }
}
