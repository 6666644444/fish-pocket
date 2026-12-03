import UIKit

/// Which App Store app this build is: the mainland China app or「Fish Pocket Global」(app/project.yml,
/// `DSH_BUNDLE_ID` and `DSH_APP_STORE_ID`). Both come from the build, not from the bundle identifier:
/// a sideloaded copy is re-signed under another id.
enum AppStoreApp {
    /// The edition's bundle ID, which the link registration carries (`CFBundleURLName`).
    static let bundleId = (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])?
        .first?["CFBundleURLName"] as? String ?? "com.wsw.dsh-ios"
    /// The app's page, with no storefront so each reader lands in their own.
    static let page = URL(string: "https://apps.apple.com/app/id\(storeId)")!

    /// The main icon set's name (app/project.yml, `DSH_APP_ICON`): AppIcon, or AppIconGlobal.
    static let iconName = ((Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"]
        as? [String: Any])?["CFBundleIconName"] as? String ?? "AppIcon"
    /// The main icon for the app's own pages (share poster, shared chats), by its set's name. That is
    /// not always loadable at run time; Fish Pocket Global then shows its icon page preview.
    static var iconImage: UIImage? {
        UIImage(named: iconName) ?? (iconName == "AppIconGlobal" ? UIImage(named: "AppIconPreview/Global") : nil)
    }
    /// The home-screen icon as a picture: the above, or else the bundle's own icon file.
    static var icon: UIImage? {
        if let image = iconImage { return image }
        let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        return (primary?["CFBundleIconFiles"] as? [String])?.last.flatMap { UIImage(named: $0) }
    }

    private static let storeId = Bundle.main.object(forInfoDictionaryKey: "DshAppStoreID") as? String ?? "6830703602"
}
