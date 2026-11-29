import passes.fullscreen;

[shader("vertex")]
FullscreenOutput VSMain(uint vertexID: SV_VertexID) {
    return FullscreenVertex(vertexID);
}
