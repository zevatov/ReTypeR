import Foundation
import SwiftUI

class PreferencesManager: ObservableObject {
    static let shared = PreferencesManager()
    
    @AppStorage("isToastEnabled") var isToastEnabled: Bool = true
    @AppStorage("autoSelectAllText") var autoSelectAllText: Bool = true
    @AppStorage("switchLayoutAfterConversion") var switchLayoutAfterConversion: Bool = true
    @AppStorage("isAppEnabled") var isAppEnabled: Bool = true
    @AppStorage("isHistoryEnabled") var isHistoryEnabled: Bool = true
    @AppStorage("isConversionLogEnabled") var isConversionLogEnabled: Bool = true
    @AppStorage("isSmartRecognitionEnabled") var isSmartRecognitionEnabled: Bool = true
    
    @AppStorage("primaryLayoutID") var primaryLayoutID: String = "com.apple.keylayout.ABC"
    @AppStorage("secondaryLayoutID") var secondaryLayoutID: String = "com.apple.keylayout.Russian"
    
    init() {
        // Automatic keyboard layout detection for defaults
        LayoutMapper.shared.refreshAvailableLayouts()
        let installed = LayoutMapper.shared.getInstalledLayouts()
        
        if UserDefaults.standard.string(forKey: "primaryLayoutID") == nil {
            if let abc = installed.first(where: { $0.id == "com.apple.keylayout.ABC" }) {
                primaryLayoutID = abc.id
            } else if let us = installed.first(where: { $0.id == "com.apple.keylayout.US" }) {
                primaryLayoutID = us.id
            } else if let english = installed.first(where: {
                let lower = $0.id.lowercased()
                return !lower.contains("russian")
                    && (lower.contains("abc") || lower.contains(".us") || lower.contains("english"))
            }) {
                primaryLayoutID = english.id
            } else if let first = installed.first {
                primaryLayoutID = first.id
            }
        }
        if UserDefaults.standard.string(forKey: "secondaryLayoutID") == nil {
            if let russianExact = installed.first(where: { $0.id == "com.apple.keylayout.Russian" }) {
                secondaryLayoutID = russianExact.id
            } else if let russian = installed.first(where: {
                let lower = $0.id.lowercased()
                return lower.contains("russian") || lower.hasSuffix(".ru")
            }) {
                secondaryLayoutID = russian.id
            } else if let fallback = installed.first(where: { $0.id != primaryLayoutID }) {
                secondaryLayoutID = fallback.id
            }
        }
        updateMapping()
    }
    
    // Call this when layouts change
    func updateMapping() {
        LayoutMapper.shared.buildBidirectionalMap(layoutAID: primaryLayoutID, layoutBID: secondaryLayoutID)
    }
}
