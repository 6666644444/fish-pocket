import Foundation

/// Which App Store app this build is: the mainland China app or「Fish Pocket Global」(app/project.yml,
/// `DSH_BUNDLE_ID` and `DSH_APP_STORE_ID`). Both come from the build, not from the bundle identifier:
/// a sideloaded copy is re-signed under another id.
enum AppStoreApp {
    /// The edition's bundle ID, which the link registration carries (`CFBundleURLName`).
    static let bundleId = (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])?
        .first?["CFBundleURLName"] as? String ?? "com.wsw.dsh-ios"
    /// The app's page, with no storefront so each reader lands in their own.
    static let page = URL(string: "https://apps.apple.com/app/id\(storeId)")!

    private static let storeId = Bundle.main.object(forInfoDictionaryKey: "DshAppStoreID") as? String ?? "6830703602"
}
