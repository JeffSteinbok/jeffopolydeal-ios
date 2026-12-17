import UIKit

@MainActor
enum DeviceName {
    static var peerName: String {
        #if targetEnvironment(macCatalyst)
        // Nearby discovery needs a label, not the Mac's host or account name.
        return "Jeffopoly Mac"
        #else
        return UIDevice.current.name
        #endif
    }

    /// Only suggest a name for a possessive label such as "Jeff's iPhone".
    static func guessMyName() -> String? {
        let deviceName = peerName
        guard let range = deviceName.range(of: "’s ") ?? deviceName.range(of: "'s ") else {
            return nil
        }
        let name = String(deviceName[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}
