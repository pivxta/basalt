[[vk::binding(0, 0)]]
SamplerState[] samplers;

[[vk::binding(0, 1)]]
Texture2D[] textures;

public struct BindlessTexture2D {
    uint index;

    public Texture2D GetResource() {
        return textures[this.index];
    }

    public Texture2D GetResourceNonUniform() {
        return textures[NonUniformResourceIndex(this.index)];
    }
}

public struct BindlessTextureSampler {
    uint index;

    public SamplerState GetResource() {
        return samplers[this.index];
    }

    public SamplerState GetResourceNonUniform() {
        return samplers[NonUniformResourceIndex(this.index)];
    }
}
