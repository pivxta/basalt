import passes.fullscreen;
import lib.render_target;

[[vk::push_constant]] ConstantBuffer<TonemappingConstants, ScalarDataLayout> Constants;

enum TonemappingKind: uint {
    Agx,
    Reinhard,
    ReinhardLuminance,
    PbrNeutral,
    Clamp
}

struct AgxLook {
    float3 slope;
    float3 offset;
    float3 power;
    float  saturation;
}

struct TonemappingConstants {
    BindlessRenderTarget2D inputTarget;
    TonemappingKind kind;
    AgxLook agxLook;
    float reinhardK;
    float exposure;
    bool encodeSrgb;
    bool ditherEnabled;
    float ditherLevels;
}

public float4 TonemapFragment(FullscreenOutput input) {
    let pixel = uint2(input.clipPosition.xy);
    var inputColor = Sanitize(
        Constants
            .inputTarget
            .GetResource()
            .Load(int3(pixel, 0)).rgb
    );

    var outputColor = float3(0.0);
    switch (Constants.kind) {
    case TonemappingKind.Agx:
        outputColor = AgxTonemap(Constants.exposure * inputColor, Constants.agxLook);
        break;
    case TonemappingKind.Reinhard:
        outputColor = ReinhardTonemap(
            Constants.exposure * inputColor, 
            Constants.reinhardK
        );
        break;
    case TonemappingKind.ReinhardLuminance:
        outputColor = ReinhardLuminanceTonemap(
            Constants.exposure * inputColor, 
            Constants.reinhardK
        );
        break;
    case TonemappingKind.PbrNeutral:
        outputColor = PbrNeutralTonemap(Constants.exposure * inputColor);
        break;
    case TonemappingKind.Clamp:
        outputColor = ClampTonemap(Constants.exposure * inputColor);
        break;
    }

    if (Constants.encodeSrgb) {
        outputColor = LinearToSrgb(outputColor);
        if (Constants.ditherEnabled) {
            outputColor = DitherEncoded(outputColor, pixel, Constants.ditherLevels);
        }
    } else if (Constants.ditherEnabled) {
        outputColor = DitherLinear(outputColor, pixel, Constants.ditherLevels);
    }

    return float4(outputColor, 1.0);
}

float3 Sanitize(float3 color) {
    return min(select(color > 0.0, color, 0.0), 65504.0);
}

float3 DitherNoise(uint2 pixel) {
    let phase = pixel.x * R2_ALPHA_FIXED.x + pixel.y * R2_ALPHA_FIXED.y;
    let bits = phase + DITHER_CHANNEL_PHASES;
    let u = float3(bits >> 8) * (1.0 / 16777216.0);
    let t = 2.0 * u - 1.0;
    return sign(t) * (1.0 - sqrt(1.0 - abs(t)));
}

static const uint2 R2_ALPHA_FIXED = uint2(0xC13FA9A9u, 0x91E10DA5u);
static const uint3 DITHER_CHANNEL_PHASES = uint3(0u, 0x55555555u, 0xAAAAAAAAu);

float3 DitherEncoded(float3 encoded, uint2 pixel, float levels) {
    let fade = saturate(min(encoded, 1.0 - encoded) * levels);
    return encoded + fade * DitherNoise(pixel) / levels;
}

float3 DitherLinear(float3 linearColor, uint2 pixel, float levels) {
    let encoded = LinearToSrgb(linearColor);
    return SrgbToLinear(DitherEncoded(encoded, pixel, levels));
}

float3 SrgbToLinear(float3 srgbColor) {
    let low = srgbColor / 12.92;
    let high = pow((srgbColor + 0.055) / 1.055, 2.4);
    return select(srgbColor <= 0.04045, low, high);
}

float3 LinearToSrgb(float3 linearColor) {
    let color = saturate(linearColor);
    let low = color * 12.92;
    let high = 1.055 * pow(color, 1.0 / 2.4) - 0.055;
    return select(color <= 0.0031308, low, high);
}

float3 PbrNeutralTonemap(float3 inputColor) {
    let x = min(inputColor.r, min(inputColor.g, inputColor.b));
    let offset = select(x < 0.08, x - 6.25 * x * x, 0.04);
    let color = inputColor - offset;

    let peak = max(color.r, max(color.g, color.b));
    if (peak < PBR_NEUTRAL_START_COMPRESSION) {
        return color;
    }

    let d = 1.0 - PBR_NEUTRAL_START_COMPRESSION;
    let newPeak = 1.0 - d * d / (peak + d - PBR_NEUTRAL_START_COMPRESSION);
    let compressed = color * (newPeak / peak);

    let g = 1.0 - 1.0 / (PBR_NEUTRAL_DESATURATION * (peak - newPeak) + 1.0);
    return lerp(compressed, float3(newPeak), g);
}

static const float PBR_NEUTRAL_START_COMPRESSION = 0.8 - 0.04;
static const float PBR_NEUTRAL_DESATURATION = 0.15;

float3 ReinhardTonemap(float3 inputColor, float k) {
    return saturate(inputColor * (1 + inputColor * k) / (1 + inputColor));
}

float3 ReinhardLuminanceTonemap(float3 inputColor, float k) {
    let l = dot(inputColor, float3(0.2126, 0.7152, 0.0722));
    let lPrime = l * (1 + l * k) / (1 + l);
    return saturate(inputColor * (lPrime / max(l, 1e-6)));
}

float3 ClampTonemap(float3 inputColor) {
    return saturate(inputColor);
}

float3 AgxTonemap(float3 inputColor, AgxLook look) {
    var value = mul(inputColor, mul(REC709_TO_REC2020, AGX_INSET_MATRIX));
    value = clamp(log2(max(value, 1e-6f)), AGX_MIN_EV, AGX_MAX_EV);
    value = (value - AGX_MIN_EV) / (AGX_MAX_EV - AGX_MIN_EV);
    value = AgxSigmoidPolynomial(value);

    let luma = dot(value, float3(0.2126, 0.7152, 0.0722));
    value = pow(max(value * look.slope + look.offset, 0), look.power);
    value = luma + look.saturation * (value - luma);
    value = mul(value, AGX_OUTSET_MATRIX);
    value = pow(max(value, 0), 2.2);
    value = mul(value, REC2020_TO_REC709);

    return saturate(value);
}

float3 AgxSigmoidPolynomial(float3 x) {
    let x2 = x * x;
    let x4 = x2 * x2;
    return + 15.5 * x4 * x2
         - 40.14 * x4 * x
         + 31.96 * x4
         - 6.868 * x2 * x
         + 0.4298 * x2
         + 0.1191 * x
         - 0.00232;
}

static const float AGX_MIN_EV = -12.47393;
static const float AGX_MAX_EV = 4.026069;

static const float3x3 REC709_TO_REC2020 = float3x3(
    0.6274040, 0.0690970, 0.0163916,
    0.3292820, 0.9195400, 0.0880132,
    0.0433136, 0.0113612, 0.8955950
);

static const float3x3 REC2020_TO_REC709 = float3x3(
     1.6604910, -0.1245505, -0.0181508,
    -0.5876411,  1.1328999, -0.1005789,
    -0.0728499, -0.0083494,  1.1187297
);

static const float3x3 AGX_INSET_MATRIX = float3x3(
    0.856627153315983,  0.137318972929847, 0.11189821299995,
    0.0951212405381588, 0.761241990602591, 0.0767994186031903,
    0.0482516061458583, 0.101439036467562, 0.811302368396859
);

static const float3x3 AGX_OUTSET_MATRIX = float3x3(
     1.1271005818144368,   -0.1413297634984383,   -0.14132976349843826,
    -0.11060664309660323,   1.157823702216272,    -0.11060664309660294,
    -0.016493938717834573, -0.016493938717834257,  1.2519364065950405
);

