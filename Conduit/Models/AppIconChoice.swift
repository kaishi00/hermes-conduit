import Foundation

enum AppIconChoice: String, CaseIterable, Identifiable {
    case dark
    case light
    case mark

    init(alternateIconName: String?) {
        self = Self.allCases.first { $0.alternateIconName == alternateIconName } ?? .dark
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
        case .dark: return nil
        case .light: return "Light"
        case .mark: return "Mark"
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
