[[vk::binding(0, 2)]]
SamplerState[] samplers;

[[vk::binding(0, 3)]]
Texture2D[] textures;

public struct BindlessRenderTarget2D {
    uint index;

    public Texture2D GetResource() {
        return textures[NonUniformResourceIndex(this.index)];
    }
}

public struct BindlessRenderTargetSampler {
    uint index;

    public SamplerState GetResource() {
        return samplers[NonUniformResourceIndex(this.index)];
    }
}
