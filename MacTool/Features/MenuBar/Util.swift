import Cocoa
import Defaults

extension NSButton {
    var isChecked: Bool {
        get {
            state == .on
        }
        set {
            state = newValue ? .on : .off
        }
    }
}

struct Icons {
    var helperstatusIcon: NSImage {
        let size = Defaults[.iconSize]
        return create(image: "HelperStatusItemIcon", size, size)
    }

    var removeStatusIcon: NSImage {
        let size = Defaults[.iconSize] / 2
        return create(image: "HelperStatusItemIcon", size, size)
    }

    private func create(image name: String, _ width: Int, _ height: Int) -> NSImage {
        guard let image = Bundle.main.image(forResource: NSImage.Name(name)) else {
            fatalError("get image failed")
        }
        // Bundle.main.image(forResource:) 返回的是 bundle 缓存的同一 NSImage 实例;
        // 直接改它的 size 会污染共享实例(别处再取到的就是被改过 size 的)。先 copy 再改。
        guard let resized = image.copy() as? NSImage else {
            return image
        }
        resized.size = NSSize(width: width, height: height)
        return resized
    }
}
