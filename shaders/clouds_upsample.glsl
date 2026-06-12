#[compute]
#version 450

// Pass B of the cloud compositor: upsample the half-res cloud buffer to full
// resolution and composite it over the scene color (premultiplied blend:
// color' = color·(1−a) + cloud_rgb). Bilinear taps are softened by the cloud
// medium itself (no hard edges), so a full bilateral upsample isn't needed;
// the depth-clipped march in pass A already keeps cloud off the terrain.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict image2D color_img;
layout(set = 0, binding = 1) uniform sampler2D half_tex;

layout(push_constant, std430) uniform Push {
	vec2 full_size;
	vec2 reserved;
} pc;

void main() {
	ivec2 p = ivec2(gl_GlobalInvocationID.xy);
	if (p.x >= int(pc.full_size.x) || p.y >= int(pc.full_size.y)) {
		return;
	}
	vec2 uv = (vec2(p) + 0.5) / pc.full_size;
	vec4 cloud = textureLod(half_tex, uv, 0.0);   // bilinear hardware upsample
	if (cloud.a < 0.003) {
		return;
	}
	vec4 color = imageLoad(color_img, p);
	color.rgb = color.rgb * (1.0 - cloud.a) + cloud.rgb;
	imageStore(color_img, p, color);
}
