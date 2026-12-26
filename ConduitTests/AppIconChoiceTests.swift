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

    func testATapChangesTheIconOnlyWhenTheSystemShowsAnother() {
        func change(_ choice: AppIconChoice, systemName: String?) -> Bool {
            choice.needsChange(saved: AppIconChoice(alternateIconName: systemName), systemName: systemName)
        }
        XCTAssertFalse(change(.mark, systemName: nil))
        XCTAssertFalse(change(.light, systemName: "Light"))
        XCTAssertTrue(change(.dark, systemName: nil))
        XCTAssertTrue(change(.mark, systemName: "Light"))
        // Names the system kept that Conduit doesn't have: Mark clears them.
        XCTAssertTrue(change(.mark, systemName: "Mark"))
        XCTAssertTrue(change(.mark, systemName: "unknown"))
    }

    @MainActor
    func testBuiltAppIncludesPreviewsAndAlternateIconsForBothDeviceFamilies() throws {
        for choice in AppIconChoice.allCases {
            XCTAssertNotNil(UIImage(named: choice.previewAssetName), choice.previewAssetName)
        }
        // Bundle resolves device-qualified keys into the base key for this
        // process. Inspect the packaged plist itself to check both families.
        let data = try Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let info = try XCTUnwrap(plist as? [String: Any])
        let liveIcons = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])
        let liveAlternates = try XCTUnwrap(liveIcons["CFBundleAlternateIcons"] as? [String: Any])
        for name in AppIconChoice.allCases.compactMap(\.alternateIconName) {
            XCTAssertNotNil(liveAlternates[name], "Missing runtime alternate: \(name)")
        }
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
