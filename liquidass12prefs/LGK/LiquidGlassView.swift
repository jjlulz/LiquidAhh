//
//  LiquidGlassView.swift
//  LiquidGlass
//
//  Created by Alexey Demin on 2025-12-05.
//

import UIKit
import simd
import MetalKit
import MetalPerformanceShaders

struct LiquidGlass {

    /// Maximum number of rectangles supported in the shader.
    static let maxRectangles = 16

    /// Mirror the Metal 'ShaderUniforms' exactly for buffer binding.
    struct ShaderUniforms {
        var resolution: SIMD2<Float> = .zero
        var contentsScale: Float = .zero
        var touchPoint: SIMD2<Float> = .zero
        var shapeMergeSmoothness: Float = .zero
        var cornerRadius: Float = .zero
        var cornerRoundnessExponent: Float = 2
        var materialTint: SIMD4<Float> = .zero
        var glassThickness: Float
        var refractiveIndex: Float
        var dispersionStrength: Float
        var fresnelDistanceRange: Float
        var fresnelIntensity: Float
        var fresnelEdgeSharpness: Float
        var glareDistanceRange: Float
        var glareAngleConvergence: Float
        var glareOppositeSideBias: Float
        var glareIntensity: Float
        var glareEdgeSharpness: Float
        var glareDirectionOffset: Float
        var rectangleCount: Int32 = .zero
        var rectangles: (
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
            SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
        ) = (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero,
             .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)
    }

    let shaderUniforms: ShaderUniforms
    let backgroundTextureSizeCoefficient: Double
    let backgroundTextureScaleCoefficient: Double
    let backgroundTextureBlurRadius: Double
    var tintColor: UIColor?
    var shadowOverlay: Bool = false

    static func thumb(magnification: Double = 1) -> Self {
        .init(
            shaderUniforms: .init(
                materialTint: .init(x: 0.9, y: 0.95, z: 1.0, w: 0.15),
                glassThickness: 10,
                refractiveIndex: 1.11,
                dispersionStrength: 5,
                fresnelDistanceRange: 70,
                fresnelIntensity: 0,
                fresnelEdgeSharpness: 0,
                glareDistanceRange: 30,
                glareAngleConvergence: 0,
                glareOppositeSideBias: 0,
                glareIntensity: 0.01,
                glareEdgeSharpness: -0.2,
                glareDirectionOffset: .pi * 0.9
            ),
            backgroundTextureSizeCoefficient: 1 / magnification,
            backgroundTextureScaleCoefficient: magnification,
            backgroundTextureBlurRadius: 0,
            shadowOverlay: true
        )
    }

    static let lens = Self.init(
        shaderUniforms: .init(
            glassThickness: 6,
            refractiveIndex: 1.1,
            dispersionStrength: 15,
            fresnelDistanceRange: 70,
            fresnelIntensity: 0,
            fresnelEdgeSharpness: 0,
            glareDistanceRange: 30,
            glareAngleConvergence: 0.1,
            glareOppositeSideBias: 1,
            glareIntensity: 0.1,
            glareEdgeSharpness: -0.1,
            glareDirectionOffset: -.pi / 4
        ),
        backgroundTextureSizeCoefficient: 1.1,
        backgroundTextureScaleCoefficient: 0.8,
        backgroundTextureBlurRadius: 0,
        shadowOverlay: true
    )

    static let regular = Self.init(
        shaderUniforms: .init(
            glassThickness: 10,
            refractiveIndex: 1.5,
            dispersionStrength: 5,
            fresnelDistanceRange: 70,
            fresnelIntensity: 0,
            fresnelEdgeSharpness: 0,
            glareDistanceRange: 30,
            glareAngleConvergence: 0.1,
            glareOppositeSideBias: 1,
            glareIntensity: 0.1,
            glareEdgeSharpness: -0.15,
            glareDirectionOffset: -.pi / 4
        ),
        backgroundTextureSizeCoefficient: 1,
        backgroundTextureScaleCoefficient: 0.2,
        backgroundTextureBlurRadius: 0.3,
        tintColor: UIColor.lgDynamic(
            light: UIColor(
                red: 0.9023525731,
                green: 0.9509486998,
                blue: 1,
                alpha: 0.8002892298
            ),
            dark: UIColor(
                red: 0,
                green: 0.04958364581,
                blue: 0.09951775161,
                alpha: 0.7981493615
            )
        )
    )
}

final class BackdropView: UIView {

    override class var layerClass: AnyClass {
        NSClassFromString("CABackdropLayer") ?? CALayer.self
    }

    init() {
        super.init(frame: .zero)

        isUserInteractionEnabled = false
        setPrivateValue(false, forKey: "layerUsesCoreImageFilters")
        setPrivateValue(true, forKey: "windowServerAware")
        setPrivateValue(UUID().uuidString, forKey: "groupName")
    }

    private func setPrivateValue(_ value: Any, forKey key: String) {
        let setter = "set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
        guard layer.responds(to: NSSelectorFromString(setter)) else { return }
        layer.setValue(value, forKey: key)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class ShadowView: UIView {

    init() {
        super.init(frame: .zero)

        isUserInteractionEnabled = false
        backgroundColor = .clear
        layer.compositingFilter = "multiplyBlendMode"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        let shadowRadius = 3.5
        let path = UIBezierPath(
            roundedRect: bounds.insetBy(dx: -1, dy: -shadowRadius / 2),
            cornerRadius: bounds.height / 2
        )
        let innerPill = UIBezierPath(
            roundedRect: bounds.insetBy(dx: 0, dy: shadowRadius / 2),
            cornerRadius: bounds.height / 2
        ).reversing()

        path.append(innerPill)
        layer.shadowPath = path.cgPath
        layer.shadowRadius = shadowRadius
        layer.shadowOpacity = 0.2
        layer.shadowOffset = .init(width: 0, height: shadowRadius + 2)
    }
}

final class LiquidGlassRenderer {
    static let shared = LiquidGlassRenderer()

    let device: MTLDevice
    let pipelineState: MTLRenderPipelineState

    private init() {
        // Keep Metal objects local until setup is complete.
        // This avoids accessing self before all stored properties are initialized.
        guard let metalDevice = MTLCreateSystemDefaultDevice() else {
            fatalError("Metal not supported")
        }

        let library = Self.loadLibrary(device: metalDevice)

        let vertexFunction = library.makeFunction(name: "fullscreenQuad")!
        let fragmentFunction = library.makeFunction(name: "liquidGlassEffect")!

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm

        let metalPipelineState = try! metalDevice.makeRenderPipelineState(
            descriptor: pipelineDescriptor
        )

        // Initialize stored properties after setup is complete.
        self.device = metalDevice
        self.pipelineState = metalPipelineState
    }

    private static func loadLibrary(device: MTLDevice) -> MTLLibrary {
#if SWIFT_PACKAGE
        if let library = try? device.makeDefaultLibrary(bundle: .module) {
            return library
        }
#else
        let mainBundle = Bundle(for: LiquidGlassView.self)

        if let bundleURL = mainBundle.url(
            forResource: "LiquidGlassKitShaderResources",
            withExtension: "bundle"
        ),
        let bundle = Bundle(url: bundleURL),
        let library = try? device.makeDefaultLibrary(bundle: bundle) {
            return library
        }

        if let library = try? device.makeDefaultLibrary(bundle: mainBundle) {
            if library.functionNames.contains("liquidGlassEffect") {
                return library
            }
        }
#endif

        let options = MTLCompileOptions()
        options.languageVersion = .version2_0

        return try! device.makeLibrary(
            source: LiquidGlassShaderSource.combined,
            options: options
        )
    }
}

final class LiquidGlassView: MTKView {

    let liquidGlass: LiquidGlass

    var commandQueue: MTLCommandQueue!
    var uniformsBuffer: MTLBuffer!
    var zeroCopyBridge: ZeroCopyBridge!

    private var backgroundTexture: MTLTexture?

    var autoCapture: Bool = true
    var touchPoint: CGPoint? = nil
    var frames: [CGRect] = []

    private weak var shadowView: ShadowView?
    private let backdropView = BackdropView()

    init(_ liquidGlass: LiquidGlass) {
        self.liquidGlass = liquidGlass

        super.init(
            frame: .zero,
            device: LiquidGlassRenderer.shared.device
        )

        if liquidGlass.shadowOverlay {
            let shadowView = ShadowView()
            addSubview(shadowView)
            self.shadowView = shadowView
        }

        setupMetal()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    func setupMetal() {
        guard let device else { return }

        commandQueue = device.makeCommandQueue()!

        uniformsBuffer = device.makeBuffer(
            length: MemoryLayout<LiquidGlass.ShaderUniforms>.stride,
            options: []
        )!

        zeroCopyBridge = .init(device: device)

        isOpaque = false
        layer.isOpaque = false

        isPaused = false
    }

    // MARK: - Background Capture

    enum CaptureMethod {
        case backdrop
        case rootView
    }

    static var captureMethod: CaptureMethod =
        NSClassFromString("CABackdropLayer") != nil ? .backdrop : .rootView

    func captureBackground() {
        switch LiquidGlassView.captureMethod {
        case .backdrop:
            captureBackdrop()
        case .rootView:
            captureRootView()
        }
    }

    func captureRootView() {
        guard let rootView = findRootView() else { return }

        let sizeCoefficient = liquidGlass.backgroundTextureSizeCoefficient
        let scaleCoefficient =
            layer.contentsScale * liquidGlass.backgroundTextureScaleCoefficient

        let currentLayer = layer.presentation() ?? layer
        let frameInRoot = currentLayer.convert(
            currentLayer.bounds,
            to: rootView.layer
        )

        let captureSize = CGSize(
            width: frameInRoot.width * sizeCoefficient,
            height: frameInRoot.height * sizeCoefficient
        )

        let captureRectInRoot = CGRect(
            x: frameInRoot.midX - captureSize.width / 2,
            y: frameInRoot.midY - captureSize.height / 2,
            width: captureSize.width,
            height: captureSize.height
        )

        backgroundTexture = zeroCopyBridge.render { context in
            let wasHidden = isHidden
            isHidden = true
            defer { isHidden = wasHidden }

            context.scaleBy(
                x: scaleCoefficient,
                y: scaleCoefficient
            )

            context.translateBy(
                x: -captureRectInRoot.origin.x,
                y: -captureRectInRoot.origin.y
            )

            let rootViewLayer =
                rootView.layer.presentation() ?? rootView.layer

            rootViewLayer.render(in: context)
        }

        blurTexture()
    }

    func captureBackdrop() {
        guard let superview else { return }

        let sizeCoefficient = liquidGlass.backgroundTextureSizeCoefficient
        let scaleCoefficient =
            layer.contentsScale * liquidGlass.backgroundTextureScaleCoefficient

        let currentLayer = layer.presentation() ?? layer
        let frameInSuperview = currentLayer.convert(
            currentLayer.bounds,
            to: superview.layer
        )

        let captureSize = CGSize(
            width: frameInSuperview.width * sizeCoefficient,
            height: frameInSuperview.height * sizeCoefficient
        )

        let captureOrigin = CGPoint(
            x: frameInSuperview.midX - captureSize.width / 2,
            y: frameInSuperview.midY - captureSize.height / 2
        )

        backdropView.frame = CGRect(
            origin: captureOrigin,
            size: captureSize
        )

        if backdropView.superview !== superview {
            superview.insertSubview(backdropView, belowSubview: self)
        }

        backgroundTexture = zeroCopyBridge.render { context in
            context.scaleBy(
                x: scaleCoefficient,
                y: scaleCoefficient
            )

            UIGraphicsPushContext(context)
            backdropView.drawHierarchy(
                in: backdropView.bounds,
                afterScreenUpdates: false
            )
            UIGraphicsPopContext()
        }

        blurTexture()
    }

    func blurTexture() {
        guard liquidGlass.backgroundTextureBlurRadius > 0,
              let device,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              var backgroundTexture else {
            return
        }

        let sigma = Float(
            liquidGlass.backgroundTextureBlurRadius * layer.contentsScale
        )

        let blur = MPSImageGaussianBlur(
            device: device,
            sigma: sigma
        )

        blur.edgeMode = .clamp

        blur.encode(
            commandBuffer: commandBuffer,
            inPlaceTexture: &backgroundTexture,
            fallbackCopyAllocator: nil
        )

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }

    func updateUniforms() {
        var uniforms = liquidGlass.shaderUniforms
        let scaleFactor = layer.contentsScale

        uniforms.resolution = .init(
            x: Float(bounds.width * scaleFactor),
            y: Float(bounds.height * scaleFactor)
        )

        uniforms.contentsScale = Float(scaleFactor)
        uniforms.shapeMergeSmoothness = 0.2

        let effectiveFrames = frames.isEmpty ? [bounds] : frames

        uniforms.rectangleCount = Int32(
            min(effectiveFrames.count, LiquidGlass.maxRectangles)
        )

        var rects: [SIMD4<Float>] = []

        for i in 0..<LiquidGlass.maxRectangles {
            if i < effectiveFrames.count {
                let frame = effectiveFrames[i]

                rects.append(
                    SIMD4<Float>(
                        Float(frame.origin.x),
                        Float(frame.origin.y),
                        Float(frame.width),
                        Float(frame.height)
                    )
                )
            } else {
                rects.append(.zero)
            }
        }

        uniforms.rectangles = (
            rects[0], rects[1], rects[2], rects[3],
            rects[4], rects[5], rects[6], rects[7],
            rects[8], rects[9], rects[10], rects[11],
            rects[12], rects[13], rects[14], rects[15]
        )

        if let touchPoint {
            uniforms.touchPoint = .init(
                x: Float(touchPoint.x),
                y: Float(touchPoint.y)
            )
        }

        uniforms.cornerRadius = Float(layer.cornerRadius)

        if let tintColor = liquidGlass.tintColor {
            uniforms.materialTint = tintColor.toSimdFloat4()
        }

        uniformsBuffer.contents()
            .assumingMemoryBound(to: LiquidGlass.ShaderUniforms.self)
            .pointee = uniforms
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        updateUniforms()

        let scale =
            layer.contentsScale *
            liquidGlass.backgroundTextureSizeCoefficient *
            liquidGlass.backgroundTextureScaleCoefficient

        let width = Int(bounds.width * scale)
        let height = Int(bounds.height * scale)

        guard width > 0, height > 0 else { return }

        zeroCopyBridge.setupBuffer(
            width: width,
            height: height
        )

        shadowView?.frame = bounds
    }

    override func draw(_ rect: CGRect) {
        if autoCapture {
            captureBackground()
        }

        guard let drawable = currentDrawable,
              let renderPassDesc = currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(
                descriptor: renderPassDesc
              ) else {
            return
        }

        encoder.setRenderPipelineState(
            LiquidGlassRenderer.shared.pipelineState
        )

        encoder.setFragmentBuffer(
            uniformsBuffer,
            offset: 0,
            index: 0
        )

        if let texture = backgroundTexture {
            encoder.setFragmentTexture(texture, index: 0)
        }

        encoder.drawPrimitives(
            type: .triangleStrip,
            vertexStart: 0,
            vertexCount: 4
        )

        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

extension UIColor {
    func toSimdFloat4() -> SIMD4<Float> {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0

        getRed(
            &r,
            green: &g,
            blue: &b,
            alpha: &a
        )

        return .init(
            x: Float(r),
            y: Float(g),
            z: Float(b),
            w: Float(a)
        )
    }
}

extension UIView {
    func findRootView() -> UIView? {
        var current: UIView? = superview

        while let parent = current?.superview {
            current = parent
        }

        return current
    }
}

extension UIColor {
    static func lgDynamic(light: UIColor, dark: UIColor) -> UIColor {
        if #available(iOS 13.0, *) {
            return UIColor {
                $0.userInterfaceStyle == .dark ? dark : light
            }
        }

        return light
    }

    static var lgTertiaryLabel: UIColor {
        if #available(iOS 13.0, *) {
            return .tertiaryLabel
        }

        return UIColor(
            red: 60 / 255,
            green: 60 / 255,
            blue: 67 / 255,
            alpha: 0.3
        )
    }

    static var lgQuaternaryLabel: UIColor {
        if #available(iOS 13.0, *) {
            return .quaternaryLabel
        }

        return UIColor(
            red: 60 / 255,
            green: 60 / 255,
            blue: 67 / 255,
            alpha: 0.18
        )
    }
}
