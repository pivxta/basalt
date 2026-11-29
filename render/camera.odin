package brender
import bmath "../math"

Clear_Color :: struct {
	color: [4]f32,
}

Exposure :: struct {
	compensation_ev: f32,
}

Camera :: struct {
	projection: bmath.Projection,
}

get_world_to_clip_matrix :: proc(
	camera: Camera,
	transform: bmath.Transform,
	width, height: int,
) -> matrix[4, 4]f32 {
	return bmath.get_view_to_clip_matrix(camera.projection, width, height) *
		   bmath.transform_to_view_matrix(transform)
}
