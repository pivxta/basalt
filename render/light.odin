package brender

Ambient_Light :: struct {
	illuminance: f32,
	color:       [3]f32,
}

Point_Light :: struct {
	radius: f32,
	power:  f32,
	color:  [3]f32,
}

Directional_Light :: struct {
	illuminance: f32,
	color:       [3]f32,
}

