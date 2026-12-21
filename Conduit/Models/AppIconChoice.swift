import Foundation

enum AppIconChoice: String, CaseIterable, Identifiable {
    case mark
    case dark
    case light

    init(alternateIconName: String?) {
        self = Self.allCases.first { $0.alternateIconName == alternateIconName } ?? .mark
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .dark: return AppLocalization.string("Dark")
        case .light: return AppLocalization.string("Light")
        case .mark: return AppLocalization.string("Conduit Mark")
        }
    }

    var alternateIconName: String? {
        switch self {
        case .dark: return "Dark"
        case .light: return "Light"
        case .mark: return nil
        }
    }

    var previewAssetName: String {
        switch self {
        case .dark: return "AppIconPreview"
        case .light: return "AppIconLightPreview"
        case .mark: return "AppIconMarkPreview"
        }
    }
}
