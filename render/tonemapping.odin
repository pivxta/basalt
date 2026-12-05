package brender

Tonemapping :: union #no_nil {
	Agx_Tonemapping,
	Reinhard_Tonemapping,
	Reinhard_Luminance_Tonemapping,
	Pbr_Neutral_Tonemapping,
	Clamp_Tonemapping,
}

Clamp_Tonemapping :: struct {}

Pbr_Neutral_Tonemapping :: struct {}

Agx_Tonemapping :: struct {
	look: Maybe(Agx_Look),
}

Reinhard_Tonemapping :: struct {
	white_point: Maybe(f32),
}

Reinhard_Luminance_Tonemapping :: struct {
	white_point: Maybe(f32),
}

Agx_Look :: struct {
	slope:      [3]f32,
	offset:     [3]f32,
	power:      [3]f32,
	saturation: f32,
}

AGX_BASIC_LOOK :: Agx_Look {
	slope      = [3]f32{1.0, 1.0, 1.0},
	offset     = [3]f32{0.0, 0.0, 0.0},
	power      = [3]f32{1.0, 1.0, 1.0},
	saturation = 1.0,
}

AGX_PUNCHY_LOOK :: Agx_Look {
	slope      = [3]f32{1.0, 1.0, 1.0},
	offset     = [3]f32{0.0, 0.0, 0.0},
	power      = [3]f32{1.35, 1.35, 1.35},
	saturation = 1.4,
}

AGX_GOLDEN_LOOK :: Agx_Look {
	slope      = [3]f32{1.0, 0.9, 0.5},
	offset     = [3]f32{0.0, 0.0, 0.0},
	power      = [3]f32{0.8, 0.8, 0.8},
	saturation = 0.8,
}
