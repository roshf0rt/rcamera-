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
    float temp;
    float tint;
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
    int assist;           // 1 zebra, 2 false colour, 4 focus peaking, 8 waveform counts (luma), 16 histogram counts
    int stripePhase;      // moves the zebra stripes from frame to frame
    float zebraLevel;
    float peakThreshold;  // focus peaking: Laplacian of the camera's luma above this lights up
    int waveColumns;
    int waveLevels;
    int waveStepX;        // every waveStepX-th pixel of every waveStepY-th row is counted
    int waveStepY;
    int waveTurn;         // DeviceOrientation.quarterTurns: the columns run across the picture as it is held
    int histBins;         // histogram: red, green, blue and luma counts of this many bins follow the waveform's
    // Overlay layer 0 (`PresetOverlay`): blend 0 = none, 1 normal, 2 screen, 3 multiply, 4 overlay, 5 soft light, 6 add.
    int ov0Blend;
    int ov0Tile;      // 1: texture coordinate = pixel * scale + offset, repeating
    int ov0Rotate;    // 1: texture is turned a quarter to match the frame
    float ov0Opacity;
    float ov0ScaleX;
    float ov0ScaleY;
    float ov0OffsetX;
    float ov0OffsetY;
    // Overlay layer 1 (`PresetOverlay`): blend 0 = none, 1 normal, 2 screen, 3 multiply, 4 overlay, 5 soft light, 6 add.
    int ov1Blend;
    int ov1Tile;      // 1: texture coordinate = pixel * scale + offset, repeating
    int ov1Rotate;    // 1: texture is turned a quarter to match the frame
    float ov1Opacity;
    float ov1ScaleX;
    float ov1ScaleY;
    float ov1OffsetX;
    float ov1OffsetY;
    // Overlay layer 2 (`PresetOverlay`): blend 0 = none, 1 normal, 2 screen, 3 multiply, 4 overlay, 5 soft light, 6 add.
    int ov2Blend;
    int ov2Tile;      // 1: texture coordinate = pixel * scale + offset, repeating
    int ov2Rotate;    // 1: texture is turned a quarter to match the frame
    float ov2Opacity;
    float ov2ScaleX;
    float ov2ScaleY;
    float ov2OffsetX;
    float ov2OffsetY;
    // After the LUT, mirrored in CameraCore/ColorMix.swift (ColorMixMath).
    int hasColorMix;        // 1: the 24 values in the colorMix buffer apply
    float vibrance;         // 0 = off
    int hasRolloff;
    float rolloffThreshold;
    float sourceStepX;
    float sourceStepY;
};

constant float3 kLuma = float3(0.299, 0.587, 0.114);
constant float3 kHalationTint = float3(1.0, 0.39, 0.1);

constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler linearRepeat(coord::normalized, address::repeat, filter::linear);

static uint2 sourcePoint(uint2 gid, constant GradeParams &p) {
    uint x = p.mirror != 0 ? uint(p.width - 1) - gid.x : gid.x;
    uint sourceX = uint((float(x) + 0.5) * p.sourceStepX);
    uint sourceY = uint((float(gid.y) + 0.5) * p.sourceStepY);
    return uint2(uint(p.originX) + sourceX, uint(p.originY) + sourceY);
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

/// The manual regulators, in the order `ToneMath.regulate` runs them.
static float3 regulate(float3 c, constant GradeParams &p) {
    c *= p.exposure;
    c.r += 0.06 * p.temp + 0.02 * p.tint;
    c.g -= 0.04 * p.tint;
    c.b += -0.06 * p.temp + 0.02 * p.tint;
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

/// Regulators, then the LUT, blended by film strength.
static float3 gradeColor(float3 source, texture3d<float> lut, constant GradeParams &p) {
    float3 regulated = regulate(source, p);
    float3 graded = applyLUT(regulated, lut, p);
    return mix(regulated, graded, p.filmStrength);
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
    mask.write(float4(m, m, m, 1.0), gid);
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

// Mirrors `PresetOverlay.Blend`. `o` is the overlay texel (alpha from PNGs), `amount` its opacity.
static float3 blendOverlay(float3 c, float4 o, int mode, float amount) {
    float3 t = o.rgb;
    float3 r;
    switch (mode) {
        case 1: r = t; break;
        case 2: r = 1.0 - (1.0 - c) * (1.0 - t); break;
        case 3: r = c * t; break;
        case 4: r = select(1.0 - 2.0 * (1.0 - c) * (1.0 - t), 2.0 * c * t, c < 0.5); break;
        case 5: r = (1.0 - 2.0 * t) * c * c + 2.0 * t * c; break;
        case 6: r = min(c + t, 1.0); break;
        default: return c;
    }
    return saturate(mix(c, r, amount * o.a));
}

// Colour mixer: hue, light and saturation per band, by the pixel's own hue. Mirrors ColorMixMath.mix.
constant float kBandHues[8] = {0.0, 30.0 / 360.0, 60.0 / 360.0, 120.0 / 360.0, 180.0 / 360.0, 240.0 / 360.0, 270.0 / 360.0, 300.0 / 360.0};

static float bandCurve(constant float *values, float h) {
    for (int i = 0; i < 7; i++) {
        float a = kBandHues[i];
        float b = kBandHues[i + 1];
        if (h >= a && h <= b) {
            float t = (h - a) / (b - a);
            return mix(values[i], values[i + 1], t * t * (3.0 - 2.0 * t));
        }
    }
    float last = kBandHues[7];
    float wrapped = h < kBandHues[0] ? h + 1.0 : h;
    float t = (wrapped - last) / (kBandHues[0] + 1.0 - last);
    return mix(values[7], values[0], t * t * (3.0 - 2.0 * t));
}

static float3 colorMixer(float3 input, constant float *m) {
    const float eps = 1.000000013351432e-10;
    float3 c = saturate(input);
    float4 p = c.g >= c.b ? float4(c.g, c.b, 0.0, -1.0 / 3.0) : float4(c.b, c.g, -1.0, 2.0 / 3.0);
    float4 q = c.r >= p.x ? float4(c.r, p.y, p.z, p.x) : float4(p.x, p.y, p.w, c.r);
    float delta = q.x - min(q.w, q.y);
    float h0 = abs(q.z + (q.w - q.y) / (6.0 * delta + eps));
    float s0 = delta / (q.x + eps);
    float v0 = q.x;

    float h = bandCurve(m, h0);
    float s = bandCurve(m + 8, h0);
    float l = bandCurve(m + 16, h0);

    if (h != 0.0) {
        float shifted = h0 + clamp(h, -1.0 / 12.0, 1.0 / 12.0);
        if (shifted < 0.0) {
            shifted += 1.0;
        } else if (shifted > 1.0) {
            shifted -= 1.0;
        }
        float3 wheel = saturate(abs(fract(shifted + float3(1.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0) - 1.0);
        c = v0 * mix(float3(1.0), wheel, s0);
    }

    float v1 = clamp((1.0 + s0 * l) * v0, -1.0, 1.0);
    float ql = v0 == 0.0 ? v1 : (v1 - v0) / v0;
    if (ql != 0.0) {
        float z = 1.0449999570846558 * ql;
        float e = z >= 0.0 ? 1.0 + abs(z) : 1.0 / (1.0 + abs(z));
        float3 lit = 1.0 - pow(max(1.0 - c, float3(0.0)), float3(e));
        c = select(lit, float3(1.0), abs(1.0 - c) < 9.999999747378752e-6);
    }

    float s1 = clamp(s0 * (1.0 + s), -1.0, 1.0);
    float qs = s0 == 0.0 ? s1 : (s1 - s0) / s0;
    if (qs > 0.0) {
        float y = dot(c, float3(0.2126, 0.7152, 0.0722));
        float k = 1.0 + (1.0 - max(c.r, max(c.g, c.b)) + min(c.r, min(c.g, c.b))) * qs;
        c = mix(float3(y), c, k);
    } else if (qs < 0.0) {
        float t = sqrt(saturate(-qs));
        float y = dot(c, float3(0.299, 0.587, 0.114));
        c = mix(c, float3(y), t);
    }
    return c;
}

/// Mirrors ColorMixMath.vibrance.
static float3 vibrance(float3 c, float amount) {
    float y = dot(c, float3(0.2126, 0.7152, 0.0722));
    float t = 1.0 + (1.0 - max(c.r, max(c.g, c.b)) + min(c.r, min(c.g, c.b))) * amount;
    return mix(float3(y), c, t);
}

/// Mirrors ColorMixMath.rollOff.
static float3 rollOff(float3 input, float threshold) {
    float3 c = input;
    float lowest = min(c.r, min(c.g, c.b));
    if (lowest < 0.0) {
        float y = max(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0);
        float denominator = y - lowest;
        float scale = denominator > 0.0 ? y / denominator : 0.0;
        c = max(y + scale * (c - y), float3(0.0));
    }
    float top = max(c.r, max(c.g, c.b));
    if (top <= threshold) {
        return c;
    }
    float headroom = 1.0 - threshold;
    float over = top - threshold;
    float compressed = threshold + over * headroom / (over + headroom);
    return saturate(c * (compressed / top));
}

static float3 applyOverlay(float3 c, texture2d<float> tex, uint2 gid, float2 uv,
                           int mode, int tile, int rotate, float amount, float2 scale, float2 offset) {
    if (mode == 0 || amount <= 0.0) {
        return c;
    }
    float4 o;
    if (tile != 0) {
        o = tex.sample(linearRepeat, float2(gid) * scale + offset);
    } else {
        float2 a = uv * scale + offset;
        if (rotate != 0) {
            a = float2(a.y, 1.0 - a.x);
        }
        o = tex.sample(linearClamp, a);
    }
    return blendOverlay(c, o, mode, amount);
}

kernel void grade(texture2d<float, access::read> luma [[texture(0)]],
                  texture2d<float, access::read> chroma [[texture(1)]],
                  texture3d<float> lut [[texture(2)]],
                  texture2d<float> glow [[texture(3)]],
                  texture2d<float> grain [[texture(4)]],
                  texture2d<float, access::write> destination [[texture(5)]],
                  texture3d<float> previousLUT [[texture(6)]],
                  texture2d<float> overlay0 [[texture(7)]],
                  texture2d<float> overlay1 [[texture(8)]],
                  texture2d<float> overlay2 [[texture(9)]],
                  constant GradeParams &p [[buffer(0)]],
                  device atomic_uint *wave [[buffer(1)]],
                  constant float *colorMix [[buffer(2)]],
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

    // Colour mixer, vibrance and roll-off act on the graded colour, before the scopes, halation and grain.
    if (p.hasColorMix != 0 || p.vibrance != 0.0 || p.hasRolloff != 0) {
        if (p.hasColorMix != 0) {
            color = colorMixer(color, colorMix);
        }
        if (p.vibrance != 0.0) {
            color = vibrance(color, p.vibrance);
        }
        if (p.hasRolloff != 0) {
            color = rollOff(color, p.rolloffThreshold);
        }
        color = saturate(color);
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
        // Screen-style glow from the same highlight mask, so bright areas bleed a little.
        float g = glow.sample(linearClamp, uv).r;
        color = saturate(color + p.bloom * 0.35 * g * (1.0 - color));
    }

    if (p.grain > 0.0) {
        float2 size = float2(float(grain.get_width()), float(grain.get_height())) * p.grainScale;
        float2 grainUV = (float2(gid) + float2(p.grainOffsetX, p.grainOffsetY)) / size;
        float noise = grain.sample(linearRepeat, grainUV).r - 0.5;
        float y = dot(color, kLuma);
        float weight = y > 0.5 ? 1.12 - y : y + 0.18;
        color = saturate(color + p.grain * weight * noise);
    }

    color = applyOverlay(color, overlay0, gid, uv, p.ov0Blend, p.ov0Tile, p.ov0Rotate, p.ov0Opacity,
                         float2(p.ov0ScaleX, p.ov0ScaleY), float2(p.ov0OffsetX, p.ov0OffsetY));
    color = applyOverlay(color, overlay1, gid, uv, p.ov1Blend, p.ov1Tile, p.ov1Rotate, p.ov1Opacity,
                         float2(p.ov1ScaleX, p.ov1ScaleY), float2(p.ov1OffsetX, p.ov1OffsetY));
    color = applyOverlay(color, overlay2, gid, uv, p.ov2Blend, p.ov2Tile, p.ov2Rotate, p.ov2Opacity,
                         float2(p.ov2ScaleX, p.ov2ScaleY), float2(p.ov2OffsetX, p.ov2OffsetY));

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
