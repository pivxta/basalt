package brender

Tonemapping :: struct {
	operator: Tonemapping_Operator,
}

Tonemapping_Operator :: union #no_nil {
	Agx_Operator,
	Reinhard_Operator,
	Reinhard_Luminance_Operator,
	Clamp_Operator,
}

Clamp_Operator :: struct {}

Agx_Operator :: struct {
	look: Maybe(Agx_Look),	
}

Reinhard_Operator :: struct {
	white_point: Maybe(f32),
}

Reinhard_Luminance_Operator :: struct {
	white_point: Maybe(f32),
}

Agx_Look :: struct {
	slope:      [3]f32,
	offset:     [3]f32,
	power:      [3]f32,
	saturation: f32,
}

AGX_BASIC_LOOK :: Agx_Look {
	slope =  [3]f32 {1.0, 1.0, 1.0},
	offset = [3]f32 {0.0, 0.0, 0.0},
	power =  [3]f32 {1.0, 1.0, 1.0},
	saturation = 1.0,
}

AGX_PUNCHY_LOOK :: Agx_Look {
	slope =  [3]f32 {1.0, 1.0, 1.0},
	offset = [3]f32 {0.0, 0.0, 0.0},
	power =  [3]f32 {1.35, 1.35, 1.35},
	saturation = 1.4,
}

AGX_GOLDEN_LOOK :: Agx_Look {
	slope =  [3]f32 {1.0, 0.9, 0.5},
	offset = [3]f32 {0.0, 0.0, 0.0},
	power =  [3]f32 {0.8, 0.8, 0.8},
	saturation = 0.8,
}

make_agx_tonemapping :: proc(look: Maybe(Agx_Look) = nil) -> Tonemapping {
	return {operator = Agx_Operator{look}}
}

make_reinhard_tonemapping :: proc(white_point: Maybe(f32) = nil) -> Tonemapping {
	return {operator = Reinhard_Operator{white_point}}	
}

make_reinhard_luminance_tonemapping :: proc(white_point: Maybe(f32) = nil) -> Tonemapping {
	return {operator = Reinhard_Luminance_Operator{white_point}}	
}
