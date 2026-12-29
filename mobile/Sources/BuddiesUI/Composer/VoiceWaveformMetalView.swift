import BuddiesVoice
import Metal
import MetalKit
import QuartzCore
import SwiftUI

/// Embedded Metal shader source compiled directly by the device GPU (`MTLDevice.makeLibrary(source:)`),
/// requiring no offline Xcode Metal Toolchain component while running native 60fps per-pixel MSL shaders
/// across iOS Simulator, iPhone, and macOS.
public enum VoiceWaveformMetalSource {
    public static let vertexFunctionName = "voiceWaveformVertex"
    public static let fragmentFunctionName = "voiceWaveformFragment"

    public static let shaderSource: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct VoiceWaveformUniforms {
        float2 resolution;
        float2 pointsSize;
        float time;
        float energy;
        float active;
        float isLight;
        float4 primary;
        float4 secondary;
        float4 warmAccent;
        float4 ground;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    inline float hash12(float2 p) {
        float3 p3 = fract(float3(p.xyx) * 0.1031);
        p3 += dot(p3, p3.yzx + 33.33);
        return fract((p3.x + p3.y) * p3.z);
    }

    vertex VertexOut voiceWaveformVertex(uint vid [[vertex_id]]) {
        // Full-screen triangle covering clip space with top-left UV origin (0,0) -> bottom-right (1,1).
        float2 pos[3] = {
            float2(-1.0, -1.0),
            float2( 3.0, -1.0),
            float2(-1.0,  3.0)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        float2 ndc = pos[vid];
        out.uv = float2((ndc.x + 1.0) * 0.5, (1.0 - ndc.y) * 0.5);
        return out;
    }

    /// Acoustic aurora-silk ribbon shader for the unified dictation composer.
    /// Scene-first light transport: a single luminous primary wave crest emits light
    /// softly downward into the lower pool while keeping the upper ~45% transcript zone quiet.
    fragment float4 voiceWaveformFragment(
        VertexOut in [[stage_in]],
        constant VoiceWaveformUniforms &u [[buffer(0)]]
    ) {
        float2 uv = clamp(in.uv, 0.0, 1.0);
        float2 pts = max(u.pointsSize, float2(1.0, 1.0));
        float2 fragCoord = uv * max(u.resolution, float2(1.0, 1.0));

        // Vertical coordinate in points measured upward from the bottom edge of the card.
        // Anchoring in points keeps the luminous ribbon cleanly inside the lower acoustic band
        // even when AX3 dynamic type expands the transcript area above it.
        float yFromBottom = (1.0 - uv.y) * pts.y;

        // Smooth edge taper so the silk filament emerges organically instead of clipping at the border.
        float hEnv = smoothstep(0.0, 0.16, uv.x) * smoothstep(1.0, 0.84, uv.x);
        float dxFocus = (uv.x - 0.42) / 0.40;
        float centerFocus = exp(-(dxFocus * dxFocus));

        float clampedEnergy = clamp(u.energy, 0.0, 1.0);
        float clampedActive = clamp(u.active, 0.0, 1.0);
        float ampPt = mix(2.6, 13.5, clampedEnergy) * mix(0.32, 1.0, clampedActive);

        // Baseline aligned with the lower acoustic band (~27pt above bottom edge).
        float yBasePt = 27.0;

        float x = uv.x * 6.2831853;
        float t = u.time;

        // Coupled traveling acoustic modes (primary focal crest + two harmonic echoes).
        float w1 =
            0.56 * sin(x * 1.15 - t * 2.15)
            + 0.30 * sin(x * 2.25 + t * 2.95 + 0.7)
            + 0.14 * sin(x * 3.70 - t * 4.30 + 1.9);
        float y1Pt = yBasePt + w1 * ampPt * hEnv;

        float w2 =
            0.58 * sin(x * 0.92 - t * 1.55 + 1.25)
            + 0.32 * sin(x * 1.85 + t * 2.10 + 2.4)
            + 0.10 * sin(x * 3.10 - t * 3.15);
        float y2Pt = (yBasePt - 5.2) + w2 * (ampPt * 0.78) * hEnv;

        float w3 =
            0.65 * sin(x * 0.65 + t * 0.92 - 0.8)
            + 0.35 * sin(x * 1.40 - t * 1.30 + 0.4);
        float y3Pt = (yBasePt - 9.0) + w3 * (ampPt * 0.52) * hEnv;

        // Signed vertical distances in points (positive = below the crest, toward card floor).
        float d1 = y1Pt - yFromBottom;
        float d2 = y2Pt - yFromBottom;
        float d3 = y3Pt - yFromBottom;

        // 1. Focal luminous filament along the primary crest (single dominant light source).
        float coreWidthPt = mix(1.35, 2.05, clampedEnergy);
        float q1 = d1 / coreWidthPt;
        float filament = 1.0 / (1.0 + q1 * q1);
        filament *= (0.06 + 0.94 * hEnv);

        float crestGlint = 0.74 + 0.26 * sin(x * 1.5 - t * 1.8 + 0.6);
        float primaryCore = filament * crestGlint * mix(0.32, 1.0, clampedActive);

        // 2. Asymmetric light transport cast by the primary crest:
        //    steep upward decay protects quiet transcript readability; soft pool casts downward.
        float upwardHalo = exp(-abs(d1) / 7.5) * step(d1, 0.0);
        float downwardPool = exp(-max(d1, 0.0) / 22.0) * step(0.0, d1);
        float lightWash = (upwardHalo * 0.24 + downwardPool * 0.76) * (0.10 + 0.90 * hEnv);

        // 3. Translucent silk ribbon volume enclosed between y1 and y2.
        float ribbonTopPt = max(y1Pt, y2Pt);
        float ribbonBottomPt = min(y1Pt, y2Pt);
        float inRibbon = smoothstep(ribbonBottomPt - 2.5, ribbonBottomPt + 1.5, yFromBottom)
            * (1.0 - smoothstep(ribbonTopPt - 1.5, ribbonTopPt + 2.5, yFromBottom))
            * (0.10 + 0.90 * hEnv);
        float q2 = d2 / 2.0;
        float q3 = d3 / 3.4;
        float secondaryLine = (1.0 / (1.0 + q2 * q2)) * 0.44 * hEnv;
        float echoLine = (1.0 / (1.0 + q3 * q3)) * 0.22 * hEnv;

        // Soft bottom floor bounce illuminated by the crest.
        float floorBounce = (1.0 - smoothstep(0.0, 36.0, yFromBottom))
            * (0.18 + 0.82 * centerFocus)
            * (0.22 + 0.78 * clampedEnergy)
            * (0.15 + 0.85 * hEnv);

        float3 ground = u.ground.rgb;
        float3 primary = u.primary.rgb;
        float3 secondary = u.secondary.rgb;
        float3 warm = u.warmAccent.rgb;

        float warmWeight = smoothstep(0.42, 0.96, clampedEnergy) * centerFocus * 0.34;
        float3 crestColor = mix(primary, warm, warmWeight);
        float3 bodyColor = mix(secondary, primary, 0.42 + 0.28 * centerFocus);

        float intensity = mix(0.30, 1.0, clampedActive) * (0.64 + 0.36 * clampedEnergy);

        // Subtle gradient-locked dither eliminates 8-bit banding in the soft downward pool.
        float dither = (hash12(fragCoord + fract(t) * 17.0) - 0.5) * 0.010;
        float washMask = clamp(lightWash * 0.52 + inRibbon * 0.34 + floorBounce * 0.22, 0.0, 1.0);

        float3 col;
        if (u.isLight > 0.5) {
            float3 tintedGround = mix(ground, bodyColor, clamp(washMask * 0.26 * intensity, 0.0, 0.34));
            tintedGround = mix(tintedGround, secondary, clamp((secondaryLine + echoLine) * 0.32 * intensity, 0.0, 0.38));
            tintedGround = mix(tintedGround, crestColor, clamp(primaryCore * 0.78, 0.0, 0.84));
            col = tintedGround + dither * washMask;
        } else {
            // Subtle upper quiet-zone shade anchored in points above the acoustic band.
            float quietShade = mix(1.0, 0.93, smoothstep(32.0, 66.0, yFromBottom));
            float3 base = ground * quietShade;

            float3 ambient = bodyColor * (lightWash * 0.36 + inRibbon * 0.24 + floorBounce * 0.14) * intensity;
            float3 harmonics = secondary * (secondaryLine * 0.42 + echoLine * 0.26) * intensity;
            float3 focal = mix(crestColor, float3(1.0, 1.0, 1.0), 0.36 * primaryCore) * primaryCore * (0.76 + 0.24 * clampedEnergy);

            col = base + ambient + harmonics + focal + dither * washMask;
        }

        return float4(clamp(col, 0.0, 1.0), 1.0);
    }
    """
}

private struct VoiceWaveformUniforms {
    var resolution: SIMD2<Float>
    var pointsSize: SIMD2<Float>
    var time: Float
    var energy: Float
    var active: Float
    var isLight: Float
    var primary: SIMD4<Float>
    var secondary: SIMD4<Float>
    var warmAccent: SIMD4<Float>
    var ground: SIMD4<Float>
}

struct VoiceWaveformShaderParameters: Equatable {
    let targetEnergy: Float
    let activeFactor: Float
    let isAnimating: Bool
    let isLight: Bool
    let primary: SIMD4<Float>
    let secondary: SIMD4<Float>
    let warmAccent: SIMD4<Float>
    let ground: SIMD4<Float>

    static func make(theme: ResolvedTheme, level: Float, state: DictationState, reduceMotion: Bool) -> Self {
        let isListening = state == .listening
        let isAnimating: Bool = {
            guard !reduceMotion else { return false }
            switch state {
            case .listening, .preparing, .finalizing:
                return true
            case .idle, .error:
                return false
            }
        }()

        let activeFactor: Float = switch state {
        case .listening: 1.0
        case .preparing, .finalizing: 0.40
        case .error: 0.18
        case .idle: 0.0
        }

        let clamped = min(max(Double(level), 0), 1)
        let targetEnergy = Float(isListening ? pow(clamped, 0.62) : 0.14)

        let groundOKLCH = theme.isLight
            ? theme.rawCanvas.mixedOKLCH(with: .white, selfWeight: 0.46)
            : theme.rawCanvas.liftedOKLCH(deltaL: 0.084)

        return Self(
            targetEnergy: targetEnergy,
            activeFactor: activeFactor,
            isAnimating: isAnimating,
            isLight: theme.isLight,
            primary: simdColor(theme.rawPrimary),
            secondary: simdColor(theme.rawAI),
            warmAccent: simdColor(theme.rawMeta),
            ground: simdColor(groundOKLCH)
        )
    }

    private static func simdColor(_ c: OKLCHColor) -> SIMD4<Float> {
        SIMD4<Float>(Float(c.r), Float(c.g), Float(c.b), 1.0)
    }
}

@MainActor
final class VoiceWaveformMetalRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?

    private var params: VoiceWaveformShaderParameters
    private var smoothedEnergy: Float
    private var phaseTime: Float = 1.35
    private var lastFrameTimestamp: CFTimeInterval?

    init(params: VoiceWaveformShaderParameters) {
        self.params = params
        self.smoothedEnergy = max(0.14, params.targetEnergy)

        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()

        if let dev,
           let library = try? dev.makeLibrary(source: VoiceWaveformMetalSource.shaderSource, options: nil),
           let vertexFn = library.makeFunction(name: VoiceWaveformMetalSource.vertexFunctionName),
           let fragmentFn = library.makeFunction(name: VoiceWaveformMetalSource.fragmentFunctionName)
        {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipelineState = try? dev.makeRenderPipelineState(descriptor: desc)
        } else {
            self.pipelineState = nil
        }

        super.init()
    }

    var isReady: Bool { device != nil && commandQueue != nil && pipelineState != nil }

    func configure(view: MTKView) {
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 60
        view.delegate = self
        applyClearColor(to: view)
        syncAnimationState(on: view)
    }

    func update(params: VoiceWaveformShaderParameters, on view: MTKView) {
        let wasAnimating = self.params.isAnimating
        let changed = self.params != params
        self.params = params
        if !params.isAnimating {
            smoothedEnergy = params.targetEnergy
        }
        applyClearColor(to: view)
        if wasAnimating != params.isAnimating {
            lastFrameTimestamp = nil
            syncAnimationState(on: view)
        }
        if changed && !params.isAnimating {
            requestSingleFrame(on: view)
        }
    }

    private func applyClearColor(to view: MTKView) {
        view.clearColor = MTLClearColor(
            red: Double(params.ground.x),
            green: Double(params.ground.y),
            blue: Double(params.ground.z),
            alpha: 1.0
        )
    }

    private func syncAnimationState(on view: MTKView) {
        view.isPaused = !params.isAnimating
        view.enableSetNeedsDisplay = !params.isAnimating
        if !params.isAnimating {
            requestSingleFrame(on: view)
        }
    }

    private func requestSingleFrame(on view: MTKView) {
        #if os(iOS)
        view.setNeedsDisplay()
        #elseif os(macOS)
        view.needsDisplay = true
        #endif
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if !params.isAnimating {
            requestSingleFrame(on: view)
        }
    }

    func draw(in view: MTKView) {
        guard let pipelineState,
              let commandQueue,
              let passDescriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
        else {
            return
        }

        if params.isAnimating {
            let now = CACurrentMediaTime()
            let dt: Float
            if let prev = lastFrameTimestamp {
                dt = Float(min(max(now - prev, 1.0 / 120.0), 0.1))
            } else {
                dt = 1.0 / 60.0
            }
            lastFrameTimestamp = now
            phaseTime = (phaseTime + dt).truncatingRemainder(dividingBy: 3600)

            // Asymmetric attack/release envelope: responsive syllables, velvety decay.
            let rate: Float = params.targetEnergy > smoothedEnergy ? 18.0 : 5.5
            let blend = 1.0 - exp(-rate * dt)
            smoothedEnergy += (params.targetEnergy - smoothedEnergy) * blend
        } else {
            smoothedEnergy = params.targetEnergy
        }

        let drawableSize = view.drawableSize
        let boundsSize = view.bounds.size
        var uniforms = VoiceWaveformUniforms(
            resolution: SIMD2<Float>(Float(max(drawableSize.width, 1)), Float(max(drawableSize.height, 1))),
            pointsSize: SIMD2<Float>(Float(max(boundsSize.width, 1)), Float(max(boundsSize.height, 1))),
            time: phaseTime,
            energy: max(smoothedEnergy, params.targetEnergy * 0.45),
            active: params.activeFactor,
            isLight: params.isLight ? 1.0 : 0.0,
            primary: params.primary,
            secondary: params.secondary,
            warmAccent: params.warmAccent,
            ground: params.ground
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VoiceWaveformUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

#if os(iOS)
struct VoiceWaveformMetalView: UIViewRepresentable {
    let params: VoiceWaveformShaderParameters

    func makeCoordinator() -> VoiceWaveformMetalRenderer {
        VoiceWaveformMetalRenderer(params: params)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.isOpaque = true
        view.isUserInteractionEnabled = false
        context.coordinator.configure(view: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.update(params: params, on: uiView)
    }
}
#elseif os(macOS)
struct VoiceWaveformMetalView: NSViewRepresentable {
    let params: VoiceWaveformShaderParameters

    func makeCoordinator() -> VoiceWaveformMetalRenderer {
        VoiceWaveformMetalRenderer(params: params)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        context.coordinator.configure(view: view)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.update(params: params, on: nsView)
    }
}
#endif
