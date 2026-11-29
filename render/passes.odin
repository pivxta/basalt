package brender
import "base:runtime"
import "core:log"

Material_Pass_Id :: distinct u32

Fixed_Pass_Id :: distinct u32

Fixed_Pass :: struct {
	name:             string,
	target:           Graphics_Target_Id,
	raster_state:     Raster_State,
	vertex_program:   Shader_Program_Id,
	fragment_program: Maybe(Shader_Program_Id),
}

Material_Pass :: struct {
	name:       string,
	target:     Graphics_Target_Id,
	base_state: Raster_State,
	select:     Material_Pass_Select_Proc,
}

Material_Pass_Selection :: struct {
	vertex_program:   Shader_Program_Id,
	fragment_program: Maybe(Shader_Program_Id),
	raster_state:     Raster_State,
}

Material_Pass_Select_Proc :: #type proc(
	device: Device,
	shaders: ^Shaders,
	props: Material_Properties,
	identifiers: Material_Identifiers,
	base: Raster_State,
) -> Maybe(Material_Pass_Selection)

Passes :: struct {
	ctx:             Pass_Context,
	material_passes: [dynamic]Material_Pass,
	material_table:  [dynamic][dynamic]Maybe(Graphics_Pipeline_Id),
	allocator:       runtime.Allocator,
}

@(private = "file")
Pass_Context :: struct {
	shaders:   ^Shaders,
	pipelines: ^Pipelines,
	materials: ^Materials,
}

passes_init :: proc(
	passes: ^Passes,
	shaders: ^Shaders,
	pipelines: ^Pipelines,
	materials: ^Materials,
	allocator := context.allocator,
) {
	passes.allocator = allocator
	passes.material_passes = make([dynamic]Material_Pass, allocator)
	passes.material_table = make([dynamic][dynamic]Maybe(Graphics_Pipeline_Id), allocator)
	passes.ctx = {shaders, pipelines, materials}
}

passes_destroy :: proc(passes: ^Passes) {
	for row in passes.material_table {
		delete(row)
	}
	delete(passes.material_table)
	delete(passes.material_passes)
}

passes_add_material_pass :: proc(
	passes: ^Passes, 
	device: Device, 
	kind: Material_Pass,
) -> Material_Pass_Id {
	pass_id := Material_Pass_Id(len(passes.material_passes))
	append(&passes.material_passes, kind)

	columns := materials_get_variant_count(passes.ctx.materials^)
	row := make([dynamic]Maybe(Graphics_Pipeline_Id), columns, passes.allocator)
	for &entry, variant in row {
		entry = select_material_pipeline(passes, device, pass_id, Material_Variant_Id(variant))
	}
	append(&passes.material_table, row)
	return pass_id
}

passes_add_material_variant :: proc(
	passes: ^Passes, 
	device: Device, 
	variant: Material_Variant_Id,
) {
	for &row, pass in passes.material_table {
		assert(int(variant) == len(row), "Variants must be added in order")
		append(&row, select_material_pipeline(passes, device, Material_Pass_Id(pass), variant))
	}
}

passes_get_material_pipeline :: proc(
	passes: Passes,
	kind: Material_Pass_Id,
	variant: Material_Variant_Id,
) -> Maybe(Graphics_Pipeline_Id) {
	return passes.material_table[kind][variant]
}

@(private = "file")
select_material_pipeline :: proc(
	passes: ^Passes,
	device: Device,
	pass_id: Material_Pass_Id,
	variant_id: Material_Variant_Id,
) -> Maybe(Graphics_Pipeline_Id) {
	pass := passes.material_passes[pass_id]
	shaders := passes.ctx.shaders
	pipelines := passes.ctx.pipelines
	materials := passes.ctx.materials
	variant := materials_get_variant(materials^, variant_id)
	identifiers := materials_get_identifiers(materials^, variant.type)
	selection, ok := pass.select(device, shaders, variant.props, identifiers, pass.base_state).?
	if !ok {
		return nil
	}

	pipeline_id, result := pipelines_get_or_add(
		pipelines,
		device,
		shaders^,
		{
			target = pass.target,
			vertex_program = selection.vertex_program,
			fragment_program = selection.fragment_program,
			raster_state = selection.raster_state,
		},
	)
	if result != .SUCCESS {
		log.errorf(
			"Pass '%s': pipeline for material type '%s' failed: %v",
			pass.name,
			identifiers.type_name,
			result,
		)
		return nil
	}
	return pipeline_id
}
