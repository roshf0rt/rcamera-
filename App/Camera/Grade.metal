#include <metal_stdlib>
using namespace metal;

// One-pass grade, after Lampa's Ironstone shaders: read the camera pixel, sharpen and fringe it, apply
// the manual regulators, apply the preset LUT, add halation and bloom from a blurred highlight mask,
// add film grain. The formulas are mirrored in CameraCore/FilmMath.swift and CameraCore/ToneMath.swift,
// where they are tested.

// Must match `GradeParams` in MetalGrader.swift: scalars only, so both sides lay it out the same way.
struct GradeParams {
    int originX;
    int originY;
    int width;
    int height;
    int mirror;
    int inputKind;      // 0 = RGBA (8-bit, or half float with values above 1), 1 = 10-bit video-range BT.2020 Y'CbCr (Apple Log)
    int chromaShiftX;
    int chromaShiftY;
    int hasLUT;
    float lutScale;
    float lutOffset;
    float grain;
    float grainOffsetX;
    float grainOffsetY;
    float grainScale;
    float halation;
    // Crossfade from the previous preset's LUT: 1 = all previous, 0 = all current.
    int hasPreviousLUT;
    float previousLutScale;
    float previousLutOffset;
    float previousMix;
    // Manual regulators, applied before the LUT. Neutral values change nothing.
    float exposure;
    float highlightStrength;
    float contrast;
    float shadows;
    float midpoint;
    float highlights;
    float fade;
    float shoulderKnee;   // 1 = no roll-off
    float shadowLift;     // dynamic range above HIGH
    float crush;          // dynamic range below HIGH
    float saturation;     // already multiplied by (1 - 0.6 * mute)
    float hueCos;
    float hueSin;
    int hasHue;
    float filmStrength;   // how much of the graded colour shows over the regulated one
    float bloom;
    float sharpness;      // negative softens
    float fringe;         // chromatic aberration, 0...4
    // Viewfinder aids, never set for recordings or photos. Mirrored in CameraCore/ExposureAssist.swift.
    int monochrome;
    int assist;           // 1 zebra, 2 false colour, 4 focus peaking, 8 waveform counts (luma), 16 histogram counts
    int stripePhase;      // moves the zebra stripes from frame to frame
    float zebraLevel;
    float peakThreshold;  // focus peaking: Laplacian of the camera's luma above this lights up
    int waveColumns;
    int waveLevels;
    int waveStepX;        // every waveStepX-th pixel of every waveStepY-th row is counted
    int waveStepY;
    int waveTurn;         // DeviceOrientation.quarterTurns: the columns run across the picture as it is held
    int histBins;         // histogram: red, green, blue and luma counts follow the waveform
    float variance;
    float sampleX;
    float sampleY;
    float logEV;
    float logShadows;
    float logHighlights;
    float flashGain;
};

constant float3 kLuma = float3(0.299, 0.587, 0.114);
constant float3 kHalationTint = float3(1.0, 0.39, 0.1);

constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler linearRepeat(coord::normalized, address::repeat, filter::linear);

static uint2 sourcePoint(uint2 gid, constant GradeParams &p) {
    uint x = p.mirror != 0 ? uint(p.width - 1) - gid.x : gid.x;
    return uint2(p.originX, p.originY) + uint2((float2(x, gid.y) + 0.5f) * float2(p.sampleX, p.sampleY));
}

/// A point inside the crop, offset by `d` and clamped to the crop's edges.
static uint2 offsetPoint(uint2 gid, int2 d, constant GradeParams &p) {
    int x = clamp(int(gid.x) + d.x, 0, p.width - 1);
    int y = clamp(int(gid.y) + d.y, 0, p.height - 1);
    return uint2(uint(x), uint(y));
}

static float3 readSource(texture2d<float, access::read> luma,
                         texture2d<float, access::read> chroma,
                         uint2 point,
                         constant GradeParams &p) {
    if (p.inputKind == 0) {
        return luma.read(point).rgb;
    }
    // 10-bit codes sit in the top bits of 16-bit samples, so unorm * 65535 / 64 is the code.
    const float toCode = 65535.0 / 64.0;
    float y = luma.read(point).r * toCode;
    float2 c = chroma.read(uint2(point.x >> uint(p.chromaShiftX), point.y >> uint(p.chromaShiftY))).rg * toCode;
    float Y = (y - 64.0) / 876.0;
    float Cb = (c.x - 512.0) / 896.0;
    float Cr = (c.y - 512.0) / 896.0;
    return saturate(float3(Y + 1.4746 * Cr, Y - 0.16455 * Cb - 0.57135 * Cr, Y + 1.8814 * Cb));
}

/// The camera pixel at `gid` after sharpness and chromatic aberration.
static float3 readFiltered(texture2d<float, access::read> luma,
                           texture2d<float, access::read> chroma,
                           uint2 gid,
                           constant GradeParams &p) {
    float3 c = readSource(luma, chroma, sourcePoint(gid, p), p);
    if (p.sharpness != 0.0) {
        float3 around = readSource(luma, chroma, sourcePoint(offsetPoint(gid, int2(1, 0), p), p), p)
                      + readSource(luma, chroma, sourcePoint(offsetPoint(gid, int2(-1, 0), p), p), p)
                      + readSource(luma, chroma, sourcePoint(offsetPoint(gid, int2(0, 1), p), p), p)
                      + readSource(luma, chroma, sourcePoint(offsetPoint(gid, int2(0, -1), p), p), p);
        c = max(c + p.sharpness * (c - around * 0.25), 0.0);
    }
    if (p.fringe > 0.0) {
        // Red spreads outwards and blue inwards, more towards the corners.
        float2 centred = (float2(gid) + 0.5) / float2(float(p.width), float(p.height)) - 0.5;
        int2 shift = int2(round(centred * p.fringe * 4.0));
        float red = readSource(luma, chroma, sourcePoint(offsetPoint(gid, shift, p), p), p).r;
        float blue = readSource(luma, chroma, sourcePoint(offsetPoint(gid, -shift, p), p), p).b;
        c = float3(red, c.g, blue);
    }
    return c;
}

static float toneRegion(float x, constant GradeParams &p) {
    float inverse = 1.0 - x;
    return x + 0.15 * (p.shadows * inverse * inverse + p.midpoint * 4.0 * x * inverse + p.highlights * x * x);
}

/// `DynamicRangeCurve.apply`: lift the shadows, roll everything above the knee (headroom included)
/// softly under white, or bend towards an S-curve.
static float dynamicRange(float x, constant GradeParams &p) {
    float t = saturate(x);
    float inverse = 1.0 - t;
    x += p.shadowLift * t * inverse * inverse * inverse;
    if (p.shoulderKnee < 1.0 && x > p.shoulderKnee) {
        float span = 1.0 - p.shoulderKnee;
        x = p.shoulderKnee + span * (1.0 - exp(-(x - p.shoulderKnee) / span));
    }
    if (p.crush > 0.0) {
        float u = saturate(x);
        x += p.crush * (u * u * (3.0 - 2.0 * u) - x);
    }
    return x;
}

// Apple Log 1 and 2 have the same transfer function. Apply a single gain
// to the three linear channels so the exposure does not shift chromaticity.
static float3 sourceLight(float3 code, constant GradeParams &p) {
    if (p.logEV == 0.0f && p.logShadows == 0.0f && p.logHighlights == 0.0f) return code;
    float level = dot(code, float3(0.2627f, 0.6780f, 0.0593f));
    float stops = p.logEV + p.logShadows * (1.0f - smoothstep(0.20f, 0.49f, level))
                          + p.logHighlights * smoothstep(0.49f, 0.82f, level);
    constexpr float r0 = -0.05641088f, rt = 0.01f, c = 47.28711236f;
    constexpr float beta = 0.00964052f, g = 0.08550479f, d = 0.69336945f;
    float3 scene = select(sqrt(max(code, float3(0.0f)) / c) + r0,
                          exp2((code - d) / g) - beta, code >= c * (rt-r0) * (rt-r0));
    scene = max(scene * exp2(stops), float3(r0));
    return saturate(select(c * (scene - r0) * (scene - r0),
                           g * log2(max(scene + beta, float3(1e-8f))) + d, scene >= rt));
}

/// The manual regulators, in the order `ToneMath.regulate` runs them.
static float3 regulate(float3 c, constant GradeParams &p) {
    // A single factor preserves RGB ratios. White and extended highlights
    // are untouched, so lifting the background doesn't clip the flash-lit face.
    if (p.flashGain > 1.0f) {
        float peak = saturate(max(c.r, max(c.g, c.b)));
        c *= p.flashGain / (1.0f + (p.flashGain - 1.0f) * peak);
    }
    c = sourceLight(c, p) * p.exposure;
    c = float3(toneRegion(c.r, p), toneRegion(c.g, p), toneRegion(c.b, p));
    c = (c - 0.5) * p.contrast + 0.5;
    c = c * (1.0 - 0.25 * p.fade) + 0.12 * p.fade;
    c = float3(dynamicRange(c.r, p), dynamicRange(c.g, p), dynamicRange(c.b, p));
    float y = dot(c, kLuma);
    c = y + (c - y) * p.saturation;
    if (p.hasHue != 0) {
        float Y = dot(c, float3(0.299, 0.587, 0.114));
        float I = dot(c, float3(0.596, -0.274, -0.322));
        float Q = dot(c, float3(0.211, -0.523, 0.312));
        float rotatedI = I * p.hueCos - Q * p.hueSin;
        float rotatedQ = I * p.hueSin + Q * p.hueCos;
        c = float3(Y + 0.956 * rotatedI + 0.621 * rotatedQ,
                   Y - 0.272 * rotatedI - 0.647 * rotatedQ,
                   Y - 1.106 * rotatedI + 1.703 * rotatedQ);
    }
    return saturate(c);
}

static float3 applyLUT(float3 color, texture3d<float> lut, constant GradeParams &p) {
    if (p.hasLUT == 0) {
        return color;
    }
    float3 coordinate = saturate(color) * p.lutScale + p.lutOffset;
    return lut.sample(linearClamp, coordinate).rgb;
}

// HighlightCurve.apply in CameraCore. Limit the shift before any channel clips.
static float3 applyHighlights(float3 rgb, float strength) {
    if (strength == 0.0) return rgb;
    float t = saturate((dot(rgb, kLuma) - 0.35) / 0.65);
    float delta = strength * 0.65 * t * t * (1.0 - t);
    return rgb + clamp(delta, -min(rgb.r, min(rgb.g, rgb.b)), 1.0 - max(rgb.r, max(rgb.g, rgb.b)));
}

// Build one display LUT for the chosen look. See EditorGrade.swift for the CPU reference.
struct EditorParams {
    float slope;
    float pivot;
    float shadows;
    float highlights;
    float blackPoint;
    float variance;
    float saturation;
    float neutralSize;
};

static float3 editorLab(float3 c) {
    float3 rgb = select(c / 12.92f, pow((c + 0.055f) / 1.055f, float3(2.4f)), c > 0.04045f);
    float3 lms = float3(dot(rgb, float3(0.41222147, 0.53633254, 0.05144599)),
                        dot(rgb, float3(0.21190350, 0.68069955, 0.10739696)),
                        dot(rgb, float3(0.08830246, 0.28171884, 0.62997870)));
    lms = pow(max(lms, float3(0.0)), float3(1.0f / 3.0f));
    return float3(dot(lms, float3(0.21045426, 0.79361779, -0.00407205)),
                  dot(lms, float3(1.97799850, -2.42859221, 0.45059371)),
                  dot(lms, float3(0.02590404, 0.78277177, -0.80867577)));
}

static float3 editorLinear(float l, float2 ab) {
    float3 lms = l + float3(dot(ab, float2(0.39633778, 0.21580376)),
                            dot(ab, float2(-0.10556135, -0.06385417)),
                            dot(ab, float2(-0.08948418, -1.29148555)));
    lms = lms * lms * lms;
    return float3(dot(lms, float3(4.07674166, -3.30771159, 0.23096993)),
                  dot(lms, float3(-1.26843800, 2.60975740, -0.34131940)),
                  dot(lms, float3(-0.00419609, -0.70341861, 1.70761470)));
}

static float3 editorRGB(float3 rgb, EditorParams e) {
    float3 lab = editorLab(saturate(rgb));
    float d = lab.x - e.pivot;
    float span = d < 0.0 ? e.pivot : 1.0 - e.pivot;
    float x = e.pivot + d * e.slope / (1.0 + (e.slope - 1.0) * abs(d) / span);
    float y = x + 0.9 * x * (1.0 - x) * mix(e.shadows, e.highlights, x);
    float l = saturate(y - 0.12 * e.blackPoint * (1.0 - y) * (1.0 - y));
    float2 ab = lab.yz * e.saturation;
    float c = length(lab.yz);
    if (e.variance != 0.0 && c > 0.002 && e.saturation > 0.0) {
        float h = atan2(lab.z, lab.y);
        float vivid = smoothstep(0.10f, 0.18f, c);
        float skin = (1.0f - vivid) * smoothstep(0.966f, 0.997f, cos(h - 0.70f));
        float weight = smoothstep(0.002f, 0.017f, c) * (1.0f - 0.95f * skin);
        float k = 0.84f * e.variance * (1.55f - 0.55f * abs(e.variance)) * weight;
        float phase = 6.0f * (h - 0.436332313f + 0.13962634f * vivid);
        h += atan2(k * sin(phase), 1.0f - k * cos(phase)) / 3.0f;
        ab = c * e.saturation * float2(cos(h), sin(h));
    }
    float3 outRGB = editorLinear(l, ab);
    if (any(outRGB < -0.000001f) || any(outRGB > 1.000001f)) {
        float low = 0.0, high = 1.0;
        for (int i = 0; i < 8; ++i) {
            float t = (low + high) * 0.5;
            float3 candidate = editorLinear(l, ab * t);
            if (all(candidate >= 0.0f) && all(candidate <= 1.0f)) low = t;
            else high = t;
        }
        outRGB = editorLinear(l, ab * low);
    }
    outRGB = saturate(outRGB);
    return select(outRGB * 12.92f, 1.055f * pow(outRGB, float3(1.0f / 2.4f)) - 0.055f, outRGB > 0.0031308f);
}

kernel void buildEditorLUT(texture3d<float> lut [[texture(0)]],
                           texture3d<float, access::write> result [[texture(1)]],
                           constant GradeParams &p [[buffer(0)]],
                           texture3d<float> neutral [[texture(2)]],
                           constant EditorParams &e [[buffer(1)]],
                           uint3 gid [[thread_position_in_grid]]) {
    if (any(gid >= uint3(result.get_width()))) return;
    float3 inputRGB = float3(gid) / float(result.get_width() - 1);
    float3 base = inputRGB;
    if (e.neutralSize > 0.0f) {
        base = neutral.sample(linearClamp, (inputRGB * (e.neutralSize - 1.0f) + 0.5f) / e.neutralSize).rgb;
    }
    float3 mapped = mix(base, applyLUT(inputRGB, lut, p), p.filmStrength);
    result.write(float4(editorRGB(applyHighlights(mapped, p.highlightStrength), e), 1.0), gid);
}

/// Regulators, then the LUT, blended by film strength.
static float3 gradeColor(float3 source, texture3d<float> lut, constant GradeParams &p) {
    float3 regulated = regulate(source, p);
    float3 graded = applyLUT(regulated, lut, p);
    float3 result = applyHighlights(mix(regulated, graded, p.filmStrength), p.highlightStrength);
    if (p.variance != 0.0f && p.monochrome == 0) {
        EditorParams hue = {1.0f, 0.5f, 0.0f, 0.0f, 0.0f, p.variance, 1.0f, 0.0f};
        result = editorRGB(result, hue);
    }
    return result;
}

/// Highlight mask at reduced size. Each thread samples the graded color at the middle of its block.
kernel void halationMask(texture2d<float, access::read> luma [[texture(0)]],
                         texture2d<float, access::read> chroma [[texture(1)]],
                         texture3d<float> lut [[texture(2)]],
                         texture2d<float, access::write> mask [[texture(3)]],
                         constant GradeParams &p [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    uint maskWidth = mask.get_width();
    uint maskHeight = mask.get_height();
    if (gid.x >= maskWidth || gid.y >= maskHeight) {
        return;
    }
    uint2 outputPoint = uint2(min(uint((float(gid.x) + 0.5) * float(p.width) / float(maskWidth)), uint(p.width - 1)),
                              min(uint((float(gid.y) + 0.5) * float(p.height) / float(maskHeight)), uint(p.height - 1)));
    float3 color = gradeColor(readSource(luma, chroma, sourcePoint(outputPoint, p), p), lut, p);
    float t = saturate((dot(color, kLuma) - 0.55) / 0.45);
    float k = saturate(7.5 * t);
    float m = k * k * (3.0 - 2.0 * k) * t * t;
    // Bloom has a softer knee than the red halo, including compressed highlights.
    float bright = max(color.r, max(color.g, color.b));
    float glow = smoothstep(0.35f, 0.9f, mix(dot(color, kLuma), bright, 0.25f));
    mask.write(float4(m, glow, 0.0, 1.0), gid);
}

/// `ExposureAssist.falseColor`: exposure bands in colour, everything else in grey.
static float3 falseColor(float y) {
    if (y < 0.025) return float3(0.55, 0.1, 0.85);
    if (y < 0.10) return float3(0.1, 0.35, 1.0);
    if (y >= 0.42 && y < 0.50) return float3(0.2, 0.85, 0.3);
    if (y >= 0.60 && y < 0.68) return float3(1.0, 0.55, 0.7);
    if (y >= 0.985) return float3(1.0, 0.15, 0.1);
    if (y >= 0.93) return float3(1.0, 0.9, 0.1);
    return float3(y * 0.85);
}

/// How sharp the camera's picture is at `gid`: the Laplacian of its luma, larger on in-focus edges.
static float focusEdge(texture2d<float, access::read> luma,
                       texture2d<float, access::read> chroma,
                       uint2 gid,
                       constant GradeParams &p) {
    float centre = dot(readSource(luma, chroma, sourcePoint(gid, p), p), kLuma);
    float around = dot(readSource(luma, chroma, sourcePoint(offsetPoint(gid, int2(1, 0), p), p), p), kLuma)
                 + dot(readSource(luma, chroma, sourcePoint(offsetPoint(gid, int2(-1, 0), p), p), p), kLuma)
                 + dot(readSource(luma, chroma, sourcePoint(offsetPoint(gid, int2(0, 1), p), p), p), kLuma)
                 + dot(readSource(luma, chroma, sourcePoint(offsetPoint(gid, int2(0, -1), p), p), p), kLuma);
    return abs(4.0 * centre - around);
}

kernel void grade(texture2d<float, access::read> luma [[texture(0)]],
                  texture2d<float, access::read> chroma [[texture(1)]],
                  texture3d<float> lut [[texture(2)]],
                  texture2d<float> glow [[texture(3)]],
                  texture2d<float> grain [[texture(4)]],
                  texture2d<float, access::write> destination [[texture(5)]],
                  texture3d<float> previousLUT [[texture(6)]],
                  constant GradeParams &p [[buffer(0)]],
                  device atomic_uint *wave [[buffer(1)]],
                  uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= uint(p.width) || gid.y >= uint(p.height)) {
        return;
    }
    float3 source = readFiltered(luma, chroma, gid, p);
    float3 color = gradeColor(source, lut, p);
    if (p.previousMix > 0.0) {
        float3 previous = regulate(source, p);
        if (p.hasPreviousLUT != 0) {
            float3 coordinate = saturate(previous) * p.previousLutScale + p.previousLutOffset;
            previous = previousLUT.sample(linearClamp, coordinate).rgb;
        }
        color = mix(color, previous, p.previousMix);
    }

    float2 uv = (float2(gid) + 0.5) / float2(float(p.width), float(p.height));

    // The scopes count the graded picture before halation and grain, so film noise does not smear them.
    // Mirrored in CameraCore/ExposureAssist.swift (Waveform.measure, Waveform.column, Histogram.measure).
    if ((p.assist & 24) != 0 && gid.x % uint(p.waveStepX) == 0 && gid.y % uint(p.waveStepY) == 0) {
        float luminance = saturate(dot(color, kLuma));
        if ((p.assist & 8) != 0) {
            float across = p.waveTurn == 1 ? uv.y : (p.waveTurn == -1 ? 1.0 - uv.y : uv.x);
            uint column = min(uint(across * float(p.waveColumns)), uint(p.waveColumns - 1));
            uint level = min(uint(luminance * float(p.waveLevels)), uint(p.waveLevels - 1));
            atomic_fetch_add_explicit(&wave[column * uint(p.waveLevels) + level], 1u, memory_order_relaxed);
        }
        if ((p.assist & 16) != 0) {
            uint bins = uint(p.histBins);
            uint first = uint(p.waveColumns) * uint(p.waveLevels);
            float3 counted = saturate(color) * float(bins);
            uint top = bins - 1u;
            atomic_fetch_add_explicit(&wave[first + min(uint(counted.r), top)], 1u, memory_order_relaxed);
            atomic_fetch_add_explicit(&wave[first + bins + min(uint(counted.g), top)], 1u, memory_order_relaxed);
            atomic_fetch_add_explicit(&wave[first + 2u * bins + min(uint(counted.b), top)], 1u, memory_order_relaxed);
            atomic_fetch_add_explicit(&wave[first + 3u * bins + min(uint(luminance * float(bins)), top)], 1u, memory_order_relaxed);
        }
    }

    if (p.halation > 0.0) {
        float m = glow.sample(linearClamp, uv).r;
        float amount = p.halation * saturate(0.77 - dot(color, kLuma)) * m;
        color = saturate(color * (1.0 - amount) + amount * kHalationTint);
    }

    if (p.bloom > 0.0) {
        float amount = p.bloom * glow.sample(linearClamp, uv).g;
        color = saturate(color + (1.0f - color) * (1.0f - exp2(-1.6f * amount)));
    }

    if (p.grain > 0.0) {
        float2 size = float2(float(grain.get_width()), float(grain.get_height())) * p.grainScale;
        float2 grainUV = (float2(gid) + float2(p.grainOffsetX, p.grainOffsetY)) / size;
        float noise = grain.sample(linearRepeat, grainUV).r - 0.5;
        float y = dot(color, kLuma);
        float weight = y > 0.5 ? 1.12 - y : y + 0.18;
        color = saturate(color + p.grain * weight * noise);
    }

    // A red photochemical halo must not tint a monochrome print.
    if (p.monochrome != 0) color = float3(dot(color, kLuma));
    if (p.assist != 0) {
        float y = dot(color, kLuma);
        if ((p.assist & 2) != 0) {
            color = falseColor(y);
        }
        if ((p.assist & 1) != 0 && y >= p.zebraLevel && ((int(gid.x) + int(gid.y) + p.stripePhase) / 8) % 2 == 0) {
            color = mix(color, float3(0.0), 0.75);
        }
        if ((p.assist & 4) != 0) {
            float edge = focusEdge(luma, chroma, gid, p);
            float k = smoothstep(p.peakThreshold, p.peakThreshold * 2.0, edge);
            color = mix(color, float3(1.0, 0.18, 0.12), k);
        }
    }

    destination.write(float4(color, 1.0), gid);
}
