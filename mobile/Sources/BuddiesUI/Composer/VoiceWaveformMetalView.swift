import BuddiesVoice
import Metal
import MetalKit
import QuartzCore
import SwiftUI

/// Embedded Metal shader source compiled directly by the device GPU (`MTLDevice.makeLibrary(source:)`),
/// requiring no offline Xcode Metal Toolchain component while running 4 colorful audio-reactive MSL
/// shader presets at 60fps across iOS Simulator, iPhone, and macOS.
///
/// Phase velocity is voice-locked (`speechDrive`) so silence settles into a calm, virtually still
/// luminous contour instead of drifting or jittering randomly.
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
        float4 bandsA;      // (low, mid, high, flux)
        float4 bandsB;      // (band0, band1, band2, band3)
        float4 bandsC;      // (band4, band5, band6, band7)
        float4 neural;      // (commitPulse, confidence, styleIndex, 0)
        float4 primary;     // violet / primary accent
        float4 secondary;   // cyan / ai accent
        float4 metaColor;   // magenta / meta accent
        float4 successColor;// emerald / success accent
        float4 warmColor;   // amber / warm accent
        float4 ground;      // elevated composer surface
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

    /// Hue-preserving filmic highlight shoulder so vivid chromatic layers stay saturated
    /// instead of clipping to flat white.
    inline float3 filmicComposite(float3 base, float3 light, float isLight) {
        if (isLight > 0.5) {
            float lum = dot(light, float3(0.2126, 0.7152, 0.0722));
            float mapped = lum / (1.0 + 1.15 * lum);
            float scale = lum > 1e-5 ? mapped / lum : 1.0;
            float3 pigment = light * scale;
            float alpha = clamp(mapped * 0.88, 0.0, 0.82);
            return clamp(mix(base, pigment, alpha), 0.0, 1.0);
        }
        float lum = dot(light, float3(0.2126, 0.7152, 0.0722));
        float mapped = lum / (1.0 + 0.85 * lum);
        float scale = lum > 1e-5 ? mapped / lum : 1.0;
        float3 compressed = light * scale;
        float hot = clamp((lum - 1.35) * 0.28, 0.0, 0.40);
        float3 colored = mix(compressed, float3(1.0), hot);
        return clamp(base + colored * (1.0 - base * 0.55), 0.0, 1.0);
    }

    inline float3 sampleSpectrum5(float s, float3 c0, float3 c1, float3 c2, float3 c3, float3 c4) {
        float x = clamp(s, 0.0, 1.0);
        if (x < 0.25) return mix(c0, c1, x / 0.25);
        if (x < 0.50) return mix(c1, c2, (x - 0.25) / 0.25);
        if (x < 0.75) return mix(c2, c3, (x - 0.50) / 0.25);
        return mix(c3, c4, (x - 0.75) / 0.25);
    }

    vertex VertexOut voiceWaveformVertex(uint vid [[vertex_id]]) {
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

    fragment float4 voiceWaveformFragment(
        VertexOut in [[stage_in]],
        constant VoiceWaveformUniforms &u [[buffer(0)]]
    ) {
        float2 uv = clamp(in.uv, 0.0, 1.0);
        float2 pts = max(u.pointsSize, float2(1.0, 1.0));
        float2 fragCoord = uv * max(u.resolution, float2(1.0, 1.0));

        // Anchored in points from the bottom edge so AX3 tall cards keep the upper text completely clear.
        float yFromBottom = (1.0 - uv.y) * pts.y;
        float hEnv = smoothstep(0.0, 0.15, uv.x) * smoothstep(1.0, 0.85, uv.x);
        float xRad = uv.x * 6.2831853;

        float t = u.time;
        float e = clamp(u.energy, 0.0, 1.0);
        float active = clamp(u.active, 0.0, 1.0);
        float lo = clamp(u.bandsA.x, 0.0, 1.0);
        float mi = clamp(u.bandsA.y, 0.0, 1.0);
        float hi = clamp(u.bandsA.z, 0.0, 1.0);
        float fl = clamp(u.bandsA.w, 0.0, 1.0);
        float cm = clamp(u.neural.x, 0.0, 1.0);
        float conf = clamp(u.neural.y, 0.35, 1.0);
        int style = int(u.neural.z + 0.5);

        float3 ground = u.ground.rgb;
        float3 cViolet = u.primary.rgb;
        float3 cCyan = u.secondary.rgb;
        float3 cMagenta = u.metaColor.rgb;
        float3 cEmerald = u.successColor.rgb;
        float3 cAmber = u.warmColor.rgb;

        // Calm quiet shade in upper transcript reading zone (dark mode).
        float quietShade = u.isLight > 0.5 ? 1.0 : mix(1.0, 0.92, smoothstep(34.0, 74.0, yFromBottom));
        float3 base = ground * quietShade;
        float3 light = float3(0.0);

        if (style == 0) {
            // =================================================================
            // 0 · CHROMATIC SILK (Interwoven Multi-Band Prismatic Ribbons)
            // =================================================================
            float yBase = 26.5;
            float ampMid = (0.9 + 15.5 * mi + 4.0 * fl) * hEnv * active;
            float ampLow = (0.7 + 13.0 * lo) * hEnv * active;
            float ampHi  = (0.6 + 11.5 * hi + 4.5 * fl) * hEnv * active;

            float wMid = 0.55 * sin(xRad * 1.15 - t * 2.1)
                + 0.30 * sin(xRad * 2.25 + t * 2.8 + 0.6)
                + 0.15 * sin(xRad * 3.70 - t * 4.1);
            float yMid = yBase + wMid * ampMid;

            float wLow = 0.62 * sin(xRad * 0.85 - t * 1.45 + 1.5)
                + 0.38 * sin(xRad * 1.70 + t * 1.90 + 2.3);
            float yLow = (yBase - 6.0 * (0.25 + 0.75 * lo)) + wLow * ampLow;

            float wHi = 0.50 * sin(xRad * 1.55 + t * 2.9 - 0.9)
                + 0.35 * sin(xRad * 2.95 - t * 4.1 + 1.2)
                + 0.15 * sin(xRad * 4.40 + t * 5.2);
            float yHi = (yBase + 5.0 * (0.20 + 0.80 * hi)) + wHi * ampHi;

            float dMid = yMid - yFromBottom;
            float dLow = yLow - yFromBottom;
            float dHi  = yHi - yFromBottom;

            float qMid = dMid / (1.25 + 0.65 * mi);
            float qLow = dLow / (1.60 + 0.70 * lo);
            float qHi  = dHi  / (1.05 + 0.55 * hi);

            float fMid = (1.0 / (1.0 + qMid * qMid)) * (0.05 + 0.95 * hEnv);
            float fLow = (1.0 / (1.0 + qLow * qLow)) * (0.05 + 0.95 * hEnv) * (0.24 + 0.76 * lo);
            float fHi  = (1.0 / (1.0 + qHi * qHi)) * (0.04 + 0.96 * hEnv) * (0.16 + 0.84 * hi);

            float downMid = (dMid >= 0.0 ? exp(-dMid / 20.0) : exp(dMid / 5.8)) * hEnv;
            float downLow = (dLow >= 0.0 ? exp(-dLow / 24.0) : exp(dLow / 6.5)) * hEnv;

            float rTop = max(yMid, yLow);
            float rBot = min(yMid, yLow);
            float veil = smoothstep(rBot - 2.0, rBot + 1.2, yFromBottom)
                * (1.0 - smoothstep(rTop - 1.2, rTop + 2.0, yFromBottom)) * hEnv;

            float3 colLow = mix(cEmerald, cCyan, uv.x);
            float3 colMid = mix(cViolet, cMagenta, uv.x);
            float3 colHi  = mix(cMagenta, cAmber, uv.x);

            float pulseX = (1.0 - cm) * 1.15;
            float dp = (uv.x - pulseX) / 0.14;
            float pulseBand = exp(-(dp * dp)) * cm * fMid;

            float vis = mix(0.28, 1.0, active);
            light += colLow * (downLow * (0.12 + 0.30 * lo) + veil * (0.08 + 0.24 * e)) * vis;
            light += colMid * (downMid * (0.16 + 0.36 * mi)) * vis;
            light += colLow * (fLow * (0.34 + 0.56 * lo)) * vis;
            light += colMid * (fMid * (0.48 + 0.95 * max(mi, e * 0.6))) * vis;
            light += colHi  * (fHi  * (0.28 + 0.85 * hi)) * vis;
            light += mix(cAmber, cCyan, 0.4) * (pulseBand * 0.95);
        } else if (style == 1) {
            // =================================================================
            // 1 · RESONANT PRISM (8-Band Continuous Spectral Borealis Curtain)
            // =================================================================
            float bands[8] = {
                u.bandsB.x, u.bandsB.y, u.bandsB.z, u.bandsB.w,
                u.bandsC.x, u.bandsC.y, u.bandsC.z, u.bandsC.w
            };
            float wSum = 1e-5;
            float bField = 0.0;
            for (int b = 0; b < 8; ++b) {
                float bx = 0.06 + (float(b) / 7.0) * 0.88;
                float dx = (uv.x - bx) / 0.105;
                float w = exp(-0.5 * dx * dx);
                bField += w * clamp(bands[b], 0.0, 1.0);
                wSum += w;
            }
            bField /= wSum;
            float specLift = (0.24 * e + 0.76 * bField) * active;

            float slant = xRad + (yFromBottom / 90.0) * 1.4;
            float d1 = 0.5 + 0.5 * sin(slant * 2.1 - t * 1.7 + 0.85 * sin(xRad * 1.1 + t * 0.9) * (0.4 + 0.9 * fl));
            float d2 = 0.5 + 0.5 * sin(slant * 3.7 + t * 2.3 - 0.65 * cos(xRad * 1.7 - t * 1.3));
            float fold = 0.44 + 0.34 * (d1 * d1) + 0.28 * (d2 * d2);

            float baseWave = 11.0 + 9.0 * specLift + 4.5 * sin(xRad * 1.3 - t * 1.5 + bField * 2.0) * hEnv * active;
            float dyUp = max(yFromBottom - baseWave, 0.0);
            float dyDn = max(baseWave - yFromBottom, 0.0);

            float reachH = (9.0 + 34.0 * specLift + 9.0 * fl) * (0.35 + 0.65 * hEnv);
            float curtainBody = exp(-dyUp / max(reachH, 7.0)) * exp(-dyDn / 12.0);
            float qHem = (yFromBottom - baseWave) / (2.6 / max(conf, 0.5));
            float hem = (1.0 / (1.0 + qHem * qHem)) * (0.24 + 0.82 * specLift) * hEnv;
            float upperGuard = 1.0 - smoothstep(42.0, 72.0, yFromBottom);

            float sx = clamp(uv.x + 0.05 * sin(t * 0.65 + yFromBottom * 0.04) + 0.05 * cm, 0.0, 1.0);
            float3 specCol = sampleSpectrum5(sx, cAmber, cMagenta, cViolet, cCyan, cEmerald);
            float topTint = smoothstep(18.0, 56.0, yFromBottom);
            float3 curtainCol = mix(specCol, cViolet, 0.26 * topTint);

            float vis = mix(0.28, 1.0, active);
            light += curtainCol * (curtainBody * upperGuard * fold * hEnv * (0.30 + 0.90 * specLift)) * vis;
            light += mix(specCol, float3(1.0), 0.14) * (hem * (0.42 + 0.72 * e + 0.35 * cm)) * vis;
        } else if (style == 2) {
            // =================================================================
            // 2 · LIQUID VELVET (Domain-Warped Iridescent Fluid Aurora)
            // =================================================================
            float uu = uv.x * 3.2;
            float vv = yFromBottom / 36.0;

            float wx = 0.34 * sin(vv * 2.1 - t * 1.35 + uu * 0.8)
                + 0.22 * cos(uu * 1.9 + t * 1.95) * (0.25 + 0.95 * mi);
            float wy = 0.24 * cos(uu * 1.5 - t * 1.60) * (0.25 + 0.95 * lo)
                + 0.15 * sin(uu * 3.1 + t * 2.65) * (0.20 + 0.95 * hi);

            float wu = uu + wx * active;
            float wv = vv + wy * active;

            float fa = sin(wu * 1.35 - t * 1.45 + sin(wv * 1.8 + t * 1.0) * 1.15);
            float fb = cos(wu * 1.85 + t * 1.25 - wv * 1.45 + 0.6 * sin(wu * 0.9 - t * 0.75));
            float field = 0.58 * fa + 0.42 * fb;

            float dr = (field - 0.15) / (0.28 + 0.10 * e);
            float ridge = exp(-(dr * dr));
            float dc = (field - 0.68) / 0.22;
            float crest = exp(-(dc * dc)) * (0.28 + 0.82 * (0.5 * mi + 0.5 * fl));

            float surfTop = 30.0 + 22.0 * e + 7.5 * sin(xRad * 1.1 - t * 1.3 + wx) * hEnv * active;
            float fluidMask = (1.0 - smoothstep(surfTop - 16.0, surfTop + 14.0, yFromBottom)) * (0.08 + 0.92 * hEnv);
            float dm = (yFromBottom - (surfTop - 8.0)) / 4.6;
            float meniscus = exp(-(dm * dm)) * (0.22 + 0.78 * e) * hEnv;

            float hueT = clamp(0.5 + 0.5 * sin(field * 1.6 + uv.x * 2.2 - t * 0.4 + cm * 1.2), 0.0, 1.0);
            float3 liquidCol = sampleSpectrum5(hueT, cViolet, cMagenta, cCyan, cEmerald, cAmber);
            float3 crestCol = mix(cMagenta, cAmber, uv.x);

            float vis = mix(0.28, 1.0, active);
            light += liquidCol * (fluidMask * (0.18 + 0.56 * ridge) * (0.30 + 0.82 * e)) * vis;
            light += crestCol * (fluidMask * crest * 0.72) * vis;
            light += mix(liquidCol, cCyan, 0.35) * (meniscus * (0.38 + 0.55 * fl + 0.35 * cm)) * vis;
        } else {
            // =================================================================
            // 3 · HARMONIC EMBERS (Twin Chromatic Filaments + Bokeh Sparks)
            // =================================================================
            float yBase = 26.0;
            float ampW = (0.8 + 15.0 * (0.55 * lo + 0.45 * mi)) * hEnv * active;
            float ampC = (0.8 + 14.0 * (0.45 * mi + 0.55 * hi)) * hEnv * active;

            float wWarm = 0.60 * sin(xRad * 1.25 - t * 2.4)
                + 0.28 * sin(xRad * 2.50 + t * 3.4 + 0.5)
                + 0.12 * sin(xRad * 3.90 - t * 4.6);
            float wCool = 0.60 * sin(xRad * 1.25 + t * 2.1 + 2.4)
                + 0.28 * sin(xRad * 2.60 - t * 3.1 + 1.4)
                + 0.12 * sin(xRad * 4.10 + t * 4.4);

            float yWarm = yBase + wWarm * ampW;
            float yCool = yBase + wCool * ampC;

            float dWarm = yWarm - yFromBottom;
            float dCool = yCool - yFromBottom;

            float qW = dWarm / (1.15 + 0.50 * mi);
            float qC = dCool / (1.10 + 0.50 * hi);
            float fWarm = (1.0 / (1.0 + qW * qW)) * (0.05 + 0.95 * hEnv);
            float fCool = (1.0 / (1.0 + qC * qC)) * (0.05 + 0.95 * hEnv);
            float crossing = fWarm * fCool * 1.85;

            float poolW = (dWarm >= 0.0 ? exp(-dWarm / 18.0) : exp(dWarm / 5.5)) * hEnv;
            float poolC = (dCool >= 0.0 ? exp(-dCool / 18.0) : exp(dCool / 5.5)) * hEnv;

            float3 warmGrad = mix(cAmber, cMagenta, uv.x);
            float3 coolGrad = mix(cCyan, cEmerald, uv.x);

            float vis = mix(0.28, 1.0, active);
            light += warmGrad * (poolW * (0.10 + 0.30 * lo)) * vis;
            light += coolGrad * (poolC * (0.10 + 0.28 * hi)) * vis;
            light += warmGrad * (fWarm * (0.42 + 0.95 * max(mi, e * 0.5))) * vis;
            light += coolGrad * (fCool * (0.40 + 0.92 * max(hi, e * 0.5))) * vis;
            light += mix(cMagenta, cViolet, 0.45) * (crossing * (0.35 + 0.65 * e)) * vis;

            // Sparse bioluminescent bokeh embers — only emerge when voice energy/flux is active!
            float emberDrive = max(e, max(fl, cm));
            if (emberDrive > 0.05 && active > 0.35) {
                for (int k = 0; k < 16; ++k) {
                    float fk = float(k);
                    float seed = fk * 1.6180339;
                    float period = 1.5 + 0.85 * fract(fk * 0.37);
                    float cycle = floor((t + seed * 2.3) / period);
                    float phase = fract((t + seed * 2.3) / period);
                    float ex = 0.12 + 0.76 * fract(fk * 0.293 + cycle * 0.417);
                    float exDrift = ex + 0.02 * sin(t * 1.4 + seed * 6.0);
                    float ey = 21.0 + phase * (22.0 + 16.0 * e) + 2.8 * sin(t * 2.0 + seed * 5.0);

                    float env = sin(phase * 3.14159265);
                    float alpha = env * emberDrive * 0.78;
                    float dxPt = (uv.x - exDrift) * pts.x;
                    float dyPt = yFromBottom - ey;
                    float rad = 1.9 + 2.1 * (1.0 - phase) + ((k % 4 == 0) ? 1.1 : 0.0);
                    float dist2 = (dxPt * dxPt + dyPt * dyPt) / (rad * rad);
                    float bokeh = exp(-dist2 * 1.75) * alpha;

                    float3 ec = (k % 4 == 0) ? cAmber : ((k % 4 == 1) ? cCyan : ((k % 4 == 2) ? cMagenta : cEmerald));
                    light += ec * bokeh;
                }
            }
        }

        // Subtle gradient-locked dither eliminates 8-bit banding in soft light pools.
        float dither = (hash12(fragCoord + fract(t) * 17.0) - 0.5) * 0.009;
        float3 col = filmicComposite(base, light, u.isLight) + dither;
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
    var bandsA: SIMD4<Float>
    var bandsB: SIMD4<Float>
    var bandsC: SIMD4<Float>
    var neural: SIMD4<Float>
    var primary: SIMD4<Float>
    var secondary: SIMD4<Float>
    var metaColor: SIMD4<Float>
    var successColor: SIMD4<Float>
    var warmColor: SIMD4<Float>
    var ground: SIMD4<Float>
}

struct VoiceWaveformShaderParameters: Equatable {
    let features: VoiceAudioFeatures
    let style: VoiceWaveformStyle
    let commitPulseCount: UInt64
    let confidence: Float
    let activeFactor: Float
    let isListening: Bool
    let isAnimating: Bool
    let isLight: Bool
    let primary: SIMD4<Float>
    let secondary: SIMD4<Float>
    let metaColor: SIMD4<Float>
    let successColor: SIMD4<Float>
    let warmColor: SIMD4<Float>
    let ground: SIMD4<Float>

    static func make(
        theme: ResolvedTheme,
        features: VoiceAudioFeatures,
        style: VoiceWaveformStyle,
        state: DictationState,
        commitPulseCount: UInt64,
        confidence: Float,
        reduceMotion: Bool
    ) -> Self {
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
        case .preparing, .finalizing: 0.36
        case .error: 0.16
        case .idle: 0.0
        }

        let groundOKLCH = theme.isLight
            ? theme.rawCanvas.mixedOKLCH(with: .white, selfWeight: 0.46)
            : theme.rawCanvas.liftedOKLCH(deltaL: 0.084)
        let successOKLCH = OKLCHColor(hexString: theme.palette.success) ?? OKLCHColor(hex: 0x50FA7B)
        let warmOKLCH = OKLCHColor(hexString: theme.palette.queue) ?? OKLCHColor(hex: 0xFFB86C)

        return Self(
            features: isListening ? features : .silent,
            style: style,
            commitPulseCount: commitPulseCount,
            confidence: max(0.35, min(1.0, confidence)),
            activeFactor: activeFactor,
            isListening: isListening,
            isAnimating: isAnimating,
            isLight: theme.isLight,
            primary: simdColor(theme.rawPrimary),
            secondary: simdColor(theme.rawAI),
            metaColor: simdColor(theme.rawMeta),
            successColor: simdColor(successOKLCH),
            warmColor: simdColor(warmOKLCH),
            ground: simdColor(groundOKLCH)
        )
    }

    private static func simdColor(_ c: OKLCHColor) -> SIMD4<Float> {
        SIMD4<Float>(Float(c.r), Float(c.g), Float(c.b), 1.0)
    }
}

private struct VoiceWaveformMetalResources {
    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let pipelineState: MTLRenderPipelineState?

    @MainActor
    static let shared: VoiceWaveformMetalResources = {
        let dev = MTLCreateSystemDefaultDevice()
        let queue = dev?.makeCommandQueue()
        let pipeline: MTLRenderPipelineState?
        if let dev,
           let library = try? dev.makeLibrary(source: VoiceWaveformMetalSource.shaderSource, options: nil),
           let vertexFn = library.makeFunction(name: VoiceWaveformMetalSource.vertexFunctionName),
           let fragmentFn = library.makeFunction(name: VoiceWaveformMetalSource.fragmentFunctionName)
        {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try? dev.makeRenderPipelineState(descriptor: desc)
        } else {
            pipeline = nil
        }
        return VoiceWaveformMetalResources(device: dev, commandQueue: queue, pipelineState: pipeline)
    }()
}

@MainActor
final class VoiceWaveformMetalRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let pipelineState: MTLRenderPipelineState?

    private var params: VoiceWaveformShaderParameters
    private var smoothedRMS: Float = 0
    private var smoothedLow: Float = 0
    private var smoothedMid: Float = 0
    private var smoothedHigh: Float = 0
    private var smoothedFlux: Float = 0
    private var smoothedBands: [Float] = [0, 0, 0, 0, 0, 0, 0, 0]
    private var commitPulse: Float = 0
    private var lastCommitCount: UInt64
    private var phaseTime: Float = 1.35
    private var lastFrameTimestamp: CFTimeInterval?

    init(params: VoiceWaveformShaderParameters) {
        self.params = params
        self.lastCommitCount = params.commitPulseCount
        self.smoothedRMS = params.features.rms
        self.smoothedLow = params.features.low
        self.smoothedMid = params.features.mid
        self.smoothedHigh = params.features.high
        self.smoothedFlux = params.features.flux
        self.smoothedBands = params.features.bands

        // Compile the MSL library and render pipeline once per process instead of hitching
        // the main thread for 50–150 ms on every mic tap.
        let shared = VoiceWaveformMetalResources.shared
        self.device = shared.device
        self.commandQueue = shared.commandQueue
        self.pipelineState = shared.pipelineState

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
        if params.commitPulseCount != lastCommitCount {
            lastCommitCount = params.commitPulseCount
            if params.isListening && params.isAnimating {
                commitPulse = 1.0
            }
        }
        self.params = params
        if !params.isAnimating || !params.isListening {
            commitPulse = 0
        }
        if !params.isAnimating {
            smoothedRMS = params.features.rms
            smoothedLow = params.features.low
            smoothedMid = params.features.mid
            smoothedHigh = params.features.high
            smoothedFlux = params.features.flux
            smoothedBands = params.features.bands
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

    private static func smoothStep(current: Float, target: Float, dt: Float, attack: Float, release: Float) -> Float {
        let rate = target > current ? attack : release
        let blend = 1.0 - exp(-rate * dt)
        let next = current + (target - current) * blend
        return next < 0.002 && target == 0 ? 0 : next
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

            let f = params.features
            smoothedRMS = Self.smoothStep(current: smoothedRMS, target: f.rms, dt: dt, attack: 22.0, release: 6.5)
            smoothedLow = Self.smoothStep(current: smoothedLow, target: f.low, dt: dt, attack: 18.0, release: 6.0)
            smoothedMid = Self.smoothStep(current: smoothedMid, target: f.mid, dt: dt, attack: 22.0, release: 6.8)
            smoothedHigh = Self.smoothStep(current: smoothedHigh, target: f.high, dt: dt, attack: 26.0, release: 8.5)
            smoothedFlux = Self.smoothStep(current: smoothedFlux, target: f.flux, dt: dt, attack: 30.0, release: 9.5)
            for i in 0..<8 {
                smoothedBands[i] = Self.smoothStep(
                    current: smoothedBands[i],
                    target: f.bands[i],
                    dt: dt,
                    attack: 22.0,
                    release: 6.8
                )
            }

            if commitPulse > 0.001 {
                commitPulse *= exp(-3.4 * dt)
            } else {
                commitPulse = 0
            }

            // Voice-locked phase advance: virtually still during silence (zero random drifting!),
            // gliding swiftly only when actual speech energy, onset flux, or model commit drives it.
            let speechDrive = max(smoothedRMS, max(smoothedFlux * 0.85, commitPulse * 0.65))
            let phaseSpeed: Float = params.isListening
                ? (0.04 + 2.75 * speechDrive)
                : 0.32
            phaseTime = (phaseTime + dt * phaseSpeed).truncatingRemainder(dividingBy: 3600)
        } else {
            smoothedRMS = params.features.rms
            smoothedLow = params.features.low
            smoothedMid = params.features.mid
            smoothedHigh = params.features.high
            smoothedFlux = params.features.flux
            smoothedBands = params.features.bands
            commitPulse = 0
        }

        let drawableSize = view.drawableSize
        let boundsSize = view.bounds.size
        var uniforms = VoiceWaveformUniforms(
            resolution: SIMD2<Float>(Float(max(drawableSize.width, 1)), Float(max(drawableSize.height, 1))),
            pointsSize: SIMD2<Float>(Float(max(boundsSize.width, 1)), Float(max(boundsSize.height, 1))),
            time: phaseTime,
            energy: smoothedRMS,
            active: params.activeFactor,
            isLight: params.isLight ? 1.0 : 0.0,
            bandsA: SIMD4<Float>(smoothedLow, smoothedMid, smoothedHigh, smoothedFlux),
            bandsB: SIMD4<Float>(smoothedBands[0], smoothedBands[1], smoothedBands[2], smoothedBands[3]),
            bandsC: SIMD4<Float>(smoothedBands[4], smoothedBands[5], smoothedBands[6], smoothedBands[7]),
            neural: SIMD4<Float>(commitPulse, params.confidence, Float(params.style.shaderIndex), 0),
            primary: params.primary,
            secondary: params.secondary,
            metaColor: params.metaColor,
            successColor: params.successColor,
            warmColor: params.warmColor,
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
