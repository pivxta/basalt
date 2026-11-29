public struct FullscreenOutput {
    public float4 clipPosition: SV_Position;
    public float2 texCoords;
}

public FullscreenOutput FullscreenVertex(uint vertexID) {
    let texCoords = float2(float((vertexID << 1) & 2), float(vertexID & 2));

    FullscreenOutput output;
    output.clipPosition = float4(texCoords * 2.0 - 1.0, 0.0, 1.0);
    output.texCoords = texCoords;
    return output;
}
