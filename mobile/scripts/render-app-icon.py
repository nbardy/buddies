#!/usr/bin/env -S uv run --with pillow --script
"""Render Buddies V1 Pair App Icon using a physical WebGL2 iOS 26 Liquid Glass fragment shader.

Physics modeled per-pixel (2048x2048 supersampled -> Lanczos 1024x1024 opaque RGB PNG):
- Curved optical-glass lens heightfield for left (violet) & right (teal) Pair discs
- Snell's Law refraction with subtle RGB chromatic dispersion across curved glass rims
- Schlick Fresnel grazing reflections + overhead curved studio softbox specular crescent
- Volumetric Beer-Lambert color absorption (Buddies brand violet + teal -> luminous ice lens)
- Focused optical caustics cast onto the dark obsidian night plate (#0b0a14)
- Double-convex vesica piscis optical fusion with crisp backlit crystal glow
"""
from __future__ import annotations

from pathlib import Path
import subprocess
import tempfile

from PIL import Image, ImageDraw, ImageFont

REPO_ROOT = Path(__file__).resolve().parents[2]
APP_ICON_DEST = REPO_ROOT / "mobile/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
WEB_ICON_512 = REPO_ROOT / "client/public/icon-512.png"
WEB_ICON_192 = REPO_ROOT / "client/public/icon-192.png"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

HTML_SHADER = r"""<!doctype html>
<html>
<head>
<style>
  * { margin: 0; padding: 0; }
  html, body { width: 1024px; height: 1024px; overflow: hidden; background: #0b0a14; }
  canvas { display: block; width: 1024px; height: 1024px; }
</style>
</head>
<body>
<canvas id="c" width="2048" height="2048"></canvas>
<script>
const canvas = document.getElementById('c');
const gl = canvas.getContext('webgl2', { antialias: true, preserveDrawingBuffer: true, alpha: false });
if (!gl) throw new Error('WebGL2 unavailable');

const vsSrc = `#version 300 es
in vec2 a_pos;
out vec2 v_uv;
void main() {
  v_uv = a_pos * 0.5 + 0.5;
  gl_Position = vec4(a_pos, 0.0, 1.0);
}`;

const fsSrc = `#version 300 es
precision highp float;

in vec2 v_uv;
out vec4 fragColor;

// Buddies Brand Palette (sRGB of BUDDIES_BRAND.md OKLCH pigments)
const vec3 COL_NIGHT_TOP = vec3(0.085, 0.072, 0.160);
const vec3 COL_NIGHT_BOT = vec3(0.026, 0.022, 0.048);
const vec3 COL_VIOLET    = vec3(0.585, 0.340, 0.925); // oklch(0.62 0.20 300) rich optical violet
const vec3 COL_VIOLET_DK = vec3(0.165, 0.068, 0.385);
const vec3 COL_TEAL      = vec3(0.135, 0.755, 0.805); // oklch(0.76 0.12 200) crisp optical teal
const vec3 COL_TEAL_DK   = vec3(0.028, 0.220, 0.315);
const vec3 COL_LENS_ICE  = vec3(0.840, 0.920, 1.000); // oklch(0.92 0.05 255)
const vec3 COL_BLUE_AUR  = vec3(0.320, 0.540, 0.960);

// Pair geometry in [-1, 1] space (exact V1 proportion: r=0.492, dx=0.242 -> 73.4% icon width)
const vec2  C_L = vec2(-0.242, 0.0);
const vec2  C_R = vec2( 0.242, 0.0);
const float R   = 0.492;

// Precision-cut Apple Liquid Glass lens profile: smooth crystal face with steep, narrow optical bevel
float lensHeight(vec2 p, vec2 c, float r) {
  float d = length(p - c) / r;
  if (d >= 1.0) return 0.0;
  float s = sqrt(max(0.0, 1.0 - d * d));
  // Steep edge bevel + taut optical dome (avoids puffy soap-bubble look)
  return pow(s, 0.42);
}

vec3 lensNormal(vec2 p, vec2 c, float r) {
  float eps = 0.001;
  float h  = lensHeight(p, c, r);
  float hx = lensHeight(p + vec2(eps, 0.0), c, r);
  float hy = lensHeight(p + vec2(0.0, eps), c, r);
  float scale = 0.26;
  return normalize(vec3(-(hx - h) / eps * scale, -(hy - h) / eps * scale, 1.0));
}

// Background obsidian plate + focused optical caustics cast by the floating glass Pair
vec3 samplePlate(vec2 p) {
  float yGrad = smoothstep(-1.05, 1.05, p.y);
  vec3 col = mix(COL_NIGHT_BOT, COL_NIGHT_TOP, yGrad);

  // Quiet dark-glass corners
  float r2 = dot(p, p);
  col *= mix(1.04, 0.68, smoothstep(0.18, 1.45, r2));

  // Subtle top studio sheen across the obsidian plate
  float topSheen = exp(-pow((p.y - 0.95) * 3.0, 2.0)) * exp(-p.x * p.x * 1.2);
  col += vec3(0.09, 0.08, 0.17) * topSheen * 0.45;

  // Grounded drop shadow beneath the floating glass discs
  vec2 sp = p + vec2(0.0, 0.062);
  float dL = length(sp - C_L) - R;
  float dR = length(sp - C_R) - R;
  float pairShadow = 1.0 - smoothstep(-0.06, 0.20, min(dL, dR));
  col *= (1.0 - 0.58 * pairShadow);

  // Focused optical caustics cast onto the dark obsidian plate
  vec2 caustL = p - (C_L + vec2(-0.04, -0.10));
  vec2 caustR = p - (C_R + vec2( 0.04, -0.10));
  float poolL = exp(-dot(caustL, caustL) * 4.8);
  float poolR = exp(-dot(caustR, caustR) * 4.8);

  // Crisp focused caustic crescent below each curved glass rim
  float ringL = exp(-pow((length(p - (C_L + vec2(-0.015, -0.045))) - R * 0.94) * 9.5, 2.0))
                * smoothstep(0.15, -0.58, p.y);
  float ringR = exp(-pow((length(p - (C_R + vec2( 0.015, -0.045))) - R * 0.94) * 9.5, 2.0))
                * smoothstep(0.15, -0.58, p.y);

  vec2 caustC = (p - vec2(0.0, -0.04)) * vec2(1.45, 0.95);
  float poolC = exp(-dot(caustC, caustC) * 5.8);

  col += COL_VIOLET * (poolL * 0.28 + ringL * 0.22);
  col += COL_TEAL   * (poolR * 0.25 + ringR * 0.20);
  col += COL_LENS_ICE * (poolC * 0.20);

  return col;
}

// Crisp studio environment reflection map (Apple Liquid Glass overhead strip light + subtle lower bounce)
vec3 sampleEnv(vec3 Rdir) {
  vec3 env = vec3(0.025, 0.025, 0.055);

  // Tight overhead linear studio strip reflection (reads as sleek curved glass, not milky blob)
  vec3 keyDir = normalize(vec3(0.0, 0.74, 0.67));
  float keyDot = max(0.0, dot(Rdir, keyDir));
  float strip = smoothstep(0.91, 0.985, keyDot) * 1.15 + pow(keyDot, 36.0) * 0.55;
  env += vec3(0.96, 0.98, 1.0) * strip;

  // Cool top-left / top-right grazing rim lights
  vec3 rimL = normalize(vec3(-0.78, 0.48, 0.40));
  env += mix(COL_VIOLET, vec3(1.0), 0.45) * pow(max(0.0, dot(Rdir, rimL)), 16.0) * 0.60;
  vec3 rimR = normalize(vec3( 0.78, 0.48, 0.40));
  env += mix(COL_TEAL, vec3(1.0), 0.45) * pow(max(0.0, dot(Rdir, rimR)), 16.0) * 0.60;

  // Delicate cool lower-edge internal bounce light
  vec3 bounceDir = normalize(vec3(0.0, -0.82, 0.57));
  env += vec3(0.45, 0.68, 0.95) * pow(max(0.0, dot(Rdir, bounceDir)), 20.0) * 0.36;

  return env;
}

// Render a single carved liquid-glass orb with Snell refraction, prismatic edge dispersion & crisp Fresnel
vec3 shadeGlassOrb(
  vec2 p, vec2 c, float r,
  vec3 pigment, vec3 deepPigment,
  vec3 bgUnder, float edgeAA, float innerLensMask
) {
  vec3 V = vec3(0.0, 0.0, 1.0);
  vec3 N = lensNormal(p, c, r);
  float h = lensHeight(p, c, r);
  float d = length(p - c) / r;

  // Chromatic dispersion via Snell refraction at offset R/G/B IORs
  vec3 refR = refract(-V, N, 1.0 / 1.45);
  vec3 refG = refract(-V, N, 1.0 / 1.52);
  vec3 refB = refract(-V, N, 1.0 / 1.60);

  float refractDepth = 0.28 * h;
  vec3 refracted;
  refracted.r = samplePlate(p + refR.xy * refractDepth).r;
  refracted.g = samplePlate(p + refG.xy * refractDepth).g;
  refracted.b = samplePlate(p + refB.xy * refractDepth).b;

  // Rich translucent optical glass volume (deep jewel saturation -> crisp 3-value hierarchy in grayscale!)
  float radialDepth = smoothstep(0.98, 0.05, d);
  // Subtle directional studio sheen across upper quadrant (not a bright white circle)
  vec2 localP = (p - c) / r;
  float upperSheen = exp(-dot((localP - vec2(c.x * 0.30, 0.38)) * vec2(1.1, 1.45), (localP - vec2(c.x * 0.30, 0.38)) * vec2(1.1, 1.45)) * 2.6);

  vec3 glassBody = mix(deepPigment, pigment, 0.32 + 0.62 * radialDepth);
  glassBody += pigment * upperSheen * 0.28;

  // Soft optical scatter radiating from the bright central vesica lens into the adjacent glass
  float distToCenter = length(p * vec2(1.18, 0.88));
  float centerScatter = exp(-distToCenter * distToCenter * 5.2);
  glassBody += mix(pigment, COL_LENS_ICE, 0.48) * centerScatter * 0.24;

  // Beer-Lambert glass transmission: darker deep glass lets the obsidian plate breathe through cleanly
  vec3 transmitted = refracted * 0.38 + glassBody * 0.78;

  // Signature iOS 26 Liquid Glass prismatic bevel dispersion (narrow, crisp outer band d in 0.86..0.985)
  float bevelBand = smoothstep(0.85, 0.965, d) * (1.0 - smoothstep(0.975, 1.0, d));
  float chromaR = smoothstep(0.84, 0.96, d) * (1.0 - smoothstep(0.955, 0.99, d));
  float chromaB = smoothstep(0.88, 0.98, d) * (1.0 - smoothstep(0.985, 1.0, d));
  vec3 prism = vec3(
    chromaR * (c.x < 0.0 ? 0.85 : 0.30),
    bevelBand * 0.55,
    chromaB * (c.x > 0.0 ? 0.95 : 0.75)
  );
  transmitted += prism * 0.32;

  // Subtle dark internal glass refraction crease right inside the bevel (gives real thick-glass edge!)
  float innerDarkCrease = exp(-pow((d - 0.86) * 14.0, 2.0));
  transmitted *= (1.0 - 0.22 * innerDarkCrease);

  // Physical Schlick Fresnel + tight studio reflections
  float NdotV = max(0.0, dot(N, V));
  float fresnel = 0.04 + 0.96 * pow(1.0 - NdotV, 4.4);
  vec3 reflDir = reflect(-V, N);
  vec3 envRefl = sampleEnv(reflDir);

  // Crisp narrow top specular arc & subtle bottom internal-reflection rim
  float topArc = smoothstep(0.86, 0.975, d) * smoothstep(0.05, 0.85, localP.y);
  float bottomBounce = smoothstep(0.87, 0.978, d) * smoothstep(-0.08, -0.88, localP.y);

  vec3 col = transmitted + envRefl * (0.14 + 0.68 * fresnel);
  col += vec3(0.96, 0.98, 1.0) * topArc * 0.42;
  col += mix(pigment, vec3(0.85, 0.95, 1.0), 0.55) * bottomBounce * 0.34;

  // Razor-crisp 1.5px liquid-glass specular edge lip
  float outerLip = smoothstep(0.962, 0.990, d) * (1.0 - smoothstep(0.992, 1.0, d));
  float lipWeight = 0.25 + 0.75 * smoothstep(-0.65, 0.85, localP.y);
  col += vec3(0.98, 0.99, 1.0) * outerLip * lipWeight * 0.80;

  return mix(bgUnder, col, edgeAA);
}

// Render the central double-convex vesica piscis crystal lens (the ONE bright focal point)
vec3 shadeVesicaLens(vec2 p, vec3 baseCol, float mask) {
  if (mask <= 0.001) return baseCol;

  vec3 nL = lensNormal(p, C_L, R);
  vec3 nR = lensNormal(p, C_R, R);
  vec3 N = normalize(nL + nR + vec3(0.0, 0.0, 0.85));
  vec3 V = vec3(0.0, 0.0, 1.0);

  float dL = length(p - C_L) / R;
  float dR = length(p - C_R) / R;
  float edgeProx = max(dL, dR);

  // Symmetrical optical core centered cleanly at (0.0, 0.04)
  vec2 cp = (p - vec2(0.0, 0.05)) * vec2(1.55, 0.90);
  float coreGlow = exp(-dot(cp, cp) * 2.8);

  // Subtle violet-left to teal-right internal dispersion at the outer edges of the crystal lens
  float lrTint = smoothstep(-0.24, 0.24, p.x);
  vec3 edgeChroma = mix(
    mix(COL_LENS_ICE, COL_VIOLET, 0.24),
    mix(COL_LENS_ICE, COL_TEAL, 0.22),
    lrTint
  );

  // High-luminance frosted crystal glass (strong 3rd value group clearly brighter than the two orbs!)
  vec3 lensCol = mix(edgeChroma * 0.92, vec3(0.99, 0.995, 1.0), 0.40 + 0.58 * coreGlow);

  // Subtle dark optical bevel crease right inside the vesica seam so the lens reads as thick fused glass
  float innerBevel = exp(-pow((edgeProx - 0.925) * 18.0, 2.0));
  lensCol *= (1.0 - 0.09 * innerBevel);

  // Overhead curved crystal reflection
  vec3 reflDir = reflect(-V, N);
  float NdotV = max(0.0, dot(N, V));
  float fresnel = 0.06 + 0.94 * pow(1.0 - NdotV, 3.6);
  lensCol += sampleEnv(reflDir) * (0.10 + 0.30 * fresnel);

  // Razor-crisp bright glass rim along both intersecting vesica arcs
  float seamLip = smoothstep(0.955, 0.992, edgeProx);
  float seamTop = 0.45 + 0.55 * smoothstep(-0.55, 0.70, p.y);
  lensCol += vec3(1.0) * seamLip * seamTop * 0.55;

  return mix(baseCol, lensCol, mask);
}

// ACES-inspired soft highlight rolloff so white speculars stay glossy without harsh clipping
vec3 toneMap(vec3 c) {
  // Keep brand colors rich while compressing >1.0 speculars smoothly
  vec3 x = max(c, 0.0);
  vec3 mapped = (x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14);
  // Blend slight linear preservation in midtones for exact brand hue fidelity
  return mix(clamp(x, 0.0, 1.0), clamp(mapped, 0.0, 1.0), 0.38);
}

void main() {
  // Map UV [0,1] -> [-1,1] with y-up
  vec2 p = v_uv * 2.0 - 1.0;

  // 2x2 subpixel supersampling on top of 2048px canvas for zero-aliasing glass rims
  vec3 acc = vec3(0.0);
  float px = 2.0 / 2048.0;
  vec2 offsets[4] = vec2[4](
    vec2(-0.25, -0.25), vec2(0.25, -0.25),
    vec2(-0.25,  0.25), vec2(0.25,  0.25)
  );

  for (int i = 0; i < 4; i++) {
    vec2 q = p + offsets[i] * px;
    vec3 col = samplePlate(q);

    float dL = length(q - C_L) - R;
    float dR = length(q - C_R) - R;
    float aa = 1.6 * px;

    float maskL = 1.0 - smoothstep(-aa, aa, dL);
    float maskR = 1.0 - smoothstep(-aa, aa, dR);
    float maskOverlap = maskL * maskR;

    // Shade left violet glass orb (outside overlap) and right teal glass orb (outside overlap)
    if (maskL > 0.001) {
      col = shadeGlassOrb(q, C_L, R, COL_VIOLET, COL_VIOLET_DK, col, maskL * (1.0 - maskOverlap), maskOverlap);
    }
    if (maskR > 0.001) {
      col = shadeGlassOrb(q, C_R, R, COL_TEAL, COL_TEAL_DK, col, maskR * (1.0 - maskOverlap), maskOverlap);
    }
    if (maskOverlap > 0.001) {
      col = shadeVesicaLens(q, col, maskOverlap);
    }

    acc += toneMap(col);
  }

  fragColor = vec4(acc * 0.25, 1.0);
}`;

function compile(type, src) {
  const s = gl.createShader(type);
  gl.shaderSource(s, src);
  gl.compileShader(s);
  if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
    throw new Error(gl.getShaderInfoLog(s));
  }
  return s;
}

const prog = gl.createProgram();
gl.attachShader(prog, compile(gl.VERTEX_SHADER, vsSrc));
gl.attachShader(prog, compile(gl.FRAGMENT_SHADER, fsSrc));
gl.linkProgram(prog);
if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
  throw new Error(gl.getProgramInfoLog(prog));
}
gl.useProgram(prog);

const buf = gl.createBuffer();
gl.bindBuffer(gl.ARRAY_BUFFER, buf);
gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1,-1, 1,-1, -1,1, -1,1, 1,-1, 1,1]), gl.STATIC_DRAW);
const loc = gl.getAttribLocation(prog, 'a_pos');
gl.enableVertexAttribArray(loc);
gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);

gl.viewport(0, 0, 2048, 2048);
gl.drawArrays(gl.TRIANGLES, 0, 6);
</script>
</body>
</html>
"""


def render_webgl_icon(html: str, dest: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="glass-shader-") as tmp:
        html_path = Path(tmp) / "shader.html"
        raw_png = Path(tmp) / "raw.png"
        html_path.write_text(html, encoding="utf-8")
        subprocess.run(
            [
                CHROME,
                "--headless=new",
                "--use-gl=angle",
                "--use-angle=metal",
                "--enable-webgl",
                "--ignore-gpu-blocklist",
                "--no-sandbox",
                "--hide-scrollbars",
                "--window-size=1024,1024",
                "--force-device-scale-factor=2",
                f"--screenshot={raw_png}",
                html_path.as_uri(),
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        img = Image.open(raw_png).convert("RGB")
        if img.size != (1024, 1024):
            img = img.resize((1024, 1024), Image.Resampling.LANCZOS)
        img.save(dest, format="PNG", optimize=True)


def squircle_mask(size: int) -> Image.Image:
    mask = Image.new("L", (size, size), 0)
    px = mask.load()
    half = size / 2.0
    n = 5.0
    for y in range(size):
        ny = abs((y + 0.5 - half) / half)
        for x in range(size):
            nx = abs((x + 0.5 - half) / half)
            v = (nx ** n + ny ** n) ** (1.0 / n)
            if v <= 0.992:
                px[x, y] = 255
            elif v < 1.008:
                px[x, y] = int(255 * (1.008 - v) / 0.016)
    return mask


def main() -> None:
    render_webgl_icon(HTML_SHADER, APP_ICON_DEST)
    src = Image.open(APP_ICON_DEST).convert("RGB")
    src.resize((512, 512), Image.Resampling.LANCZOS).save(WEB_ICON_512, format="PNG", optimize=True)
    src.resize((192, 192), Image.Resampling.LANCZOS).save(WEB_ICON_192, format="PNG", optimize=True)
    print("Rendered:", APP_ICON_DEST, WEB_ICON_512, WEB_ICON_192)


if __name__ == "__main__":
    main()
