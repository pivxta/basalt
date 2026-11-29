import passes.fullscreen;
import lib.render_target;

[[vk::push_constant]] ConstantBuffer<TonemappingConstants> Constants;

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
    float reinhardWhitePoint;
    float exposure;
}

float3 AgxTonemap(float3 inputColor, AgxLook look) {
    return inputColor;
}

float3 ReinhardTonemap(float3 inputColor, float whitePoint) {
    return inputColor;
}

float3 ReinhardLuminanceTonemap(float3 inputColor, float whitePoint) {
    return inputColor;
}

float3 ClampTonemap(float3 inputColor) {
    return inputColor;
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
    case TonemappingOperatorKind.Reinhard:
        outputColor = ReinhardTonemap(
            Constants.exposure * inputColor, 
            Constants.reinhardWhitePoint
        );
    case TonemappingOperatorKind.ReinhardLuminance:
        outputColor = ReinhardLuminanceTonemap(
            Constants.exposure * inputColor, 
            Constants.reinhardWhitePoint
        );
    case TonemappingOperatorKind.Clamp:
        outputColor = ClampTonemap(Constants.exposure * inputColor);
    }

    return float4(outputColor, 1.0);
}
