shader_type spatial;
render_mode blend_mix, depth_draw_opaque, cull_back, diffuse_burley, specular_schlick_ggx;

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
}
