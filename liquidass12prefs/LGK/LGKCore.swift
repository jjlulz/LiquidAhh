// Entry points used by the Objective-C settings bundle (loaded with dlopen at runtime).
import UIKit

@objc(LGKCore)
public final class LGKCore: NSObject {

    static var resourceDirectory = ""

    /// 100 = the default look. Set by the tweak from its settings before any glass is created.
    static var blurPercent: Double = 100
    static var saturationPercent: Double = 100

    /// Directory that holds the .metal sources shipped next to this dylib.
    @objc public class func configure(withResourceDirectory path: String) {
        resourceDirectory = path
    }

    /// Blur radius and saturation of the Metal glass, as typed percentages (100 = default).
    @objc public class func setBlurPercent(_ blur: Double, saturationPercent saturation: Double) {
        blurPercent = max(0, min(blur, 1000))
        saturationPercent = max(0, min(saturation, 1000))
    }

    /// True only if Metal works and the glass shaders compile and link on this device.
    @MainActor @objc public class func isAvailable() -> Bool {
        LiquidGlassRenderer.shared != nil
    }
}
