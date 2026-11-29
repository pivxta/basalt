import passes.fullscreen;
import passes.tonemap;

[shader("fragment")]
float4 FSMain(FullscreenOutput input) {
    return TonemapFragment(input);
}
