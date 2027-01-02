import BuddiesVoice
import Metal
import MetalKit
import QuartzCore
import SwiftUI

/// Embedded Metal shader source compiled directly by the device GPU (`MTLDevice.makeLibrary(source:)`),
/// requiring no offline Xcode Metal Toolchain component while running 5 colorful audio-reactive MSL
/// shader presets at 60fps across iOS Simulator, iPhone, and macOS.
///
/// Renders with premultiplied alpha transparency directly over the translucent glass dictation
/// vessel. Speech drives continuous kinetic motion (`time`) and chromatic rainbow drift (`colorPhase`)
/// rather than strobing alpha/luminance on syllables.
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
        float4 neural;       // (commitPulse, confidence, styleIndex, colorPhase)
        float4 neuralLatent; // (speechPresence, latentWarmth, latentFlow, hasNeuralVAD)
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

    inline float2 rot2(float2 p, float a) {
        float s = sin(a), c = cos(a);
        return float2(c * p.x - s * p.y, s * p.x + c * p.y);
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
        float mapped = lum / (1.0 + 0.78 * lum);
        float scale = mapped / lum;
        float3 compressed = light * scale;
        float hot = clamp((lum - 1.65) * 0.18, 0.0, 0.16);
        float3 colored = clamp(mix(compressed, float3(1.0), hot) + dither * 0.45, 0.0, 1.0);
        float maxC = max(colored.r, max(colored.g, colored.b));
        // Premultiplied alpha invariant (rgb <= a): quiet regions stay crystal-clear glass (a = 0),
        // soft glow bleeds gently over the glass, and bright crests shine at full jewel saturation.
        float alpha = clamp(maxC * 1.04, 0.0, 0.96);
        return float4(min(colored, float3(alpha)), alpha);
    }

    inline float3 sampleSpectrum5(float s, float3 c0, float3 c1, float3 c2, float3 c3, float3 c4) {
        float x = clamp(s, 0.0, 1.0);
        if (x < 0.25) return mix(c0, c1, x / 0.25);
        if (x < 0.50) return mix(c1, c2, (x - 0.25) / 0.25);
        if (x < 0.75) return mix(c2, c3, (x - 0.50) / 0.25);
        return mix(c3, c4, (x - 0.75) / 0.25);
    }

    inline float3 sampleSpectrumCycle5(float s, float3 c0, float3 c1, float3 c2, float3 c3, float3 c4) {
        float x = fract(s) * 5.0;
        if (x < 1.0) return mix(c0, c1, x);
        if (x < 2.0) return mix(c1, c2, x - 1.0);
        if (x < 3.0) return mix(c2, c3, x - 2.0);
        if (x < 4.0) return mix(c3, c4, x - 3.0);
        return mix(c4, c0, x - 4.0);
    }

    inline float3 dispersiveWaveFront(
        float phase,
        float sharpness,
        float dispersion,
        float hueOffset,
        float3 c0, float3 c1, float3 c2, float3 c3, float3 c4
    ) {
        float wLead = pow(0.5 + 0.5 * sin(phase - dispersion), sharpness);
        float wCore = pow(0.5 + 0.5 * sin(phase), sharpness + 0.5);
        float wTail = pow(0.5 + 0.5 * sin(phase + dispersion), sharpness);

        float3 colLead = sampleSpectrumCycle5(hueOffset + 0.00, c0, c1, c2, c3, c4);
        float3 colCore = sampleSpectrumCycle5(hueOffset + 0.22, c0, c1, c2, c3, c4);
        float3 colTail = sampleSpectrumCycle5(hueOffset + 0.44, c0, c1, c2, c3, c4);

        return colLead * (wLead * 0.54) + colCore * (wCore * 0.70) + colTail * (wTail * 0.54);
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

        float yFromBottom = (1.0 - uv.y) * pts.y;
        float yNorm = clamp(yFromBottom / pts.y, 0.0, 1.0);
        float stageCenter = clamp(pts.y * 0.43, 36.0, 68.0);
        float stageScale = clamp(pts.y / 148.0, 0.72, 1.18);
        float aspect = pts.x / max(pts.y, 1.0);
        float upperQuiet = pts.y > 118.0
            ? (1.0 - smoothstep(pts.y - 52.0, pts.y - 16.0, yFromBottom))
            : 1.0;

        float hEnv = smoothstep(0.0, 0.075, uv.x) * smoothstep(1.0, 0.925, uv.x);
        float sideFade = smoothstep(0.0, 0.055, uv.x) * smoothstep(1.0, 0.945, uv.x);
        float softSide = 0.36 + 0.64 * sideFade;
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
        float colorPhase = u.neural.w;

        // Smooth conversational presence (zero syllable strobe) + Silero neural latent coordinates.
        float presence = clamp(u.neuralLatent.x, 0.0, 1.0);
        float nWarmth = clamp(u.neuralLatent.y, -1.0, 1.0) * u.neuralLatent.w;
        float nFlow = clamp(u.neuralLatent.z, -1.0, 1.0) * u.neuralLatent.w;

        float3 cViolet  = u.primary.rgb;
        float3 cCyan    = u.secondary.rgb;
        float3 cMagenta = u.metaColor.rgb;
        float3 cEmerald = u.successColor.rgb;
        float3 cAmber   = u.warmColor.rgb;

        float3 light = float3(0.0);

        if (style == 4) {
            // =================================================================
            // 4 · OCEANIC CAUSTICS (Default: Asymmetric Sway + Rainbow Wave Fronts)
            // Speech drives continuous bottom-up wave motion & chromatic rainbow flow
            // while keeping luminosity and alpha velvety-steady (zero light-flicker!).
            // =================================================================
            float vivid = smoothstep(0.05, 0.72, max(presence, e));
            float3 s0 = mix(mix(cViolet, cCyan, 0.35), cAmber, vivid);
            float3 s1 = mix(cViolet, cMagenta, 0.28 + 0.72 * vivid);
            float3 s2 = cViolet;
            float3 s3 = cCyan;
            float3 s4 = mix(mix(cCyan, cViolet, 0.35), cEmerald, 0.35 + 0.65 * vivid);

            float2 p = float2((uv.x - 0.5) * aspect, yNorm);

            // Height-growing asymmetric oceanic cross-current sway
            float swayPhase = t * 0.88 + nFlow * 0.65;
            float swayHeight = smoothstep(0.0, 0.76, yNorm);
            float swayAmp = (0.78 + 0.34 * presence) * active;
            float driftX = (0.34 * sin(p.y * 2.55 - swayPhase * 0.92 + p.x * 0.50)
                          + 0.16 * cos(p.y * 4.85 + swayPhase * 0.58 - p.x * 1.02 + 1.1)) * swayHeight * swayAmp;
            float driftY = (0.085 * sin(p.x * 1.50 - swayPhase * 0.98 + 0.9)
                          + 0.045 * cos(p.x * 2.75 + swayPhase * 0.74)) * swayHeight * swayAmp;
            float2 pw = p + float2(driftX, driftY);

            // Asymmetric sweeping oblique ocean swells + off-center drifting vocal ripple
            float2 oA = float2(-1.28 + 0.24 * sin(t * 0.31), -0.66);
            float dSwellA = length((pw - oA) * float2(0.60, 1.24))
                + 0.080 * sin(pw.x * 2.0 - t * 0.95 + pw.y * 1.55);

            float2 oB = float2( 1.38 + 0.20 * cos(t * 0.37 + 1.4), -0.58);
            float dSwellB = length((pw - oB) * float2(0.64, 1.20))
                + 0.072 * cos(pw.x * 2.3 + t * 0.84 - pw.y * 1.70);

            float2 oC = float2(-0.14 + 0.32 * sin(t * 0.34 + 2.2), -0.18);
            float dRipple = length(rot2(pw - oC, -0.22 + 0.08 * sin(t * 0.25)) * float2(0.78, 1.16));

            float phA = dSwellA * 13.8 - t * 2.95 + nFlow * 0.45;
            float phB = dSwellB * 15.2 - t * 3.30 + 1.85;
            float phC = dRipple * 16.0 - t * 3.55 - 0.75;

            // Speech shifts chromatic phase & widens rainbow prism dispersion along every wave front
            float spectralTilt = (hi - lo) * 0.14 + nWarmth * 0.10;
            float dispBase = 0.46 + 0.34 * vivid + 0.12 * hi;
            float baseHue = colorPhase + spectralTilt;

            float3 wfA = dispersiveWaveFront(phA, 2.55, dispBase,        baseHue + 0.02 + 0.12 * uv.x, s0, s1, s2, s3, s4);
            float3 wfB = dispersiveWaveFront(phB, 2.65, dispBase * 0.95, baseHue + 0.38 - 0.10 * uv.x, s0, s1, s2, s3, s4);
            float3 wfC = dispersiveWaveFront(phC, 2.85, dispBase * 0.85, baseHue + 0.66 + 0.08 * mi,   s0, s1, s2, s3, s4)
                * exp(-dRipple * 0.95);

            float cA = pow(0.5 + 0.5 * sin(phA), 2.5);
            float cB = pow(0.5 + 0.5 * sin(phB), 2.5);
            float causticCross = cA * cB;
            float3 crossCol = sampleSpectrumCycle5(baseHue + 0.18 + uv.x * 0.45, s0, s1, s2, s3, s4);

            // Silky bottom-up vertical gradient falloff (zero top meniscus line, steady height!)
            float gentleRoll = (9.5 * sin(uv.x * 3.5 - t * 0.78 + 0.8) + 5.0 * cos(uv.x * 6.2 + t * 0.58)) * stageScale * active;
            float reach = (56.0 + 16.0 * presence) * stageScale + gentleRoll;
            float vGrad = exp(-pow(max(yFromBottom, 0.0) / max(reach, 24.0), 1.38));
            float topClear = pts.y > 118.0 ? (1.0 - smoothstep(0.64, 0.88, yNorm)) : 1.0;
            float mask = vGrad * topClear * softSide;

            float3 bedCol = sampleSpectrumCycle5(baseHue + uv.x * 0.72 + 0.08 * sin(t * 0.42), s0, s1, s2, s3, s4);
            float floorGlow = exp(-max(yFromBottom, 0.0) / (26.0 * stageScale)) * softSide;

            float commitBand = exp(-pow((dSwellA - 1.08 - (1.0 - cm) * 1.15) / 0.18, 2.0)) * cm * mask;
            float3 commitCol = sampleSpectrumCycle5(baseHue + 0.52 + uv.x * 0.3, cAmber, cMagenta, cCyan, cEmerald, cViolet);

            float steadyVis = mix(0.42, 1.0, active) * (0.82 + 0.18 * presence);
            light += bedCol * (mask * 0.24 + floorGlow * 0.26) * steadyVis;
            light += (wfA * 0.68 + wfB * 0.64 + wfC * 0.62) * mask * steadyVis;
            light += crossCol * (causticCross * mask * 0.66) * steadyVis;
            light += commitCol * (commitBand * 0.36);

        } else if (style == 0) {
            // =================================================================
            // 0 · CHROMATIC SILK (Interwoven Multi-Band Prismatic Ribbons)
            // =================================================================
            float yBase = stageCenter;
            float ampMid = (2.8 + 20.0 * mi + 4.5 * fl) * stageScale * hEnv * active;
            float ampLow = (2.2 + 16.5 * lo) * stageScale * hEnv * active;
            float ampHi  = (1.8 + 15.0 * hi + 4.5 * fl) * stageScale * hEnv * active;

            float flowShift = nFlow * 0.55;
            float wMid = 0.55 * sin(xRad * 1.15 - t * 2.1 + flowShift)
                + 0.30 * sin(xRad * 2.25 + t * 2.8 + 0.6 - flowShift * 0.6)
                + 0.15 * sin(xRad * 3.70 - t * 4.1);
            float yMid = yBase + wMid * ampMid;

            float wLow = 0.62 * sin(xRad * 0.85 - t * 1.45 + 1.5 - flowShift * 0.5)
                + 0.38 * sin(xRad * 1.70 + t * 1.90 + 2.3);
            float yLow = (yBase - 9.0 * stageScale * (0.45 + 0.55 * lo)) + wLow * ampLow;

            float wHi = 0.50 * sin(xRad * 1.55 + t * 2.9 - 0.9 + flowShift * 0.8)
                + 0.35 * sin(xRad * 2.95 - t * 4.1 + 1.2)
                + 0.15 * sin(xRad * 4.40 + t * 5.2);
            float yHi = (yBase + 8.0 * stageScale * (0.40 + 0.60 * hi)) + wHi * ampHi;

            float dMid = yMid - yFromBottom;
            float dLow = yLow - yFromBottom;
            float dHi  = yHi - yFromBottom;

            float qMid = dMid / (1.55 + 0.50 * mi);
            float qLow = dLow / (2.00 + 0.55 * lo);
            float qHi  = dHi  / (1.30 + 0.45 * hi);

            float fMid = (1.0 / (1.0 + qMid * qMid)) * (0.06 + 0.94 * hEnv);
            float fLow = (1.0 / (1.0 + qLow * qLow)) * (0.06 + 0.94 * hEnv) * (0.55 + 0.45 * lo);
            float fHi  = (1.0 / (1.0 + qHi * qHi)) * (0.05 + 0.95 * hEnv) * (0.48 + 0.52 * hi);

            float downMid = (dMid >= 0.0 ? exp(-dMid / (28.0 * stageScale)) : exp(dMid / (10.5 * stageScale))) * hEnv;
            float downLow = (dLow >= 0.0 ? exp(-dLow / (32.0 * stageScale)) : exp(dLow / (11.5 * stageScale))) * hEnv;

            float rTop = max(yMid, max(yLow, yHi));
            float rBot = min(yMid, min(yLow, yHi));
            float veil = smoothstep(rBot - 3.0, rBot + 1.8, yFromBottom)
                * (1.0 - smoothstep(rTop - 1.8, rTop + 3.0, yFromBottom)) * hEnv;

            float3 colLow = sampleSpectrumCycle5(colorPhase + uv.x * 0.35 + 0.45 + 0.10 * nWarmth, cAmber, cMagenta, cViolet, cCyan, cEmerald);
            float3 colMid = sampleSpectrumCycle5(colorPhase + uv.x * 0.35 + 0.18 + 0.10 * nWarmth, cAmber, cMagenta, cViolet, cCyan, cEmerald);
            float3 colHi  = sampleSpectrumCycle5(colorPhase + uv.x * 0.35 + 0.85 + 0.10 * nWarmth, cAmber, cMagenta, cViolet, cCyan, cEmerald);

            float pulseX = (1.0 - cm) * 1.15;
            float dp = (uv.x - pulseX) / 0.16;
            float pulseBand = exp(-(dp * dp)) * cm * (fMid + 0.45 * fHi);

            float vis = mix(0.36, 1.0, active) * (0.80 + 0.20 * presence);
            light += colLow * (downLow * 0.26 + veil * 0.20) * vis;
            light += colMid * (downMid * 0.34) * vis;
            light += colLow * (fLow * 0.72) * vis;
            light += colMid * (fMid * 0.96) * vis;
            light += colHi  * (fHi  * 0.72) * vis;
            light += mix(cAmber, cCyan, 0.42) * (pulseBand * 0.65);
            light *= upperQuiet;

        } else if (style == 1) {
            // =================================================================
            // 1 · RESONANT PRISM (8-Band Fluted Borealis Curtain · Vertical Falloff)
            // =================================================================
            float bands[8] = {
                u.bandsB.x, u.bandsB.y, u.bandsB.z, u.bandsB.w,
                u.bandsC.x, u.bandsC.y, u.bandsC.z, u.bandsC.w
            };
            float slant = 0.042 * sin(yNorm * 4.2 - t * 1.5 + uv.x * 5.0 + nFlow * 0.7) * active;
            float uCurved = clamp(uv.x + slant, 0.0, 1.0);

            float3 curtainLight = float3(0.0);
            for (int b = 0; b < 8; ++b) {
                float fb = float(b) / 7.0;
                float bx = 0.075 + fb * 0.85;
                float dx = (uCurved - bx) / 0.074;
                float shaft = exp(-0.5 * dx * dx);

                float bEnergy = clamp(bands[b], 0.0, 1.0);
                float reach = (44.0 + 30.0 * bEnergy + 12.0 * presence) * stageScale;
                float vFall = exp(-pow(max(yFromBottom, 0.0) / max(reach, 20.0), 1.38));

                float flute = 0.56 + 0.48 * pow(0.5 + 0.5 * sin(uCurved * 74.0 - t * 1.9 + yNorm * 2.2 + float(b) * 1.1), 1.6);
                float3 col = sampleSpectrumCycle5(fb * 0.82 + colorPhase * 0.65 + 0.08 * nWarmth, cAmber, cMagenta, cViolet, cCyan, cEmerald);
                curtainLight += col * (shaft * vFall * flute * (0.58 + 0.42 * bEnergy));
            }

            float3 baseCol = sampleSpectrumCycle5(uv.x * 0.82 + colorPhase * 0.65 + 0.08 * nWarmth, cAmber, cMagenta, cViolet, cCyan, cEmerald);
            float baseWash = exp(-max(yFromBottom, 0.0) / (24.0 * stageScale)) * 0.34 * softSide;

            float topClear = pts.y > 118.0 ? (1.0 - smoothstep(0.64, 0.89, yNorm)) : 1.0;
            float vis = mix(0.38, 1.0, active) * (0.82 + 0.18 * presence);
            light += curtainLight * topClear * softSide * 0.92 * vis;
            light += baseCol * baseWash * vis;

        } else if (style == 2) {
            // =================================================================
            // 2 · LIQUID VELVET (Marbled Silk Folds · Vertical Gradient Falloff)
            // Zero top meniscus line — sculptural liquid swirl folds dissolving
            // smoothly upward into calm smoked glass.
            // =================================================================
            float uu = uv.x * 4.2;
            float vv = yFromBottom / (29.0 * stageScale);

            float2 p = float2(uu, vv);
            float2 q = float2(
                sin(p.y * 1.45 - t * 1.10 + p.x * 0.65 + nFlow * 0.6) * (0.65 + 0.35 * lo),
                cos(p.x * 1.35 + t * 1.30 - p.y * 0.55) * (0.60 + 0.40 * mi)
            );
            float2 r = float2(
                sin((p.x + q.x * 1.35) * 1.55 - t * 1.45 + 0.8 * cos((p.y + q.y) * 1.3)),
                cos((p.y + q.y * 1.25) * 1.65 + t * 1.20 - 0.7 * sin((p.x + q.x) * 1.2))
            );
            float field = 0.55 * sin((p.x + r.x * 1.25) * 1.35 - t * 0.95 + (p.y + r.y * 1.15) * 1.1)
                + 0.45 * cos((p.x - r.y * 1.1) * 1.8 + t * 1.15 - (p.y + r.x) * 1.25);

            float veinA = exp(-pow((field - 0.32) / 0.24, 2.0));
            float veinB = exp(-pow((field + 0.45) / 0.28, 2.0));
            float trough = smoothstep(-0.75, 0.35, field);

            float waveBreath = 8.5 * sin(xRad * 1.05 - t * 1.15 + q.x * 0.6) * stageScale * active;
            float falloffH = (52.0 + 18.0 * presence) * stageScale + waveBreath;
            float vGrad = exp(-pow(max(yFromBottom, 0.0) / max(falloffH, 22.0), 1.45));
            float topClear = pts.y > 118.0 ? (1.0 - smoothstep(0.62, 0.86, yNorm)) : 1.0;
            float mask = vGrad * topClear * softSide;

            float hueT = colorPhase + 0.32 * sin(field * 1.65 + uv.x * 2.2) + uv.x * 0.45 + nWarmth * 0.14;
            float3 bodyCol = sampleSpectrumCycle5(hueT, cViolet, cMagenta, cAmber, cEmerald, cCyan);
            float3 foldCol = sampleSpectrumCycle5(hueT + 0.24, cCyan, cEmerald, cAmber, cMagenta, cViolet);

            float vis = mix(0.38, 1.0, active) * (0.82 + 0.18 * presence);
            light += bodyCol * (mask * (0.28 + 0.46 * trough)) * vis;
            light += foldCol * (mask * (0.64 * veinA + 0.36 * veinB)) * vis;

        } else {
            // =================================================================
            // 3 · HARMONIC EMBERS (Twin Chromatic Filaments + Bokeh Sparks)
            // =================================================================
            float yBase = stageCenter;
            float ampW = (2.4 + 19.0 * (0.55 * lo + 0.45 * mi)) * stageScale * hEnv * active;
            float ampC = (2.4 + 17.5 * (0.45 * mi + 0.55 * hi)) * stageScale * hEnv * active;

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

            float qW = dWarm / (1.45 + 0.42 * mi);
            float qC = dCool / (1.40 + 0.42 * hi);
            float fWarm = (1.0 / (1.0 + qW * qW)) * (0.06 + 0.94 * hEnv);
            float fCool = (1.0 / (1.0 + qC * qC)) * (0.06 + 0.94 * hEnv);
            float crossing = fWarm * fCool * 2.05;

            float poolW = (dWarm >= 0.0 ? exp(-dWarm / (24.0 * stageScale)) : exp(dWarm / (9.0 * stageScale))) * hEnv;
            float poolC = (dCool >= 0.0 ? exp(-dCool / (24.0 * stageScale)) : exp(dCool / (9.0 * stageScale))) * hEnv;

            float3 warmGrad = sampleSpectrumCycle5(colorPhase + uv.x * 0.28 + 0.02 + 0.10 * nWarmth, cAmber, cMagenta, cViolet, cCyan, cEmerald);
            float3 coolGrad = sampleSpectrumCycle5(colorPhase + uv.x * 0.28 + 0.52 + 0.10 * nWarmth, cAmber, cMagenta, cViolet, cCyan, cEmerald);

            float vis = mix(0.36, 1.0, active) * (0.80 + 0.20 * presence);
            light += warmGrad * (poolW * 0.28) * vis;
            light += coolGrad * (poolC * 0.26) * vis;
            light += warmGrad * (fWarm * 0.92) * vis;
            light += coolGrad * (fCool * 0.88) * vis;
            light += mix(cMagenta, cViolet, 0.45) * (crossing * 0.72) * vis;

            float emberDrive = max(presence, max(e, cm));
            if (emberDrive > 0.08 && active > 0.35) {
                for (int k = 0; k < 18; ++k) {
                    float fk = float(k);
                    float seed = fk * 1.6180339;
                    float period = 1.55 + 0.85 * fract(fk * 0.37);
                    float cycle = floor((t + seed * 2.3) / period);
                    float phase = fract((t + seed * 2.3) / period);
                    float ex = 0.09 + 0.82 * fract(fk * 0.293 + cycle * 0.417);
                    float exDrift = ex + 0.025 * sin(t * 1.4 + seed * 6.0 + nFlow);
                    float ey = (stageCenter - 16.0 * stageScale)
                        + phase * (38.0 + 20.0 * presence) * stageScale
                        + 3.2 * sin(t * 2.0 + seed * 5.0);

                    float env = sin(phase * 3.14159265);
                    float alpha = env * emberDrive * 0.82;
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
        float dither = (hash12(fragCoord + fract(t) * 17.0) - 0.5) * 0.011;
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
    // Fast kinetic drive powers motion & color velocity (integrated -> C1 smooth, zero strobe).
    private var fastDrive: Float = 0
    private var fastFlux: Float = 0
    // Slow velvety presence & tonal balance keep luminosity/alpha rock-steady across syllables.
    private var smoothedRMS: Float = 0
    private var smoothedPresence: Float = 0
    private var smoothedLow: Float = 0
    private var smoothedMid: Float = 0
    private var smoothedHigh: Float = 0
    private var smoothedBands: [Float] = [0, 0, 0, 0, 0, 0, 0, 0]
    private var smoothedWarmth: Float = 0
    private var smoothedFlow: Float = 0
    private var commitPulse: Float = 0
    private var lastCommitCount: UInt64
    private var phaseTime: Float = 1.35
    private var colorPhase: Float = 0.08
    private var lastFrameTimestamp: CFTimeInterval?

    init(params: VoiceWaveformShaderParameters) {
        self.params = params
        self.lastCommitCount = params.commitPulseCount
        self.fastDrive = params.features.rms
        self.fastFlux = params.features.flux
        self.smoothedRMS = params.features.rms
        self.smoothedPresence = Self.targetPresence(for: params)
        self.smoothedLow = params.features.low
        self.smoothedMid = params.features.mid
        self.smoothedHigh = params.features.high
        self.smoothedBands = params.features.bands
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

    private static func targetPresence(for params: VoiceWaveformShaderParameters) -> Float {
        guard params.isListening else { return 0 }
        let acousticSpeaking: Float = params.features.rms > 0.05 ? 1.0 : 0.0
        if params.neuralTelemetry.isActive {
            return max(acousticSpeaking, params.neuralTelemetry.speechProbability)
        }
        return acousticSpeaking
    }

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
            fastDrive = params.features.rms
            fastFlux = params.features.flux
            smoothedRMS = params.features.rms
            smoothedPresence = Self.targetPresence(for: params)
            smoothedLow = params.features.low
            smoothedMid = params.features.mid
            smoothedHigh = params.features.high
            smoothedBands = params.features.bands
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
            // Fast kinetic envelopes accelerate integrated wave & color velocity cleanly.
            fastDrive = Self.smoothStep(current: fastDrive, target: f.rms, dt: dt, attack: 16.0, release: 5.5)
            fastFlux = Self.smoothStep(current: fastFlux, target: f.flux, dt: dt, attack: 22.0, release: 7.5)

            // Slow conversational envelopes prevent syllable-rate alpha/luminance flickering.
            smoothedRMS = Self.smoothStep(current: smoothedRMS, target: f.rms, dt: dt, attack: 3.0, release: 1.3)
            smoothedPresence = Self.smoothStep(
                current: smoothedPresence,
                target: Self.targetPresence(for: params),
                dt: dt,
                attack: 2.8,
                release: 1.1
            )
            smoothedLow = Self.smoothStep(current: smoothedLow, target: f.low, dt: dt, attack: 3.2, release: 1.5)
            smoothedMid = Self.smoothStep(current: smoothedMid, target: f.mid, dt: dt, attack: 3.2, release: 1.5)
            smoothedHigh = Self.smoothStep(current: smoothedHigh, target: f.high, dt: dt, attack: 3.8, release: 1.8)
            for i in 0..<8 {
                smoothedBands[i] = Self.smoothStep(
                    current: smoothedBands[i],
                    target: f.bands[i],
                    dt: dt,
                    attack: 5.2,
                    release: 2.4
                )
            }

            let n = params.neuralTelemetry
            smoothedWarmth = Self.smoothStep(
                current: smoothedWarmth,
                target: n.latentWarmth,
                dt: dt,
                attack: 3.5,
                release: 2.0
            )
            smoothedFlow = Self.smoothStep(
                current: smoothedFlow,
                target: n.latentFlow,
                dt: dt,
                attack: 3.5,
                release: 2.0
            )

            if commitPulse > 0.001 {
                commitPulse *= exp(-2.4 * dt)
            } else {
                commitPulse = 0
            }

            // Speech-driven MOTION + COLOR FLOW: virtually still during silence, rolling smoothly
            // through wave fronts and rainbow hues whenever speech energy, onset flux, or commits arrive.
            let kinetic = max(fastDrive, max(fastFlux * 0.85, commitPulse * 0.55))
            let phaseSpeed: Float = params.isListening
                ? (0.06 + 2.35 * kinetic)
                : 0.28
            let colorSpeed: Float = params.isListening
                ? (0.008 + 0.26 * kinetic + 0.14 * fastFlux + 0.12 * commitPulse)
                : 0.02
            phaseTime = (phaseTime + dt * phaseSpeed).truncatingRemainder(dividingBy: 3600)
            colorPhase = (colorPhase + dt * colorSpeed).truncatingRemainder(dividingBy: 1000)
        } else {
            fastDrive = params.features.rms
            fastFlux = params.features.flux
            smoothedRMS = params.features.rms
            smoothedPresence = Self.targetPresence(for: params)
            smoothedLow = params.features.low
            smoothedMid = params.features.mid
            smoothedHigh = params.features.high
            smoothedBands = params.features.bands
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
            bandsA: SIMD4<Float>(smoothedLow, smoothedMid, smoothedHigh, fastFlux),
            bandsB: SIMD4<Float>(smoothedBands[0], smoothedBands[1], smoothedBands[2], smoothedBands[3]),
            bandsC: SIMD4<Float>(smoothedBands[4], smoothedBands[5], smoothedBands[6], smoothedBands[7]),
            neural: SIMD4<Float>(commitPulse, params.confidence, Float(params.style.shaderIndex), colorPhase),
            neuralLatent: SIMD4<Float>(
                smoothedPresence,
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
