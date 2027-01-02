import BuddiesVoice
import Metal
import MetalKit
import QuartzCore
import SwiftUI

/// Embedded Metal shader source compiled directly by the device GPU (`MTLDevice.makeLibrary(source:)`),
/// requiring no offline Xcode Metal Toolchain component while running 4 colorful audio-reactive MSL
/// shader presets at 60fps across iOS Simulator, iPhone, and macOS.
///
/// Renders with premultiplied alpha transparency directly over the translucent glass dictation
/// vessel, with voice-locked phase velocity (`speechDrive`) and live Silero neural LSTM latent
/// modulation (`neuralLatent`) so silence settles serenely while speech illuminates the glass.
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
        float4 bandsA;       // (low, mid, high, flux)
        float4 bandsB;       // (band0, band1, band2, band3)
        float4 bandsC;       // (band4, band5, band6, band7)
        float4 neural;       // (commitPulse, confidence, styleIndex, 0)
        float4 neuralLatent; // (speechProb, latentWarmth, latentFlow, hasNeuralVAD)
        float4 primary;      // violet / primary accent
        float4 secondary;    // cyan / ai accent
        float4 metaColor;    // magenta / meta accent
        float4 successColor; // emerald / success accent
        float4 warmColor;    // amber / warm accent
        float4 ground;       // elevated composer surface (reference tint)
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

    /// Hue-preserving filmic premultiplied-alpha composite so vivid chromatic light floats
    /// luminously inside the translucent glass vessel without clipping to flat white or muddying
    /// the quiet glass zones behind the transcript.
    inline float4 filmicGlassComposite(float3 light, float isLight, float dither) {
        if (isLight > 0.5) {
            float lum = dot(light, float3(0.2126, 0.7152, 0.0722));
            if (lum <= 1e-4) {
                return float4(0.0);
            }
            float mapped = lum / (1.0 + 1.05 * lum);
            float scale = mapped / lum;
            float3 pigment = clamp(light * scale * 0.90, 0.0, 1.0);
            float alpha = clamp(mapped * 1.08 + dither * 0.35, 0.0, 0.88);
            return float4(pigment * alpha, alpha);
        }

        float lum = dot(light, float3(0.2126, 0.7152, 0.0722));
        if (lum <= 1e-4) {
            return float4(0.0);
        }
        float mapped = lum / (1.0 + 0.76 * lum);
        float scale = mapped / lum;
        float3 compressed = light * scale;
        float hot = clamp((lum - 1.45) * 0.26, 0.0, 0.36);
        float3 colored = clamp(mix(compressed, float3(1.0), hot) + dither * 0.5, 0.0, 1.0);
        float maxC = max(colored.r, max(colored.g, colored.b));
        // Premultiplied alpha invariant (rgb <= a): quiet regions stay crystal-clear glass (a = 0),
        // soft glow bleeds gently over the glass, and bright crests shine at full jewel saturation.
        float alpha = clamp(maxC * 1.04, 0.0, 0.98);
        return float4(min(colored, float3(alpha)), alpha);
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

        // Vertical showcase stage anchored cleanly above the bottom HUD and safely below the
        // upper transcript reading zone (even at AX3 tall card heights).
        float yFromBottom = (1.0 - uv.y) * pts.y;
        float stageCenter = clamp(pts.y * 0.43, 36.0, 68.0);
        float stageScale = clamp(pts.y / 148.0, 0.72, 1.18);
        float upperQuiet = pts.y > 118.0
            ? (1.0 - smoothstep(pts.y - 52.0, pts.y - 16.0, yFromBottom))
            : 1.0;

        // Generous horizontal span across the glass card with soft margin taper.
        float hEnv = smoothstep(0.0, 0.075, uv.x) * smoothstep(1.0, 0.925, uv.x);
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

        // Live Silero neural LSTM latent coordinates (subtle timbre warmth & prosody curl).
        float speechProb = clamp(u.neuralLatent.x, 0.0, 1.0);
        float nWarmth = clamp(u.neuralLatent.y, -1.0, 1.0) * u.neuralLatent.w;
        float nFlow = clamp(u.neuralLatent.z, -1.0, 1.0) * u.neuralLatent.w;
        float neuralPresence = mix(1.0, 0.72 + 0.28 * speechProb, u.neuralLatent.w);

        float3 cViolet = u.primary.rgb;
        float3 cCyan = u.secondary.rgb;
        float3 cMagenta = u.metaColor.rgb;
        float3 cEmerald = u.successColor.rgb;
        float3 cAmber = u.warmColor.rgb;

        float3 light = float3(0.0);

        if (style == 0) {
            // =================================================================
            // 0 · CHROMATIC SILK (Interwoven Multi-Band Prismatic Ribbons)
            // =================================================================
            float yBase = stageCenter;
            float ampMid = (1.6 + 24.5 * mi + 6.5 * fl) * stageScale * hEnv * active;
            float ampLow = (1.2 + 20.0 * lo) * stageScale * hEnv * active;
            float ampHi  = (1.0 + 18.0 * hi + 6.5 * fl) * stageScale * hEnv * active;

            float flowShift = nFlow * 0.55;
            float wMid = 0.55 * sin(xRad * 1.15 - t * 2.1 + flowShift)
                + 0.30 * sin(xRad * 2.25 + t * 2.8 + 0.6 - flowShift * 0.6)
                + 0.15 * sin(xRad * 3.70 - t * 4.1);
            float yMid = yBase + wMid * ampMid;

            float wLow = 0.62 * sin(xRad * 0.85 - t * 1.45 + 1.5 - flowShift * 0.5)
                + 0.38 * sin(xRad * 1.70 + t * 1.90 + 2.3);
            float yLow = (yBase - 9.5 * stageScale * (0.28 + 0.72 * lo)) + wLow * ampLow;

            float wHi = 0.50 * sin(xRad * 1.55 + t * 2.9 - 0.9 + flowShift * 0.8)
                + 0.35 * sin(xRad * 2.95 - t * 4.1 + 1.2)
                + 0.15 * sin(xRad * 4.40 + t * 5.2);
            float yHi = (yBase + 8.5 * stageScale * (0.24 + 0.76 * hi)) + wHi * ampHi;

            float dMid = yMid - yFromBottom;
            float dLow = yLow - yFromBottom;
            float dHi  = yHi - yFromBottom;

            float qMid = dMid / (1.45 + 0.75 * mi);
            float qLow = dLow / (1.95 + 0.85 * lo);
            float qHi  = dHi  / (1.20 + 0.65 * hi);

            float fMid = (1.0 / (1.0 + qMid * qMid)) * (0.06 + 0.94 * hEnv);
            float fLow = (1.0 / (1.0 + qLow * qLow)) * (0.06 + 0.94 * hEnv) * (0.28 + 0.72 * lo);
            float fHi  = (1.0 / (1.0 + qHi * qHi)) * (0.05 + 0.95 * hEnv) * (0.20 + 0.80 * hi);

            float downMid = (dMid >= 0.0 ? exp(-dMid / (28.0 * stageScale)) : exp(dMid / (10.5 * stageScale))) * hEnv;
            float downLow = (dLow >= 0.0 ? exp(-dLow / (32.0 * stageScale)) : exp(dLow / (11.5 * stageScale))) * hEnv;

            float rTop = max(yMid, max(yLow, yHi));
            float rBot = min(yMid, min(yLow, yHi));
            float veil = smoothstep(rBot - 3.0, rBot + 1.8, yFromBottom)
                * (1.0 - smoothstep(rTop - 1.8, rTop + 3.0, yFromBottom)) * hEnv;

            float hueShift = clamp(uv.x + 0.14 * nWarmth, 0.0, 1.0);
            float3 colLow = mix(cEmerald, cCyan, hueShift);
            float3 colMid = mix(cViolet, cMagenta, hueShift);
            float3 colHi  = mix(cMagenta, cAmber, hueShift);

            float pulseX = (1.0 - cm) * 1.15;
            float dp = (uv.x - pulseX) / 0.15;
            float pulseBand = exp(-(dp * dp)) * cm * (fMid + 0.45 * fHi);

            float vis = mix(0.32, 1.0, active) * neuralPresence;
            light += colLow * (downLow * (0.14 + 0.34 * lo) + veil * (0.10 + 0.28 * e)) * vis;
            light += colMid * (downMid * (0.18 + 0.42 * mi)) * vis;
            light += colLow * (fLow * (0.40 + 0.68 * lo)) * vis;
            light += colMid * (fMid * (0.56 + 1.08 * max(mi, e * 0.62))) * vis;
            light += colHi  * (fHi  * (0.34 + 0.96 * hi)) * vis;
            light += mix(cAmber, cCyan, 0.42) * (pulseBand * 1.05);
            light *= upperQuiet;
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

            float slant = xRad + (yFromBottom / (86.0 * stageScale)) * (1.45 + 0.35 * nFlow);
            float d1 = 0.5 + 0.5 * sin(slant * 2.1 - t * 1.7 + 0.85 * sin(xRad * 1.1 + t * 0.9) * (0.4 + 0.9 * fl));
            float d2 = 0.5 + 0.5 * sin(slant * 3.7 + t * 2.3 - 0.65 * cos(xRad * 1.7 - t * 1.3));
            float fold = 0.46 + 0.34 * (d1 * d1) + 0.28 * (d2 * d2);

            float hemAnchor = pts.y > 118.0 ? 22.0 : 12.0;
            float baseWave = hemAnchor + 14.0 * specLift * stageScale
                + 6.5 * sin(xRad * 1.3 - t * 1.5 + bField * 2.0 + nFlow * 0.5) * stageScale * hEnv * active;
            float dyUp = max(yFromBottom - baseWave, 0.0);
            float dyDn = max(baseWave - yFromBottom, 0.0);

            float reachH = (16.0 + 50.0 * specLift + 13.0 * fl) * stageScale * (0.40 + 0.60 * hEnv);
            float curtainBody = exp(-dyUp / max(reachH, 9.0)) * exp(-dyDn / (16.0 * stageScale));
            float qHem = (yFromBottom - baseWave) / (2.9 / max(conf, 0.5));
            float hem = (1.0 / (1.0 + qHem * qHem)) * (0.28 + 0.90 * specLift) * hEnv;

            float sx = clamp(uv.x + 0.06 * sin(t * 0.65 + yFromBottom * 0.035) + 0.06 * cm + 0.10 * nWarmth, 0.0, 1.0);
            float3 specCol = sampleSpectrum5(sx, cAmber, cMagenta, cViolet, cCyan, cEmerald);
            float topTint = smoothstep(24.0, 82.0 * stageScale, yFromBottom);
            float3 curtainCol = mix(specCol, cViolet, 0.24 * topTint);

            float vis = mix(0.32, 1.0, active) * neuralPresence;
            light += curtainCol * (curtainBody * upperQuiet * fold * hEnv * (0.36 + 0.98 * specLift)) * vis;
            light += mix(specCol, float3(1.0), 0.14) * (hem * upperQuiet * (0.48 + 0.80 * e + 0.35 * cm)) * vis;
        } else if (style == 2) {
            // =================================================================
            // 2 · LIQUID VELVET (Domain-Warped Iridescent Fluid Aurora)
            // =================================================================
            float uu = uv.x * 3.1;
            float vv = yFromBottom / (46.0 * stageScale);

            float wx = 0.36 * sin(vv * 2.1 - t * 1.35 + uu * 0.8 + nFlow * 0.6)
                + 0.24 * cos(uu * 1.9 + t * 1.95) * (0.28 + 0.95 * mi);
            float wy = 0.26 * cos(uu * 1.5 - t * 1.60 - nFlow * 0.4) * (0.28 + 0.95 * lo)
                + 0.16 * sin(uu * 3.1 + t * 2.65) * (0.22 + 0.95 * hi);

            float wu = uu + wx * active;
            float wv = vv + wy * active;

            float fa = sin(wu * 1.35 - t * 1.45 + sin(wv * 1.8 + t * 1.0) * 1.15);
            float fb = cos(wu * 1.85 + t * 1.25 - wv * 1.45 + 0.6 * sin(wu * 0.9 - t * 0.75));
            float field = 0.58 * fa + 0.42 * fb;

            float dr = (field - 0.14) / (0.30 + 0.10 * e);
            float ridge = exp(-(dr * dr));
            float dc = (field - 0.66) / 0.23;
            float crest = exp(-(dc * dc)) * (0.32 + 0.86 * (0.5 * mi + 0.5 * fl));

            float surfTop = stageCenter + (16.0 + 30.0 * e) * stageScale
                + 10.0 * sin(xRad * 1.1 - t * 1.3 + wx) * stageScale * hEnv * active;
            float fluidMask = (1.0 - smoothstep(surfTop - 22.0 * stageScale, surfTop + 16.0 * stageScale, yFromBottom))
                * (0.10 + 0.90 * hEnv) * upperQuiet;
            float dm = (yFromBottom - (surfTop - 10.0 * stageScale)) / (5.4 * stageScale);
            float meniscus = exp(-(dm * dm)) * (0.26 + 0.86 * e) * hEnv * upperQuiet;

            float hueT = clamp(0.5 + 0.5 * sin(field * 1.6 + uv.x * 2.2 - t * 0.4 + cm * 1.2 + nWarmth * 0.8), 0.0, 1.0);
            float3 liquidCol = sampleSpectrum5(hueT, cViolet, cMagenta, cCyan, cEmerald, cAmber);
            float3 crestCol = mix(cMagenta, cAmber, clamp(uv.x + 0.12 * nWarmth, 0.0, 1.0));

            float vis = mix(0.32, 1.0, active) * neuralPresence;
            light += liquidCol * (fluidMask * (0.22 + 0.62 * ridge) * (0.34 + 0.86 * e)) * vis;
            light += crestCol * (fluidMask * crest * 0.82) * vis;
            light += mix(liquidCol, cCyan, 0.35) * (meniscus * (0.44 + 0.62 * fl + 0.38 * cm)) * vis;
        } else {
            // =================================================================
            // 3 · HARMONIC EMBERS (Twin Chromatic Filaments + Bokeh Sparks)
            // =================================================================
            float yBase = stageCenter;
            float ampW = (1.4 + 23.0 * (0.55 * lo + 0.45 * mi)) * stageScale * hEnv * active;
            float ampC = (1.4 + 21.5 * (0.45 * mi + 0.55 * hi)) * stageScale * hEnv * active;

            float wWarm = 0.60 * sin(xRad * 1.25 - t * 2.4 + nFlow * 0.5)
                + 0.28 * sin(xRad * 2.50 + t * 3.4 + 0.5)
                + 0.12 * sin(xRad * 3.90 - t * 4.6);
            float wCool = 0.60 * sin(xRad * 1.25 + t * 2.1 + 2.4 - nFlow * 0.5)
                + 0.28 * sin(xRad * 2.60 - t * 3.1 + 1.4)
                + 0.12 * sin(xRad * 4.10 + t * 4.4);

            float yWarm = yBase + wWarm * ampW;
            float yCool = yBase + wCool * ampC;

            float dWarm = yWarm - yFromBottom;
            float dCool = yCool - yFromBottom;

            float qW = dWarm / (1.35 + 0.58 * mi);
            float qC = dCool / (1.30 + 0.58 * hi);
            float fWarm = (1.0 / (1.0 + qW * qW)) * (0.06 + 0.94 * hEnv);
            float fCool = (1.0 / (1.0 + qC * qC)) * (0.06 + 0.94 * hEnv);
            float crossing = fWarm * fCool * 2.05;

            float poolW = (dWarm >= 0.0 ? exp(-dWarm / (24.0 * stageScale)) : exp(dWarm / (9.0 * stageScale))) * hEnv;
            float poolC = (dCool >= 0.0 ? exp(-dCool / (24.0 * stageScale)) : exp(dCool / (9.0 * stageScale))) * hEnv;

            float hueU = clamp(uv.x + 0.12 * nWarmth, 0.0, 1.0);
            float3 warmGrad = mix(cAmber, cMagenta, hueU);
            float3 coolGrad = mix(cCyan, cEmerald, hueU);

            float vis = mix(0.32, 1.0, active) * neuralPresence;
            light += warmGrad * (poolW * (0.13 + 0.34 * lo)) * vis;
            light += coolGrad * (poolC * (0.13 + 0.32 * hi)) * vis;
            light += warmGrad * (fWarm * (0.48 + 1.04 * max(mi, e * 0.52))) * vis;
            light += coolGrad * (fCool * (0.46 + 1.00 * max(hi, e * 0.52))) * vis;
            light += mix(cMagenta, cViolet, 0.45) * (crossing * (0.42 + 0.72 * e)) * vis;

            // Sparse bioluminescent bokeh embers rising cleanly through the glass stage.
            float emberDrive = max(e, max(fl, cm));
            if (emberDrive > 0.05 && active > 0.35) {
                for (int k = 0; k < 18; ++k) {
                    float fk = float(k);
                    float seed = fk * 1.6180339;
                    float period = 1.55 + 0.85 * fract(fk * 0.37);
                    float cycle = floor((t + seed * 2.3) / period);
                    float phase = fract((t + seed * 2.3) / period);
                    float ex = 0.09 + 0.82 * fract(fk * 0.293 + cycle * 0.417);
                    float exDrift = ex + 0.025 * sin(t * 1.4 + seed * 6.0 + nFlow);
                    float ey = (stageCenter - 16.0 * stageScale)
                        + phase * (38.0 + 24.0 * e) * stageScale
                        + 3.2 * sin(t * 2.0 + seed * 5.0);

                    float env = sin(phase * 3.14159265);
                    float alpha = env * emberDrive * 0.86;
                    float dxPt = (uv.x - exDrift) * pts.x;
                    float dyPt = yFromBottom - ey;
                    float rad = (2.1 + 2.4 * (1.0 - phase) + ((k % 4 == 0) ? 1.2 : 0.0)) * stageScale;
                    float dist2 = (dxPt * dxPt + dyPt * dyPt) / (rad * rad);
                    float bokeh = exp(-dist2 * 1.70) * alpha;

                    float3 ec = (k % 4 == 0) ? cAmber : ((k % 4 == 1) ? cCyan : ((k % 4 == 2) ? cMagenta : cEmerald));
                    light += ec * bokeh;
                }
            }
            light *= upperQuiet;
        }

        // Subtle gradient-locked dither eliminates 8-bit banding in soft light pools.
        float dither = (hash12(fragCoord + fract(t) * 17.0) - 0.5) * 0.010;
        return filmicGlassComposite(light, u.isLight, dither);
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
    var neuralLatent: SIMD4<Float>
    var primary: SIMD4<Float>
    var secondary: SIMD4<Float>
    var metaColor: SIMD4<Float>
    var successColor: SIMD4<Float>
    var warmColor: SIMD4<Float>
    var ground: SIMD4<Float>
}

struct VoiceWaveformShaderParameters: Equatable {
    let features: VoiceAudioFeatures
    let neuralTelemetry: VoiceNeuralTelemetry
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
        neuralTelemetry: VoiceNeuralTelemetry = .inactive,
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
            neuralTelemetry: isListening ? neuralTelemetry : .inactive,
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
    private var smoothedSpeechProb: Float = 1.0
    private var smoothedWarmth: Float = 0
    private var smoothedFlow: Float = 0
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
        self.smoothedSpeechProb = params.neuralTelemetry.speechProbability
        self.smoothedWarmth = params.neuralTelemetry.latentWarmth
        self.smoothedFlow = params.neuralTelemetry.latentFlow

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
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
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
            smoothedSpeechProb = params.neuralTelemetry.speechProbability
            smoothedWarmth = params.neuralTelemetry.latentWarmth
            smoothedFlow = params.neuralTelemetry.latentFlow
        }
        if wasAnimating != params.isAnimating {
            lastFrameTimestamp = nil
            syncAnimationState(on: view)
        }
        if changed && !params.isAnimating {
            requestSingleFrame(on: view)
        }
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
        return abs(next - target) < 0.002 && target == 0 ? 0 : next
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

            let n = params.neuralTelemetry
            smoothedSpeechProb = Self.smoothStep(
                current: smoothedSpeechProb,
                target: n.speechProbability,
                dt: dt,
                attack: 12.0,
                release: 4.0
            )
            smoothedWarmth = Self.smoothStep(
                current: smoothedWarmth,
                target: n.latentWarmth,
                dt: dt,
                attack: 6.5,
                release: 4.5
            )
            smoothedFlow = Self.smoothStep(
                current: smoothedFlow,
                target: n.latentFlow,
                dt: dt,
                attack: 6.5,
                release: 4.5
            )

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
            smoothedSpeechProb = params.neuralTelemetry.speechProbability
            smoothedWarmth = params.neuralTelemetry.latentWarmth
            smoothedFlow = params.neuralTelemetry.latentFlow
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
            neuralLatent: SIMD4<Float>(
                smoothedSpeechProb,
                smoothedWarmth,
                smoothedFlow,
                params.neuralTelemetry.isActive ? 1.0 : 0.0
            ),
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
        view.isOpaque = false
        view.backgroundColor = .clear
        view.layer.isOpaque = false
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
        view.wantsLayer = true
        view.layer?.isOpaque = false
        context.coordinator.configure(view: view)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.update(params: params, on: nsView)
    }
}
#endif
