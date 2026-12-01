import passes.fullscreen;
import lib.render_target;

[[vk::push_constant]] ConstantBuffer<TonemappingConstants, ScalarDataLayout> Constants;

enum TonemappingOperatorKind: uint {
    Agx,
    Reinhard,
    ReinhardLuminance,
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
    TonemappingOperatorKind operatorKind;
    AgxLook agxLook;
    float reinhardK;
    float exposure;
    bool encodeSrgb;
}

float3 AgxTonemap(float3 inputColor, AgxLook look) {
    var value = mul(inputColor, AGX_INSET_MATRIX);
    value = clamp(log2(max(value, 1e-6f)), AGX_MIN_EV, AGX_MAX_EV);
    value = (value - AGX_MIN_EV) / (AGX_MAX_EV - AGX_MIN_EV);
    value = AgxSigmoidPolynomial(value);

    let luma = dot(value, float3(0.2126, 0.7152, 0.0722));
    value = pow(max(value * look.slope + look.offset, 0), look.power);
    value = luma + look.saturation * (value - luma);
    value = mul(value, AGX_OUTSET_MATRIX);

    return saturate(pow(max(value, 0), 2.2));
}

static const float3x3 AGX_INSET_MATRIX = float3x3(
    0.842479062253094,  0.0423282422610123, 0.0423756549057051,
    0.0784335999999992, 0.878468636469772,  0.0784336,
    0.0792237451477643, 0.0791661274605434, 0.879142973793104
);

static const float3x3 AGX_OUTSET_MATRIX = float3x3(
     1.19687900512017,   -0.0528968517574562, -0.0529716355144438,
    -0.0980208811401368,  1.15190312990417,   -0.0980434501171241,
    -0.0990297440797205, -0.0989611768448433,  1.15107367264116
);

static const float AGX_MIN_EV = -12.47393;
static const float AGX_MAX_EV = 4.026069;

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

public float4 TonemapFragment(FullscreenOutput input) {
    var inputColor = Constants
        .inputTarget
        .GetResource()
        .Load(int3(int2(input.clipPosition.xy), 0)).rgb;

    var outputColor = float3(0.0);
    switch (Constants.operatorKind) {
    case TonemappingOperatorKind.Agx:
        outputColor = AgxTonemap(Constants.exposure * inputColor, Constants.agxLook);
        break;
    case TonemappingOperatorKind.Reinhard:
        outputColor = ReinhardTonemap(
            Constants.exposure * inputColor, 
            Constants.reinhardK
        );
        break;
    case TonemappingOperatorKind.ReinhardLuminance:
        outputColor = ReinhardLuminanceTonemap(
            Constants.exposure * inputColor, 
            Constants.reinhardK
        );
        break;
    case TonemappingOperatorKind.Clamp:
        outputColor = ClampTonemap(Constants.exposure * inputColor);
        break;
    }

    if (Constants.encodeSrgb) {
        outputColor = LinearToSrgb(outputColor);
    }

    return float4(outputColor, 1.0);
}

float3 LinearToSrgb(float3 linearColor) {
    let color = saturate(linearColor);
    let low = color * 12.92;
    let high = 1.055 * pow(color, 1.0 / 2.4) - 0.055;
    return select(color <= 0.0031308, low, high);
}


