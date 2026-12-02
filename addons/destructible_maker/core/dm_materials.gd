@tool
class_name DMMaterials
extends RefCounted
## Turns ordinary materials into "piece mask" materials for the baked pieces mesh.
## StandardMaterial3D / ORMMaterial3D: copied onto the mask shader (common settings).
## ShaderMaterial (spatial): the mask code is injected into a copy of its shader.

const MASK_SHADER_PATH := "res://addons/destructible_maker/runtime/piece_mask.gdshader"

const TEMPLATE := """shader_type spatial;
render_mode blend_mix, depth_draw_opaque, {CULL}, diffuse_burley, specular_schlick_ggx;

// Destructible Maker piece mask shader.
// Every vertex stores its piece index in UV2.x. The mask texture has one texel
// per piece: 1 = shown, 0 = hidden (the piece's vertices collapse to a point).
uniform sampler2D dm_piece_mask : filter_nearest, repeat_disable;
uniform int dm_mask_width = 1;

uniform vec4 albedo : source_color = vec4(1.0);
uniform sampler2D texture_albedo : source_color, filter_linear_mipmap, repeat_enable;
uniform float roughness : hint_range(0.0, 1.0) = 1.0;
uniform sampler2D texture_roughness : hint_default_white, filter_linear_mipmap, repeat_enable;
uniform float metallic : hint_range(0.0, 1.0) = 0.0;
uniform vec4 metallic_texture_channel = vec4(1.0, 0.0, 0.0, 0.0);
uniform vec4 roughness_texture_channel = vec4(1.0, 0.0, 0.0, 0.0);
uniform sampler2D texture_ambient_occlusion : hint_default_white, filter_linear_mipmap, repeat_enable;
uniform vec4 ao_texture_channel = vec4(1.0, 0.0, 0.0, 0.0);
uniform float ao_light_affect = 0.0;
uniform bool use_ao = false;
uniform float specular : hint_range(0.0, 1.0) = 0.5;
uniform sampler2D texture_metallic : hint_default_white, filter_linear_mipmap, repeat_enable;
uniform vec4 emission : source_color = vec4(0.0, 0.0, 0.0, 1.0);
uniform float emission_energy = 1.0;
uniform bool emission_multiply = false;
uniform sampler2D texture_emission : source_color, hint_default_black, filter_linear_mipmap, repeat_enable;
uniform vec3 uv1_scale = vec3(1.0);
uniform vec3 uv1_offset = vec3(0.0);
uniform bool use_vertex_color = false;
{EXTRA_UNIFORMS}
void vertex() {
	UV = UV * uv1_scale.xy + uv1_offset.xy;
	int dm_idx = int(UV2.x + 0.5);
	float dm_m = texelFetch(dm_piece_mask, ivec2(dm_idx % dm_mask_width, dm_idx / dm_mask_width), 0).r;
	if (dm_m < 0.5) {
		VERTEX = vec3(0.0);
	}
}

void fragment() {
	vec4 dm_tex = texture(texture_albedo, UV);
	vec3 dm_col = albedo.rgb * dm_tex.rgb;
	if (use_vertex_color) {
		dm_col *= COLOR.rgb;
	}
	ALBEDO = dm_col;
	METALLIC = metallic * dot(texture(texture_metallic, UV), metallic_texture_channel);
	ROUGHNESS = roughness * dot(texture(texture_roughness, UV), roughness_texture_channel);
	if (use_ao) {
		AO = dot(texture(texture_ambient_occlusion, UV), ao_texture_channel);
		AO_LIGHT_AFFECT = ao_light_affect;
	}
	SPECULAR = specular;
	vec3 dm_etex = texture(texture_emission, UV).rgb;
	EMISSION = (emission_multiply ? emission.rgb * dm_etex : emission.rgb + dm_etex) * emission_energy;
{EXTRA_FRAGMENT}}
"""

const MASK_SNIPPET := """
	// Destructible Maker piece mask (injected).
	{
		int dm_idx = int(UV2.x + 0.5);
		float dm_m = texelFetch(dm_piece_mask, ivec2(dm_idx % dm_mask_width, dm_idx / dm_mask_width), 0).r;
		if (dm_m < 0.5) {
			VERTEX = vec3(0.0);
		}
	}
"""

const MASK_UNIFORMS := "\nuniform sampler2D dm_piece_mask : filter_nearest, repeat_disable;\nuniform int dm_mask_width = 1;\n"


static func build_code(cull := "cull_back", normal_map := false, alpha_mode := 0) -> String:
	var extra_u := ""
	var extra_f := ""
	if normal_map:
		extra_u += "uniform sampler2D texture_normal : hint_normal, filter_linear_mipmap, repeat_enable;\nuniform float normal_scale = 1.0;\n"
		extra_f += "\tNORMAL_MAP = texture(texture_normal, UV).rgb;\n\tNORMAL_MAP_DEPTH = normal_scale;\n"
	if alpha_mode == 1:
		extra_u += "uniform float alpha_scissor_threshold = 0.5;\n"
		extra_f += "\tALPHA = albedo.a * dm_tex.a;\n\tALPHA_SCISSOR_THRESHOLD = alpha_scissor_threshold;\n"
	elif alpha_mode == 2:
		extra_f += "\tALPHA = albedo.a * dm_tex.a;\n"
	return TEMPLATE.replace("{CULL}", cull).replace("{EXTRA_UNIFORMS}", extra_u).replace("{EXTRA_FRAGMENT}", extra_f)


## The default interior (broken inside) material.
static func default_interior() -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = Color(0.42, 0.38, 0.34)
	m.roughness = 1.0
	m.resource_name = "Interior"
	return m


## The inside material used when none is set: coloured per vertex from the outside surface next to
## each cut face (see DMBaker._colour_interiors), with a light grain so cut faces aren't flat.
static func blended_interior() -> StandardMaterial3D:
	var m := coloured_interior(Color.WHITE)
	m.vertex_color_use_as_albedo = true
	m.resource_name = "Interior (matches outside)"
	return m


## A plain inside material of one colour, with the same light grain.
static func coloured_interior(c: Color) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = Color(c.r, c.g, c.b, 1.0)
	m.albedo_texture = grain_texture()
	m.roughness = 1.0
	m.resource_name = "Interior (colour)"
	return m


static var _grain: ImageTexture


## A small, tiling, light-grey grain (the same every bake).
static func grain_texture() -> ImageTexture:
	if _grain != null:
		return _grain
	var n := 64
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var base := PackedFloat32Array()
	base.resize(n * n)
	for i in n * n:
		base[i] = rng.randf()
	var img := Image.create(n, n, false, Image.FORMAT_RGB8)
	for y in n:
		for x in n:
			# Soften the noise a little (average with the wrapped neighbours) so it reads as grain, not static.
			var v := 0.0
			for d in [Vector2i(0, 0), Vector2i(1, 0), Vector2i(0, 1), Vector2i(-1, 0), Vector2i(0, -1)]:
				v += base[((y + d.y + n) % n) * n + (x + d.x + n) % n]
			v = 0.84 + 0.16 * (v / 5.0)
			img.set_pixel(x, y, Color(v, v, v))
	img.generate_mipmaps()
	_grain = ImageTexture.create_from_image(img)
	_grain.resource_name = "inside_grain"
	return _grain


static func _shader_for(cache: Dictionary, cull: String, normal_map: bool, alpha_mode: int) -> Shader:
	var key := "%s|%s|%d" % [cull, normal_map, alpha_mode]
	if cache.has(key):
		return cache[key]
	var sh: Shader
	if cull == "cull_back" and not normal_map and alpha_mode == 0 and ResourceLoader.exists(MASK_SHADER_PATH):
		sh = load(MASK_SHADER_PATH)
	else:
		sh = Shader.new()
		sh.code = build_code(cull, normal_map, alpha_mode)
	cache[key] = sh
	return sh


## Returns a material that hides pieces through the mask. `cache` shares shaders between calls.
static func make_mask_material(src: Material, cache: Dictionary) -> Material:
	if src is ShaderMaterial:
		var inj := _inject(src as ShaderMaterial)
		if inj != null:
			return inj
	if src == null:
		var plain := ShaderMaterial.new()
		plain.shader = _shader_for(cache, "cull_back", false, 0)
		return plain
	if not (src is BaseMaterial3D):
		# Unknown material type: fall back to a neutral mask material.
		var neutral := ShaderMaterial.new()
		neutral.shader = _shader_for(cache, "cull_back", false, 0)
		return neutral
	var b := src as BaseMaterial3D
	var cull := "cull_back"
	if b.cull_mode == BaseMaterial3D.CULL_DISABLED:
		cull = "cull_disabled"
	elif b.cull_mode == BaseMaterial3D.CULL_FRONT:
		cull = "cull_front"
	var normal_map := b.normal_enabled and b.get_texture(BaseMaterial3D.TEXTURE_NORMAL) != null
	var alpha_mode := 0
	if b.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR:
		alpha_mode = 1
	elif b.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA or b.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_DEPTH_PRE_PASS:
		alpha_mode = 2
	var m := ShaderMaterial.new()
	m.resource_name = (b.resource_name if b.resource_name != "" else "Material") + " (pieces)"
	m.shader = _shader_for(cache, cull, normal_map, alpha_mode)
	m.set_shader_parameter("albedo", b.albedo_color)
	var at := b.get_texture(BaseMaterial3D.TEXTURE_ALBEDO)
	if at:
		m.set_shader_parameter("texture_albedo", at)
	m.set_shader_parameter("roughness", b.roughness)
	# glTF and FBX imports pack roughness and metalness into one texture (green and blue).
	var rt := b.get_texture(BaseMaterial3D.TEXTURE_ROUGHNESS)
	var mt0 := b.get_texture(BaseMaterial3D.TEXTURE_METALLIC)
	var ao := b.get_texture(BaseMaterial3D.TEXTURE_AMBIENT_OCCLUSION)
	var r_ch := _channel(b.roughness_texture_channel)
	var m_ch := _channel(b.metallic_texture_channel)
	var ao_ch := _channel(b.ao_texture_channel)
	if b is ORMMaterial3D:
		var orm := b.get_texture(BaseMaterial3D.TEXTURE_ORM)
		if orm:
			rt = orm
			mt0 = orm
			ao = orm
			r_ch = Vector4(0, 1, 0, 0)
			m_ch = Vector4(0, 0, 1, 0)
			ao_ch = Vector4(1, 0, 0, 0)
	if rt:
		m.set_shader_parameter("texture_roughness", rt)
	m.set_shader_parameter("roughness_texture_channel", r_ch)
	m.set_shader_parameter("metallic_texture_channel", m_ch)
	if b.ao_enabled and ao:
		m.set_shader_parameter("use_ao", true)
		m.set_shader_parameter("texture_ambient_occlusion", ao)
		m.set_shader_parameter("ao_texture_channel", ao_ch)
		m.set_shader_parameter("ao_light_affect", b.ao_light_affect)
	m.set_shader_parameter("metallic", b.metallic)
	m.set_shader_parameter("specular", b.metallic_specular)
	var mt := mt0
	if mt:
		m.set_shader_parameter("texture_metallic", mt)
	if b.emission_enabled:
		m.set_shader_parameter("emission", b.emission)
		m.set_shader_parameter("emission_energy", b.emission_energy_multiplier)
		var et := b.get_texture(BaseMaterial3D.TEXTURE_EMISSION)
		if et:
			m.set_shader_parameter("texture_emission", et)
			# glTF and most imports multiply the emission colour by the texture; adding them turns it white.
			m.set_shader_parameter("emission_multiply", b.emission_operator == BaseMaterial3D.EMISSION_OP_MULTIPLY)
	m.set_shader_parameter("uv1_scale", b.uv1_scale)
	m.set_shader_parameter("uv1_offset", b.uv1_offset)
	m.set_shader_parameter("use_vertex_color", b.vertex_color_use_as_albedo)
	if normal_map:
		m.set_shader_parameter("texture_normal", b.get_texture(BaseMaterial3D.TEXTURE_NORMAL))
		m.set_shader_parameter("normal_scale", b.normal_scale)
	if alpha_mode == 1:
		m.set_shader_parameter("alpha_scissor_threshold", b.alpha_scissor_threshold)
	return m


static func _channel(c: int) -> Vector4:
	match c:
		BaseMaterial3D.TEXTURE_CHANNEL_GREEN:
			return Vector4(0, 1, 0, 0)
		BaseMaterial3D.TEXTURE_CHANNEL_BLUE:
			return Vector4(0, 0, 1, 0)
		BaseMaterial3D.TEXTURE_CHANNEL_ALPHA:
			return Vector4(0, 0, 0, 1)
		BaseMaterial3D.TEXTURE_CHANNEL_GRAYSCALE:
			return Vector4(0.333333, 0.333333, 0.333333, 0)
	return Vector4(1, 0, 0, 0)


static func _inject(src: ShaderMaterial) -> ShaderMaterial:
	if src.shader == null:
		return null
	var code := src.shader.code
	var re := RegEx.new()
	re.compile("shader_type\\s+spatial\\s*;")
	var st := re.search(code)
	if st == null:
		return null
	if code.contains("dm_piece_mask"):
		var same := ShaderMaterial.new()
		same.shader = src.shader
		_copy_params(src, same)
		return same
	code = code.substr(0, st.get_end()) + MASK_UNIFORMS + code.substr(st.get_end())
	var vre := RegEx.new()
	vre.compile("void\\s+vertex\\s*\\(\\s*\\)\\s*\\{")
	var vm := vre.search(code)
	if vm == null:
		code += "\nvoid vertex() {" + MASK_SNIPPET + "}\n"
	else:
		var depth := 1
		var i := vm.get_end()
		while i < code.length() and depth > 0:
			var ch := code[i]
			if ch == "{":
				depth += 1
			elif ch == "}":
				depth -= 1
			i += 1
		if depth != 0:
			return null
		var close := i - 1
		code = code.substr(0, close) + MASK_SNIPPET + code.substr(close)
	var sh := Shader.new()
	sh.code = code
	var m := ShaderMaterial.new()
	m.resource_name = src.resource_name + " (pieces)"
	m.shader = sh
	_copy_params(src, m)
	return m


static func _copy_params(from: ShaderMaterial, to: ShaderMaterial) -> void:
	for u in from.shader.get_shader_uniform_list(true):
		var nm: String = u.name
		var v = from.get_shader_parameter(nm)
		if v != null:
			to.set_shader_parameter(nm, v)
