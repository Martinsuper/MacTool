import Foundation
import NativeFeatureRuntime

@main
struct NativeFeatureMain {
    @MainActor
    static func main() {
        guard let feature = Bundle.main.object(forInfoDictionaryKey: "MacToolFeatureID") as? String else { exit(2) }
        NativeFeatureProcess.run(feature: feature)
    }
}
