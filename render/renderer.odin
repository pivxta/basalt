package brender
import becs "../ecs"
import bimage "../image"
import bmath "../math"
import bmesh "../mesh"
import bwindow "../window"
import "base:runtime"
import "core:log"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:sort"
import vk "vendor:vulkan"

STAGING_CAPACITY :: 128 * mem.Megabyte
SCRATCH_CAPACITY :: 64 * mem.Megabyte
MATERIAL_POOL_CAPACITY :: 64 * mem.Megabyte
MESH_POOL_CAPACITY :: 128 * mem.Megabyte
INDEX_POOL_CAPACITY :: 128 * mem.Megabyte
ARENA_CAPACITY :: 128 * mem.Megabyte
TEXTURES_CAPACITY :: 65536
RENDER_TARGETS_CAPACITY :: 65536

Renderer :: struct {
	instance:         Instance,
	device:           Device,
	surface:          Surface,
	swapchain:        Swapchain,
	frame_ring:       Frame_Ring,
	upload_queue:     Upload_Queue,
	mipgen_queue:     Mipgen_Queue,
	meshes:           Meshes,
	textures:         Textures,
	materials:        Materials,
	shaders:          Shaders,
	pipelines:        Pipelines,
	passes:           Passes,
	render_targets:   Render_Targets,
	arena:            virtual.Arena,
	forward_pass:     Material_Pass_Id,
	forward_target:   Graphics_Target_Id,
	tonemap_target:   Graphics_Target_Id,
	hdr_target:       Render_Target_Handle,
	depth_target:     Render_Target_Handle,
	swapchain_target: Render_Target_Handle,
	tonemap_pipeline: Graphics_Pipeline_Id,
}

Draw_Error :: enum {
	None = 0,
	Texture_Acquisition_Failed,
	Presentation_Failed,
	Out_Of_Scratch_Memory,
	No_Camera,
}

Error :: union #shared_nil {
	Instance_Error,
	Device_Error,
	Swapchain_Error,
	Frame_Ring_Error,
	Materials_Create_Error,
	Draw_Error,
	Slang_Error,
	Texture_Error,
	Buffer_Error,
	Shader_Error,
	runtime.Allocator_Error,
	vk.Result,
}

View_Data :: struct {
	world_to_clip: matrix[4, 4]f32,
	position:      [3]f32,
}

Vertex_Data :: struct {
	position:   [3]f32,
	normal:     [3]f32,
	tex_coords: [2]f32,
}

Instance_Data :: struct {
	object_to_world:  matrix[3, 4]f32,
	material_address: Device_Address,
}

Point_Light_Data :: struct {
	position: [3]f32,
	radius:   f32,
	power:    f32,
	color:    [3]f32,
}

Dir_Light_Data :: struct {
	direction:   [3]f32,
	illuminance: f32,
	color:       [3]f32,
}

Lighting_Data :: struct {
	ambient_illuminance:  f32,
	ambient_color:        [3]f32,
	point_lights_address: Device_Address,
	point_light_count:    u32,
	dir_lights_address:   Device_Address,
	dir_light_count:      u32,
}

Forward_Constants :: struct {
	view_address:      Device_Address,
	draws_address:     Device_Address,
	instances_address: Device_Address,
	lighting_address:  Device_Address,
}

Tonemapping_Kind :: enum u32 {
	Agx,
	Reinhard,
	Reinhard_Luminance,
	Pbr_Neutral,
	Clamp,
}

Tonemapping_Constants :: struct {
	input_target:   Render_Target_Index,
	kind:           Tonemapping_Kind,
	agx_look:       Agx_Look,
	reinhard_k:     f32,
	exposure:       f32,
	encode_srgb:    b32,
	dither_enabled: b32,
	dither_levels:  f32,
}

Frame_Data :: struct {
	tonemapping:          Tonemapping,
	exposure:             f32,
	clear_color:          [4]f32,
	view:                 Scratch_Subbuffer(View_Data),
	indexed_draws:        Scratch_Subbuffer(Draw_Data),
	non_indexed_draws:    Scratch_Subbuffer(Draw_Data),
	lighting:             Scratch_Subbuffer(Lighting_Data),
	instances:            Scratch_Subbuffer(Instance_Data),
	indexed_commands:     Scratch_Subbuffer(vk.DrawIndexedIndirectCommand),
	non_indexed_commands: Scratch_Subbuffer(vk.DrawIndirectCommand),
	batches:              []Draw_Batch,
}

Draw_Data :: struct {
	mesh_record_address: Device_Address,
	instance_offset:     u32,
}

Draw_Batch :: struct {
	pipeline:      Graphics_Pipeline_Id,
	indexed:       bool,
	first_command: u32,
	command_count: u32,
}

Object_Id :: struct {
	draw_key: Draw_Key,
	pipeline: Graphics_Pipeline_Id,
	mesh:     Mesh_Handle,
	entity:   becs.Entity,
}

Draw_Key :: distinct u64

make_draw_key :: proc(
	pipeline: Graphics_Pipeline_Id,
	indexed: bool,
	handle: Mesh_Handle,
) -> Draw_Key {
	return Draw_Key((u64(pipeline) << 33) | (u64(indexed) << 32) | u64(handle.idx))
}

@(require_results)
create_renderer :: proc(window: ^bwindow.Window) -> (renderer: ^Renderer, err: Error) {
	defer if err != nil {
		destroy_renderer(renderer)
	}

	renderer = new(Renderer)
	if err = init_renderer(renderer, window); err != nil {
		log.errorf("Failed to create renderer object: %v", err)
		destroy_renderer(renderer)
		return nil, err
	}
	return renderer, nil
}

@(private = "file")
init_renderer :: proc(renderer: ^Renderer, window: ^bwindow.Window) -> Error {
	virtual.arena_init_static(&renderer.arena, reserved = ARENA_CAPACITY) or_return

	instance_init(&renderer.instance) or_return
	surface_init(&renderer.surface, renderer.instance, window) or_return
	device_init(&renderer.device, renderer.instance, renderer.surface) or_return

	frame_ring_init(&renderer.frame_ring, renderer.device, SCRATCH_CAPACITY) or_return
	upload_queue_init(&renderer.upload_queue, renderer.device, STAGING_CAPACITY) or_return
	mipgen_queue_init(&renderer.mipgen_queue)

	materials_init(&renderer.materials, renderer.device, MATERIAL_POOL_CAPACITY) or_return

	meshes_init(
		&renderer.meshes,
		renderer.device,
		MESH_POOL_CAPACITY,
		INDEX_POOL_CAPACITY,
	) or_return

	textures_init(
		&renderer.textures,
		renderer.device,
		&renderer.mipgen_queue,
		&renderer.upload_queue,
		renderer.frame_ring,
		TEXTURES_CAPACITY,
	) or_return

	render_targets_init(
		&renderer.render_targets,
		renderer.device,
		RENDER_TARGETS_CAPACITY,
	) or_return

	set_layouts := []vk.DescriptorSetLayout {
		textures_get_sampler_set_layout(renderer.textures),
		textures_get_texture_set_layout(renderer.textures),
		render_targets_get_sampler_set_layout(renderer.render_targets),
		render_targets_get_texture_set_layout(renderer.render_targets),
	}
	pipelines_init(&renderer.pipelines, renderer.device, set_layouts) or_return
	shaders_init(&renderer.shaders, {"shaders/"}) or_return
	passes_init(&renderer.passes, &renderer.shaders, &renderer.pipelines, &renderer.materials)

	return setup_renderer(renderer)
}

@(private = "file")
setup_renderer :: proc(renderer: ^Renderer) -> Error {
	swapchain_configure(&renderer.swapchain, renderer.device, renderer.surface) or_return

	render_targets_resize_swapchain(
		&renderer.render_targets,
		renderer.device,
		renderer.frame_ring,
		renderer.swapchain.extent,
	) or_return

	renderer.swapchain_target = reserve_render_target(renderer)
	renderer.hdr_target = add_render_target(renderer, {format = .R16G16B16A16_SFLOAT}) or_return
	renderer.depth_target = add_render_target(renderer, {format = .D32_SFLOAT}) or_return

	renderer.forward_target = pipelines_add_target(
		&renderer.pipelines,
		Attachment_Formats{color = {.R16G16B16A16_SFLOAT}, depth = .D32_SFLOAT, samples = ._1},
	)

	renderer.forward_pass = add_material_pass(
		renderer,
		Material_Pass {
			name = "Forward",
			select = forward_select,
			target = renderer.forward_target,
			base_state = {depth_test = .Closer_Or_Equal, depth_write = true},
		},
	)

	renderer.tonemap_target = pipelines_add_target(
		&renderer.pipelines,
		Attachment_Formats{color = {renderer.swapchain.format}, samples = ._1},
	)

	tonemap_vertex := shaders_get_program(
		&renderer.shaders,
		renderer.device,
		stage = .VERTEX,
		entry = "VSMain",
		module = "entries/fullscreen.slang",
	) or_return

	tonemap_fragment := shaders_get_program(
		&renderer.shaders,
		renderer.device,
		stage = .FRAGMENT,
		entry = "FSMain",
		module = "entries/tonemap.slang",
	) or_return

	renderer.tonemap_pipeline = pipelines_get_or_add(
		&renderer.pipelines,
		renderer.device,
		renderer.shaders,
		Graphics_Pipeline_Key {
			target = renderer.tonemap_target,
			vertex_program = tonemap_vertex,
			fragment_program = tonemap_fragment,
			raster_state = Raster_State{cull_mode = .None, blend_mode = .Opaque},
		},
	) or_return

	register_material_type(
		renderer,
		Lambert_Material,
		Lambert_Material_Data,
		type_name = "LambertMaterial",
		module_name = "materials/lambert",
		resolve = resolve_lambert,
	)

	register_material_type(
		renderer,
		Unlit_Material,
		Unlit_Material_Data,
		type_name = "UnlitMaterial",
		module_name = "materials/unlit",
		resolve = resolve_unlit,
	)

	return nil
}

destroy_renderer :: proc(r: ^Renderer) {
	if r == nil {
		return
	}

	if r.device.logical != nil {
		_ = vk.DeviceWaitIdle(r.device.logical)
	}

	passes_destroy(&r.passes)
	pipelines_destroy(&r.pipelines, r.device)
	render_targets_destroy(&r.render_targets, r.device)
	textures_destroy(&r.textures, r.device)
	materials_destroy(&r.materials, r.device)
	meshes_destroy(&r.meshes, r.device)
	shaders_destroy(&r.shaders, r.device)
	mipgen_queue_destroy(&r.mipgen_queue)
	upload_queue_destroy(&r.upload_queue, r.device)
	frame_ring_destroy(&r.frame_ring, r.device)
	swapchain_destroy(&r.swapchain, r.device)
	surface_destroy(&r.surface, r.instance)
	device_destroy(&r.device)
	instance_destroy(&r.instance)
	virtual.arena_destroy(&r.arena)
	free(r)
}

@(require_results)
add_material_pass :: proc(renderer: ^Renderer, kind: Material_Pass) -> Material_Pass_Id {
	assert(renderer != nil)
	return passes_add_material_pass(&renderer.passes, renderer.device, kind)
}

@(require_results)
reserve_render_target :: proc(renderer: ^Renderer) -> Render_Target_Handle {
	assert(renderer != nil)
	return render_targets_reserve(&renderer.render_targets)
}

@(require_results)
add_render_target :: proc(
	renderer: ^Renderer,
	desc: Render_Target_Desc,
	location := #caller_location,
) -> (
	handle: Render_Target_Handle,
	err: Render_Target_Error,
) {
	assert(renderer != nil)
	handle, err = render_targets_add(&renderer.render_targets, renderer.device, desc)
	if err != nil {
		log.errorf("Failed to add render target: %v", err, location = location)
		return {}, err
	}
	return handle, nil
}

@(require_results)
replace_render_target :: proc(
	renderer: ^Renderer,
	handle: Render_Target_Handle,
	desc: Render_Target_Desc,
	location := #caller_location,
) -> Render_Target_Error {
	assert(renderer != nil)
	if err := render_targets_replace(
		&renderer.render_targets,
		renderer.device,
		renderer.frame_ring,
		handle,
		desc,
	); err != nil {
		log.errorf("Failed to replace render target: %v", err, location = location)
		return err
	}
	return nil
}

remove_render_target :: proc(renderer: ^Renderer, handle: Render_Target_Handle) {
	assert(renderer != nil)
	render_targets_remove(&renderer.render_targets, renderer.frame_ring, handle)
}

@(require_results)
reserve_mesh :: proc(renderer: ^Renderer) -> Mesh_Handle {
	assert(renderer != nil)
	return meshes_reserve(&renderer.meshes)
}

@(require_results)
add_mesh :: proc(
	renderer: ^Renderer,
	mesh: bmesh.Mesh,
	location := #caller_location,
) -> (
	Mesh_Handle,
	Mesh_Error,
) {
	assert(renderer != nil)
	mesh, err := meshes_add(&renderer.meshes, &renderer.upload_queue, renderer.frame_ring, mesh)
	if err != nil {
		log.errorf("Failed to add/create mesh: %v", err, location = location)
		return {}, err
	}
	return mesh, nil
}

replace_mesh :: proc(
	renderer: ^Renderer,
	handle: Mesh_Handle,
	mesh: bmesh.Mesh,
	location := #caller_location,
) -> Mesh_Error {
	assert(renderer != nil)
	if err := meshes_replace(
		&renderer.meshes,
		&renderer.upload_queue,
		renderer.frame_ring,
		handle,
		mesh,
	); err != nil {
		log.errorf("Failed to replace mesh: %v", err, location = location)
		return err
	}
	return nil
}

destroy_mesh :: proc(renderer: ^Renderer, handle: Mesh_Handle) {
	assert(renderer != nil)
	meshes_remove(&renderer.meshes, renderer.frame_ring, handle)
}

@(require_results)
reserve_texture :: proc(
	renderer: ^Renderer,
	fallback := Texture_Fallback.Color_Default,
) -> Texture_Handle {
	assert(renderer != nil)
	return textures_reserve(&renderer.textures, fallback)
}

// This function returns a valid handle even when there is an error
@(require_results)
add_texture :: proc(
	renderer: ^Renderer,
	image: bimage.Image,
	options := Texture_Options{},
	fallback := Texture_Fallback.Color_Error,
	location := #caller_location,
) -> (
	Texture_Handle,
	Texture_Error,
) {
	assert(renderer != nil)
	texture, err := textures_add(
		&renderer.textures,
		renderer.device,
		renderer.frame_ring,
		&renderer.mipgen_queue,
		&renderer.upload_queue,
		image,
		options,
		fallback,
	)
	if err != nil {
		log.errorf("Failed to add texture: %v", err, location = location)
		return texture, err
	}
	return texture, nil
}

replace_texture :: proc(
	renderer: ^Renderer,
	handle: Texture_Handle,
	image: bimage.Image,
	options := Texture_Options{},
	location := #caller_location,
) -> Texture_Error {
	assert(renderer != nil)
	if err := textures_replace(
		&renderer.textures,
		renderer.device,
		renderer.frame_ring,
		&renderer.mipgen_queue,
		&renderer.upload_queue,
		handle,
		image,
		options,
	); err != nil {
		log.errorf("Failed to replace texture: %v", err, location = location)
		return err
	}
	return nil
}

destroy_texture :: proc(renderer: ^Renderer, handle: Texture_Handle) {
	assert(renderer != nil)
	textures_remove(&renderer.textures, renderer.frame_ring, handle)
}

set_texture_sampler_options :: proc(renderer: ^Renderer, options: Texture_Sampler_Options) {
	assert(renderer != nil)
	textures_set_sampler_options(&renderer.textures, options)
}

add_material :: proc(
	renderer: ^Renderer,
	params: $P,
	props := Material_Properties{},
	location := #caller_location,
) -> (
	Material_Handle,
	Material_Error,
) {
	assert(renderer != nil)
	handle, err := materials_add(&renderer.materials, params, props)
	if err != nil {
		log.errorf("Failed to add material: %v", err, location = location)
		return {}, err
	}
	return handle, nil
}

replace_material :: proc(
	renderer: ^Renderer,
	handle: Material_Handle,
	params: $P,
	props := Material_Properties{},
	location := #caller_location,
) -> Material_Error {
	assert(renderer != nil)
	if err := materials_replace(&renderer.materials, renderer.frame_ring, handle, params, props);
	   err != nil {
		log.errorf("Failed to replace material: %v", err, location = location)
		return err
	}
	return nil
}

destroy_material :: proc(renderer: ^Renderer, handle: Material_Handle) {
	assert(renderer != nil)
	materials_remove(&renderer.materials, renderer.frame_ring, handle)
}

get_material :: proc(
	renderer: ^Renderer,
	handle: Material_Handle,
	$Params: typeid,
) -> (
	Params,
	Material_Error,
) {
	assert(renderer != nil)
	return materials_get(&renderer.materials, handle, Params)
}

register_material_type :: proc(
	renderer: ^Renderer,
	$Params, $Data: typeid,
	type_name: string,
	module_name: string,
	resolve: proc(_: ^Textures, _: Params) -> Data,
) -> Material_Type_Id {
	assert(renderer != nil)
	return materials_register_type(
		&renderer.materials,
		Params,
		Data,
		type_name,
		module_name,
		resolve,
	)
}

@(private = "file")
forward_select :: proc(
	device: Device,
	shaders: ^Shaders,
	props: Material_Properties,
	idents: Material_Identifiers,
	base: Raster_State,
) -> Maybe(Material_Pass_Selection) {
	vertex, vertex_err := shaders_get_program(
		shaders,
		device,
		stage = .VERTEX,
		module = "entries/forward.slang",
		entry = "VSMain",
	)
	fragment, fragment_err := shaders_get_program(
		shaders,
		device,
		stage = .FRAGMENT,
		module = "entries/forward.slang",
		entry = "FSMain",
		specialization_args = {
			Type_Specialization_Arg {
				type_name = idents.type_name,
				module_name = idents.module_name,
			},
		},
	)

	if vertex_err != nil || fragment_err != nil {
		return nil
	}

	state := base
	state.cull_mode = .None if props.double_sided else .Back
	state.blend_mode = alpha_mode_to_blend_mode(props.alpha_mode)
	if alpha_mode_is_blended(props.alpha_mode) {
		state.depth_write = false
	}

	return {vertex_program = vertex, fragment_program = fragment, raster_state = state}
}

@(require_results)
draw :: proc(renderer: ^Renderer, world: ^becs.World) -> Error {
	assert(world.active_queries == 0)

	if !surface_is_ready(renderer.surface) {
		return nil
	}

	context.temp_allocator = virtual.arena_allocator(&renderer.arena)
	free_all(context.temp_allocator)
	textures_reconfigure_dirty_samplers(&renderer.textures, renderer.device) or_return

	new_variants := materials_take_new_variants(&renderer.materials)
	for variant in new_variants {
		passes_add_material_variant(&renderer.passes, renderer.device, variant)
	}

	updates := textures_take_updates(&renderer.textures)
	materials_mark_dirty(&renderer.materials, updates[:])
	materials_update_dirty(
		&renderer.materials,
		&renderer.textures,
		renderer.device,
		renderer.frame_ring,
	)

	check_camera(world) or_return
	frame_context := frame_begin(&renderer.frame_ring, renderer.device) or_return
	frame_data, ok := write_frame_data(renderer, frame_context, world)
	if !ok {
		return Draw_Error.Out_Of_Scratch_Memory
	}

	swapchain_texture, acquire_result := swapchain_acquire_texture(
		renderer.swapchain,
		renderer.device,
		frame_context.image_available,
	)

	needs_reconfigure := false
	#partial switch acquire_result {
	case .SUCCESS:
	case .SUBOPTIMAL_KHR:
		needs_reconfigure = true
	case .ERROR_OUT_OF_DATE_KHR:
		reconfigure_targets(renderer) or_return
		return nil
	case .TIMEOUT, .NOT_READY:
		return nil
	case:
		log.errorf("Failed to acquire next image: %v", acquire_result)
		return Draw_Error.Texture_Acquisition_Failed
	}

	upload_queue_record_commands(&renderer.upload_queue, frame_context.command_buffer)
	mipgen_queue_record_commands(&renderer.mipgen_queue, frame_context.command_buffer)
	record_commands(renderer, frame_context.command_buffer, frame_data, swapchain_texture)

	materials_destroy_pending(&renderer.materials, frame_context.finished_timeline_value)
	meshes_destroy_pending(&renderer.meshes, frame_context.finished_timeline_value)
	textures_destroy_pending(
		&renderer.textures,
		renderer.device,
		frame_context.finished_timeline_value,
	)

	upload_queue_retire(&renderer.upload_queue, frame_context.finished_timeline_value)
	upload_queue_flush(&renderer.upload_queue, renderer.device) or_return

	frame_submit(
		&renderer.frame_ring,
		renderer.device,
		frame_context,
		swapchain_texture.presentable,
	) or_return

	result := swapchain_present(renderer.swapchain, renderer.device, swapchain_texture)
	#partial switch result {
	case .SUCCESS:
	case .SUBOPTIMAL_KHR, .ERROR_OUT_OF_DATE_KHR:
		needs_reconfigure = true
	case:
		log.errorf("Failed to present image: %v", result)
		return Draw_Error.Presentation_Failed
	}

	if needs_reconfigure || surface_should_resize(renderer.surface) {
		reconfigure_targets(renderer) or_return
	}

	return nil
}

@(require_results)
reconfigure_targets :: proc(r: ^Renderer) -> Error {
	vk.DeviceWaitIdle(r.device.logical) or_return

	old_format := r.swapchain.format
	swapchain_configure(&r.swapchain, r.device, r.surface) or_return
	render_targets_resize_swapchain(
		&r.render_targets,
		r.device,
		r.frame_ring,
		r.swapchain.extent,
	) or_return
	new_format := r.swapchain.format
	if old_format != new_format {
		pipelines_set_target(
			&r.pipelines,
			r.device,
			r.frame_ring,
			r.shaders,
			r.tonemap_target,
			{color = {r.swapchain.format}, samples = ._1},
		) or_return
	}

	return nil
}

@(require_results)
check_camera :: proc(world: ^becs.World) -> Draw_Error {
	_, _, _, err := becs.query_single(world, Camera, bmath.Transform)
	#partial switch err {
	case .Multiple_Found:
		log.errorf("The current world has multiple cameras, this is not supported yet")
	case .None_Found:
		log.errorf("The current world has no cameras or camera has no transform component")
		return .No_Camera
	}
	return nil
}

@(require_results)
write_frame_data :: proc(
	renderer: ^Renderer,
	frame: Frame_Context,
	world: ^becs.World,
) -> (
	data: Frame_Data,
	ok: bool,
) {
	width := int(renderer.swapchain.extent.width)
	height := int(renderer.swapchain.extent.height)
	camera, camera_transform, camera_entity, _ := becs.query_single(world, Camera, bmath.Transform)
	data.view = scratch_new_clone(
		frame.scratch,
		View_Data {
			position = camera_transform.translation,
			world_to_clip = get_world_to_clip_matrix(camera^, camera_transform^, width, height),
		},
	) or_return

	exposure, exposure_found := becs.get_component(world, camera_entity, Exposure)
	if exposure_found {
		data.exposure = math.exp_f32(math.LN2 * exposure.compensation_ev)
	} else {
		data.exposure = 1.0
	}

	tonemapping, tonemapping_found := becs.get_component(world, camera_entity, Tonemapping)
	if tonemapping_found {
		data.tonemapping = tonemapping^
	} else {
		data.tonemapping = {}
	}

	clear_color, clear_color_found := becs.get_component(world, camera_entity, Clear_Color)
	if clear_color_found {
		data.clear_color = ([4]f32)(clear_color^)
	} else {
		data.clear_color = [4]f32{0.1, 0.1, 0.1, 1.0}
	}

	point_light_count := u32(0)
	point_light_query := becs.query(world, bmath.Transform, Point_Light)
	point_lights := scratch_make(
		frame.scratch,
		[]Point_Light_Data,
		count = len(point_light_query.candidates),
		zeroed = false,
	) or_return

	for transform, point_light, _, i in becs.query_next(&point_light_query) {
		point_light_count += 1
		point_lights.data[i] = {
			position = transform.translation,
			radius   = point_light.radius,
			power    = point_light.power,
			color    = point_light.color,
		}
	}

	dir_light_count := u32(0)
	dir_light_query := becs.query(world, bmath.Transform, Directional_Light)
	dir_lights := scratch_make(
		frame.scratch,
		[]Dir_Light_Data,
		count = len(dir_light_query.candidates),
		zeroed = false,
	) or_return

	for transform, dir_light, _, i in becs.query_next(&dir_light_query) {
		dir_light_count += 1
		dir_lights.data[i] = {
			direction   = bmath.transform_forward(transform^),
			illuminance = dir_light.illuminance,
			color       = dir_light.color,
		}
	}

	ambient_light, _, ambient_light_err := becs.query_single(world, Ambient_Light)
	if ambient_light_err == .Multiple_Found {
		log.warnf("The current world has multiple ambient lights")
	}

	ambient_color := ambient_light.color if ambient_light != nil else 0
	ambient_illuminance := ambient_light.illuminance if ambient_light != nil else 0
	lighting := Lighting_Data {
		ambient_color        = ambient_color,
		ambient_illuminance  = ambient_illuminance,
		point_lights_address = point_lights.address,
		point_light_count    = point_light_count,
		dir_lights_address   = dir_lights.address,
		dir_light_count      = dir_light_count,
	}
	data.lighting = scratch_new_clone(frame.scratch, lighting) or_return

	scratch_objects := make([dynamic]Object_Id, context.temp_allocator)
	mesh_query := becs.query(world, Mesh_3D, bmath.Transform)
	for mesh_comp, _, entity in becs.query_next(&mesh_query) {
		mesh := mesh_comp.mesh
		material := mesh_comp.material
		if meshes_is_loaded(&renderer.meshes, mesh_comp.mesh) {
			material_info, has_material := materials_get_info(&renderer.materials, material)
			if !has_material {
				continue
			}

			pipeline, has_pipeline := passes_get_material_pipeline(
				renderer.passes,
				renderer.forward_pass,
				material_info.variant,
			).?
			if !has_pipeline {
				continue
			}

			indexed := meshes_is_indexed(&renderer.meshes, mesh)
			draw_key := make_draw_key(pipeline, indexed, mesh)
			append(
				&scratch_objects,
				{draw_key = draw_key, pipeline = pipeline, mesh = mesh, entity = entity},
			)
		}
	}

	sort.quick_sort_proc(scratch_objects[:], proc(a, b: Object_Id) -> int {
		switch {
		case a.draw_key > b.draw_key:
			return 1
		case a.draw_key < b.draw_key:
			return -1
		case:
			return 0
		}
	})

	batches := make([dynamic]Draw_Batch, context.temp_allocator)
	indexed_draws := make([dynamic]Draw_Data, context.temp_allocator)
	non_indexed_draws := make([dynamic]Draw_Data, context.temp_allocator)
	indexed_commands := make([dynamic]vk.DrawIndexedIndirectCommand, context.temp_allocator)
	non_indexed_commands := make([dynamic]vk.DrawIndirectCommand, context.temp_allocator)
	for i := 0; i < len(scratch_objects); {
		draw_start := i
		draw_key := scratch_objects[i].draw_key
		for i < len(scratch_objects) && scratch_objects[i].draw_key == draw_key {
			i += 1
		}

		instance_count := i - draw_start
		mesh_info, mesh_ok := meshes_get_info(&renderer.meshes, scratch_objects[draw_start].mesh)
		assert(mesh_ok)

		object := scratch_objects[draw_start]
		indexed := mesh_info.index_count > 0
		command_index := u32(len(indexed_commands) if indexed else len(non_indexed_commands))

		draw := Draw_Data {
			mesh_record_address = mesh_info.record_address,
			instance_offset     = u32(draw_start),
		}
		if mesh_info.index_count > 0 {
			append(&indexed_draws, draw)
			append(
				&indexed_commands,
				{
					firstIndex = mesh_info.first_index,
					indexCount = mesh_info.index_count,
					instanceCount = u32(instance_count),
					vertexOffset = 0,
					firstInstance = 0,
				},
			)
		} else {
			append(&non_indexed_draws, draw)
			append(
				&non_indexed_commands,
				{
					vertexCount = mesh_info.vertex_count,
					instanceCount = u32(instance_count),
					firstVertex = 0,
					firstInstance = 0,
				},
			)
		}

		last := len(batches) - 1
		if last < 0 ||
		   batches[last].pipeline != object.pipeline ||
		   batches[last].indexed != indexed {
			append(
				&batches,
				{
					pipeline = object.pipeline,
					indexed = indexed,
					first_command = command_index,
					command_count = 0,
				},
			)
			last += 1
		}
		batches[last].command_count += 1
	}
	data.indexed_draws = scratch_slice_clone(frame.scratch, indexed_draws[:]) or_return
	data.non_indexed_draws = scratch_slice_clone(frame.scratch, non_indexed_draws[:]) or_return
	data.indexed_commands = scratch_slice_clone(frame.scratch, indexed_commands[:]) or_return
	data.non_indexed_commands = scratch_slice_clone(
		frame.scratch,
		non_indexed_commands[:],
	) or_return
	data.batches = batches[:]

	data.instances = scratch_make(frame.scratch, []Instance_Data, len(scratch_objects)) or_return
	for scratch_object, i in scratch_objects {
		mesh, _ := becs.get_component(world, scratch_object.entity, Mesh_3D)
		transform, _ := becs.get_component(world, scratch_object.entity, bmath.Transform)
		material_info, _ := materials_get_info(&renderer.materials, mesh.material)
		data.instances.data[i] = Instance_Data {
			object_to_world  = bmath.transform_to_matrix3x4(transform^),
			material_address = material_info.address,
		}
	}

	return data, true
}

record_commands :: proc(
	renderer: ^Renderer,
	commands: vk.CommandBuffer,
	frame_data: Frame_Data,
	swapchain_texture: Swapchain_Texture,
) {
	render_targets_bind(
		&renderer.render_targets,
		renderer.swapchain_target,
		swapchain_texture.texture^,
		RENDER_TARGET_STATE_SWAPCHAIN_ACQUIRED,
	)

	render_targets_use(
		&renderer.render_targets,
		commands,
		Render_Target_Usage {
			target = renderer.depth_target,
			state = RENDER_TARGET_STATE_DEPTH_ATTACHMENT,
			discard = true,
		},
		Render_Target_Usage {
			target = renderer.hdr_target,
			state = RENDER_TARGET_STATE_COLOR_ATTACHMENT,
			discard = true,
		},
	)

	record_forward_commands(renderer, commands, frame_data)

	render_targets_use(
		&renderer.render_targets,
		commands,
		Render_Target_Usage {
			target = renderer.hdr_target, 
			state = RENDER_TARGET_STATE_FRAGMENT_SHADER_READ,
		},
		Render_Target_Usage {
			target = renderer.swapchain_target,
			state = RENDER_TARGET_STATE_COLOR_ATTACHMENT,
			discard = true,
		},
	)

	record_tonemap_commands(renderer, commands, frame_data)

	render_targets_use(
		&renderer.render_targets,
		commands,
		Render_Target_Usage {
			target = renderer.swapchain_target, 
			state = RENDER_TARGET_STATE_PRESENT,
		},
	)
}

record_forward_commands :: proc(
	renderer: ^Renderer,
	commands: vk.CommandBuffer,
	frame_data: Frame_Data,
) {
	color_texture, color_ok := render_targets_get_texture(
		&renderer.render_targets,
		renderer.hdr_target,
	)
	depth_texture, depth_ok := render_targets_get_texture(
		&renderer.render_targets,
		renderer.depth_target,
	)
	if !color_ok || !depth_ok {
		return
	}

	color_attachment_info := vk.RenderingAttachmentInfo {
		sType = .RENDERING_ATTACHMENT_INFO,
		imageView = color_texture.full_view.handle,
		imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
		storeOp = .STORE,
		loadOp = .CLEAR,
		clearValue = {color = {float32 = frame_data.clear_color}},
	}

	depth_attachment_info := vk.RenderingAttachmentInfo {
		sType = .RENDERING_ATTACHMENT_INFO,
		imageView = depth_texture.full_view.handle,
		imageLayout = .DEPTH_ATTACHMENT_OPTIMAL,
		storeOp = .STORE,
		loadOp = .CLEAR,
		clearValue = {depthStencil = {depth = 0.0}},
	}

	extent := vk.Extent2D {
		width  = color_texture.extent.width,
		height = color_texture.extent.height,
	}

	render_info := vk.RenderingInfo {
		sType = .RENDERING_INFO,
		renderArea = {offset = {0, 0}, extent = extent},
		layerCount = 1,
		colorAttachmentCount = 1,
		pColorAttachments = &color_attachment_info,
		pDepthAttachment = &depth_attachment_info,
	}

	vk.CmdBeginRendering(commands, &render_info)

	viewport := vk.Viewport {
		x        = 0.0,
		y        = 0.0,
		width    = f32(extent.width),
		height   = f32(extent.height),
		minDepth = 0.0,
		maxDepth = 1.0,
	}
	vk.CmdSetViewport(commands, 0, 1, &viewport)

	scissor := vk.Rect2D {
		offset = {0, 0},
		extent = extent,
	}
	vk.CmdSetScissor(commands, 0, 1, &scissor)

	constants := Forward_Constants {
		view_address      = frame_data.view.address,
		lighting_address  = frame_data.lighting.address,
		instances_address = frame_data.instances.address,
	}

	descriptor_sets := []vk.DescriptorSet {
		textures_get_sampler_set(renderer.textures),
		textures_get_texture_set(renderer.textures),
		render_targets_get_sampler_set(renderer.render_targets),
		render_targets_get_texture_set(renderer.render_targets),
	}
	vk.CmdBindDescriptorSets(
		commands,
		.GRAPHICS,
		renderer.pipelines.layout,
		0,
		u32(len(descriptor_sets)),
		raw_data(descriptor_sets),
		0,
		nil,
	)

	vk.CmdBindIndexBuffer(commands, meshes_get_index_buffer(renderer.meshes).handle, 0, .UINT32)

	bound := Graphics_Pipeline_Id(max(u32))
	for batch in frame_data.batches {
		if batch.pipeline != bound {
			vk.CmdBindPipeline(
				commands,
				.GRAPHICS,
				pipelines_get(&renderer.pipelines, batch.pipeline),
			)
			bound = batch.pipeline
		}

		draws := frame_data.indexed_draws if batch.indexed else frame_data.non_indexed_draws
		constants.draws_address =
			draws.address + Device_Address(batch.first_command) * size_of(Draw_Data)
		vk.CmdPushConstants(
			commands,
			renderer.pipelines.layout,
			vk.ShaderStageFlags_ALL,
			0,
			size_of(constants),
			&constants,
		)

		if batch.indexed {
			stride := Device_Size(size_of(vk.DrawIndexedIndirectCommand))
			vk.CmdDrawIndexedIndirect(
				commands,
				frame_data.indexed_commands.buffer_handle,
				frame_data.indexed_commands.offset + Device_Size(batch.first_command) * stride,
				batch.command_count,
				u32(stride),
			)
		} else {
			stride := Device_Size(size_of(vk.DrawIndirectCommand))
			vk.CmdDrawIndirect(
				commands,
				frame_data.non_indexed_commands.buffer_handle,
				frame_data.non_indexed_commands.offset + Device_Size(batch.first_command) * stride,
				batch.command_count,
				u32(stride),
			)
		}
	}

	vk.CmdEndRendering(commands)
}

record_tonemap_commands :: proc(
	renderer: ^Renderer,
	commands: vk.CommandBuffer,
	frame_data: Frame_Data,
) {
	color_texture, color_ok := render_targets_get_texture(
		&renderer.render_targets,
		renderer.swapchain_target,
	)
	if !color_ok {
		return
	}

	color_attachment_info := vk.RenderingAttachmentInfo {
		sType       = .RENDERING_ATTACHMENT_INFO,
		imageView   = color_texture.full_view.handle,
		imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
		storeOp     = .STORE,
		loadOp      = .DONT_CARE,
	}

	extent := vk.Extent2D {
		width  = color_texture.extent.width,
		height = color_texture.extent.height,
	}

	render_info := vk.RenderingInfo {
		sType = .RENDERING_INFO,
		renderArea = {offset = {0, 0}, extent = extent},
		layerCount = 1,
		colorAttachmentCount = 1,
		pColorAttachments = &color_attachment_info,
	}

	vk.CmdBeginRendering(commands, &render_info)
	defer vk.CmdEndRendering(commands)

	viewport := vk.Viewport {
		x        = 0.0,
		y        = 0.0,
		width    = f32(extent.width),
		height   = f32(extent.height),
		minDepth = 0.0,
		maxDepth = 1.0,
	}
	vk.CmdSetViewport(commands, 0, 1, &viewport)

	scissor := vk.Rect2D {
		offset = {0, 0},
		extent = extent,
	}
	vk.CmdSetScissor(commands, 0, 1, &scissor)

	input_target, input_target_ok := render_targets_get_index(
		&renderer.render_targets,
		renderer.hdr_target,
	)
	if !input_target_ok {
		return
	}
	constants := Tonemapping_Constants {
		input_target   = input_target,
		exposure       = frame_data.exposure,
		encode_srgb    = !format_is_srgb(color_texture.format),
		dither_enabled = b32(format_is_quantized(color_texture.format)),
		dither_levels  = f32(format_quantization_levels(color_texture.format)),
	}
	switch op in frame_data.tonemapping {
	case Clamp_Tonemapping:
		constants.kind = .Clamp
	case Pbr_Neutral_Tonemapping:
		constants.kind = .Pbr_Neutral
	case Agx_Tonemapping:
		constants.kind = .Agx
		constants.agx_look = op.look.? or_else AGX_BASIC_LOOK
	case Reinhard_Tonemapping:
		white_point := op.white_point.? or_else math.INF_F32
		constants.kind = .Reinhard
		constants.reinhard_k = 1 / (white_point * white_point)
	case Reinhard_Luminance_Tonemapping:
		white_point := op.white_point.? or_else math.INF_F32
		constants.kind = .Reinhard_Luminance
		constants.reinhard_k = 1 / (white_point * white_point)
	}

	vk.CmdPushConstants(
		commands,
		renderer.pipelines.layout,
		vk.ShaderStageFlags_ALL,
		0,
		size_of(constants),
		&constants,
	)

	descriptor_sets := []vk.DescriptorSet {
		textures_get_sampler_set(renderer.textures),
		textures_get_texture_set(renderer.textures),
		render_targets_get_sampler_set(renderer.render_targets),
		render_targets_get_texture_set(renderer.render_targets),
	}
	vk.CmdBindDescriptorSets(
		commands,
		.GRAPHICS,
		renderer.pipelines.layout,
		0,
		u32(len(descriptor_sets)),
		raw_data(descriptor_sets),
		0,
		nil,
	)

	vk.CmdBindPipeline(
		commands,
		.GRAPHICS,
		pipelines_get(&renderer.pipelines, renderer.tonemap_pipeline),
	)

	vk.CmdDraw(commands, 3, 1, 0, 0)
}
