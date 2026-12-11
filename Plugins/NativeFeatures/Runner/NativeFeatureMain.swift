import Foundation

// 每插件 Target 只链接自身 Feature 的运行时库（见 project.yml），
// 按编译条件选择对应模块；测试宿主链接全量 NativeFeatureRuntime。
#if MACTOOL_UI_TEST_HOST
import NativeFeatureRuntime
#elseif MACTOOL_FEATURE_CLIPBOARD
import NativeFeatureClipboardRuntime
#elseif MACTOOL_FEATURE_SCREENSHOT
import NativeFeatureScreenshotRuntime
#elseif MACTOOL_FEATURE_LAUNCHER
import NativeFeatureLauncherRuntime
#elseif MACTOOL_FEATURE_SCROLL
import NativeFeatureScrollRuntime
#endif

@main
struct NativeFeatureMain {
    @MainActor
    static func main() {
        guard let feature = Bundle.main.object(forInfoDictionaryKey: "MacToolFeatureID") as? String else { exit(2) }
        NativeFeatureProcess.run(feature: feature)
    }
}
