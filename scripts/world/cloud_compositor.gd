class_name CloudCompositor
extends CompositorEffect

## Half-resolution volumetric cloud pass (the measured big GPU win: the
## full-screen fragment raymarch cost ~half the frame at spawn altitude).
##
## Pass A (shaders/clouds_half.glsl) marches the cloud shell at HALF the
## internal resolution into an rgba16f buffer, clipping against the FULL-res
## scene depth — sharing depth is why this is a CompositorEffect rather than
## a SubViewport. Pass B (clouds_upsample.glsl) bilinearly upsamples and
## composites premultiplied over the scene color. ¼ of the march invocations
## for visually equivalent clouds (the medium is soft; there are no hard
## edges for bilinear to smear).
##
## world.gd owns the parameters: it updates the plain properties below every
## frame (sun, planet centre, spin basis, world time, auto-quality) and
## toggles `enabled`. All RD resources are created lazily on the render
## thread and rebuilt when the viewport size changes.

# Per-frame parameters (set by world.gd on the main thread).
var planet_center := Vector3.ZERO
var planet_radius := 24000.0
var planet_basis_inv := Basis.IDENTITY
var cloud_inner := 24500.0
var cloud_outer := 25800.0
var sun_direction := Vector3(1, 0, 0)
var world_time := 0.0
var quality := 1.0
var sun_color := Vector3(1.0, 0.96, 0.86)
var cloud_color := Vector3(0.92, 0.93, 0.97)
var cloud_shadow_color := Vector3(0.10, 0.12, 0.18)
var coverage := 0.52
var density_mul := 1.6
var cloud_scale := 0.00045
var detail_scale := 0.008
var detail_strength := 0.16
var drift_speed := 0.004
var shadow_detail_dist := 6000.0

var _rd : RenderingDevice
var _shader_half : RID
var _pipeline_half : RID
var _shader_up : RID
var _pipeline_up : RID
var _half_tex : RID
var _half_size := Vector2i.ZERO
var _sampler : RID
var _ubo : RID


func _init() -> void:
	effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	# The project renders with MSAA — ask for the RESOLVED color/depth
	# buffers, or get_color_layer/get_depth_layer hand back multisampled
	# textures that compute can't bind as image/sampler.
	access_resolved_color = true
	access_resolved_depth = true
	_rd = RenderingServer.get_rendering_device()


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		for rid in [_half_tex, _sampler, _ubo, _shader_half, _shader_up]:
			if rid.is_valid():
				_rd.free_rid(rid)


func _ensure_resources(half: Vector2i) -> bool:
	if not _pipeline_half.is_valid():
		var f1 : RDShaderFile = load("res://shaders/clouds_half.glsl")
		var f2 : RDShaderFile = load("res://shaders/clouds_upsample.glsl")
		if f1 == null or f2 == null:
			return false
		_shader_half = _rd.shader_create_from_spirv(f1.get_spirv())
		_shader_up = _rd.shader_create_from_spirv(f2.get_spirv())
		if not _shader_half.is_valid() or not _shader_up.is_valid():
			return false
		_pipeline_half = _rd.compute_pipeline_create(_shader_half)
		_pipeline_up = _rd.compute_pipeline_create(_shader_up)
		var ss := RDSamplerState.new()
		ss.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
		ss.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
		ss.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
		ss.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
		_sampler = _rd.sampler_create(ss)
		_ubo = _rd.uniform_buffer_create(320)
	if _half_size != half:
		if _half_tex.is_valid():
			_rd.free_rid(_half_tex)
		var tf := RDTextureFormat.new()
		tf.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
		tf.width = half.x
		tf.height = half.y
		tf.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT \
			| RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		_half_tex = _rd.texture_create(tf, RDTextureView.new())
		_half_size = half
	return true


static func _pack_mat4(arr: PackedFloat32Array, p: Projection) -> void:
	for c in 4:
		var col : Vector4 = p[c]
		arr.append(col.x); arr.append(col.y); arr.append(col.z); arr.append(col.w)


static func _pack_xform(arr: PackedFloat32Array, t: Transform3D) -> void:
	for v in [t.basis.x, t.basis.y, t.basis.z]:
		arr.append(v.x); arr.append(v.y); arr.append(v.z); arr.append(0.0)
	arr.append(t.origin.x); arr.append(t.origin.y); arr.append(t.origin.z); arr.append(1.0)


static func _pack_basis(arr: PackedFloat32Array, b: Basis) -> void:
	for v in [b.x, b.y, b.z]:
		arr.append(v.x); arr.append(v.y); arr.append(v.z); arr.append(0.0)
	arr.append(0.0); arr.append(0.0); arr.append(0.0); arr.append(1.0)


static func _pack_v4(arr: PackedFloat32Array, v: Vector3, w: float) -> void:
	arr.append(v.x); arr.append(v.y); arr.append(v.z); arr.append(w)


func _render_callback(_type: int, render_data: RenderData) -> void:
	var rsb : RenderSceneBuffersRD = render_data.get_render_scene_buffers()
	var rsd : RenderSceneDataRD = render_data.get_render_scene_data()
	if rsb == null or rsd == null:
		return
	var full := rsb.get_internal_size()
	if full.x == 0 or full.y == 0:
		return
	var half := Vector2i(maxi(full.x >> 1, 1), maxi(full.y >> 1, 1))
	if not _ensure_resources(half):
		return

	# Per-frame parameter block (std140: three mat4s then eight vec4s = 320 B).
	var cam : Transform3D = rsd.get_cam_transform()
	var proj : Projection = rsd.get_cam_projection()
	var data := PackedFloat32Array()
	_pack_mat4(data, proj.inverse())
	_pack_xform(data, cam)
	_pack_basis(data, planet_basis_inv)
	_pack_v4(data, planet_center, planet_radius)
	data.append(cloud_inner); data.append(cloud_outer)
	data.append(world_time); data.append(quality)
	_pack_v4(data, sun_direction, drift_speed)
	_pack_v4(data, sun_color, coverage)
	_pack_v4(data, cloud_color, density_mul)
	_pack_v4(data, cloud_shadow_color, detail_strength)
	data.append(cloud_scale); data.append(detail_scale)
	data.append(shadow_detail_dist); data.append(0.0)
	data.append(float(full.x)); data.append(float(full.y))
	data.append(float(half.x)); data.append(float(half.y))
	_rd.buffer_update(_ubo, 0, data.size() * 4, data.to_byte_array())

	for view in rsb.get_view_count():
		var color := rsb.get_color_layer(view)
		var depth := rsb.get_depth_layer(view)

		# Pass A: half-res raymarch.
		var u_img := RDUniform.new()
		u_img.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		u_img.binding = 0
		u_img.add_id(_half_tex)
		var u_depth := RDUniform.new()
		u_depth.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
		u_depth.binding = 1
		u_depth.add_id(_sampler)
		u_depth.add_id(depth)
		var u_par := RDUniform.new()
		u_par.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
		u_par.binding = 2
		u_par.add_id(_ubo)
		var set_a := UniformSetCacheRD.get_cache(_shader_half, 0, [u_img, u_depth, u_par])

		var cl := _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(cl, _pipeline_half)
		_rd.compute_list_bind_uniform_set(cl, set_a, 0)
		@warning_ignore("integer_division")
		_rd.compute_list_dispatch(cl, (half.x + 7) / 8, (half.y + 7) / 8, 1)
		_rd.compute_list_end()

		# Pass B: upsample + composite onto the scene color.
		var u_color := RDUniform.new()
		u_color.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
		u_color.binding = 0
		u_color.add_id(color)
		var u_half := RDUniform.new()
		u_half.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
		u_half.binding = 1
		u_half.add_id(_sampler)
		u_half.add_id(_half_tex)
		var set_b := UniformSetCacheRD.get_cache(_shader_up, 0, [u_color, u_half])

		var push := PackedFloat32Array([float(full.x), float(full.y), 0.0, 0.0])
		var cl2 := _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(cl2, _pipeline_up)
		_rd.compute_list_bind_uniform_set(cl2, set_b, 0)
		_rd.compute_list_set_push_constant(cl2, push.to_byte_array(), 16)
		@warning_ignore("integer_division")
		_rd.compute_list_dispatch(cl2, (full.x + 7) / 8, (full.y + 7) / 8, 1)
		_rd.compute_list_end()
