//  String+Extension.swift

import Foundation

extension String {

    func localized() -> String {
        return NSLocalizedString(self, tableName: "Launcher", comment: "")
    }

    func appendingPathComponent(_ str: String) -> String {
        return (self as NSString).appendingPathComponent(str)
    }

}
