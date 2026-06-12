#[compute]
#version 450

// HALF-RESOLUTION volumetric cloud raymarch (pass A of the cloud compositor).
//
// Port of shaders/clouds.gdshader into a compute pass dispatched at half the
// internal render resolution. The measured cost of the full-screen fragment
// raymarch was ~half the frame at spawn altitude; marching ¼ of the pixels
// buys most of that back while the upsample pass (clouds_upsample.glsl)
// rebuilds full resolution. Reads the FULL-RES scene depth (the reason this
// is a CompositorEffect and not a SubViewport: depth can be shared here) to
// clip the march at terrain/water exactly like the original shader.
//
// Output: rgba16f, PREMULTIPLIED scattered light in rgb, coverage in a —
// composited as color' = color·(1−a) + rgb by pass B.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 0) uniform restrict writeonly image2D half_img;
layout(set = 0, binding = 1) uniform sampler2D depth_tex;

layout(set = 0, binding = 2, std140) uniform Params {
	mat4 inv_proj;          // clip → view
	mat4 cam_xform;         // view → world (camera transform)
	mat4 planet_basis_inv;  // world → planet-local rotation (mat3 in mat4)
	vec4 planet_center_r;   // xyz planet_center, w planet_radius
	vec4 shell;             // x inner, y outer, z TIME, w quality
	vec4 sun_dir;           // xyz sun direction (travel), w drift_speed
	vec4 sun_color;         // xyz, w coverage
	vec4 cloud_color;       // xyz, w density_mul
	vec4 shadow_color;      // xyz, w detail_strength
	vec4 scales;            // x cloud_scale, y detail_scale, z shadow_detail_dist, w unused
	vec4 sizes;             // xy full res, zw half res
} P;

const int MAX_MARCH_STEPS = 36;

float hash3(vec3 p) {
	p = fract(p * vec3(0.1031, 0.1030, 0.0973));
	p += dot(p, p.yzx + 33.33);
	return fract((p.x + p.y) * p.z);
}

float vnoise(vec3 p) {
	vec3 i = floor(p);
	vec3 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	float n000 = hash3(i + vec3(0, 0, 0));
	float n100 = hash3(i + vec3(1, 0, 0));
	float n010 = hash3(i + vec3(0, 1, 0));
	float n110 = hash3(i + vec3(1, 1, 0));
	float n001 = hash3(i + vec3(0, 0, 1));
	float n101 = hash3(i + vec3(1, 0, 1));
	float n011 = hash3(i + vec3(0, 1, 1));
	float n111 = hash3(i + vec3(1, 1, 1));
	return mix(
		mix(mix(n000, n100, f.x), mix(n010, n110, f.x), f.y),
		mix(mix(n001, n101, f.x), mix(n011, n111, f.x), f.y),
		f.z);
}

float fbm(vec3 p) {
	float t = 0.0;
	float a = 0.5;
	for (int i = 0; i < 5; i++) {
		t += vnoise(p) * a;
		p = p * 2.07 + vec3(13.0, 7.0, 19.0);
		a *= 0.52;
	}
	return t;
}

float cloud_density(vec3 wp) {
	vec3 rel = wp - P.planet_center_r.xyz;
	float r = length(rel);
	vec3 rel_local = mat3(P.planet_basis_inv) * rel;
	float inner = P.shell.x;
	float outer = P.shell.y;
	float mid = (inner + outer) * 0.5;
	float half_span = max((outer - inner) * 0.5, 1.0);
	float vfall = clamp(1.0 - abs(r - mid) / half_span, 0.0, 1.0);
	vfall = smoothstep(0.0, 0.25, vfall);
	if (vfall <= 0.0) {
		return 0.0;
	}
	float t = P.shell.z;
	vec3 sp = rel_local * P.scales.x + vec3(t * P.sun_dir.w, 0.0, t * P.sun_dir.w * 0.7);
	float base = fbm(sp);
	float coverage = P.sun_color.w;
	if (base <= coverage) {
		return 0.0;
	}
	float detail = fbm(rel_local * P.scales.y);
	float n = base - P.shadow_color.w * (1.0 - detail);
	float d = smoothstep(coverage, coverage + 0.55, n) * vfall;
	return d * P.cloud_color.w;
}

vec2 ray_sphere(vec3 ro, vec3 rd, vec3 ce, float ra) {
	vec3 oc = ro - ce;
	float b = dot(oc, rd);
	float c = dot(oc, oc) - ra * ra;
	float h = b * b - c;
	if (h < 0.0) {
		return vec2(1.0, -1.0);
	}
	h = sqrt(h);
	return vec2(-b - h, -b + h);
}

void main() {
	ivec2 hp = ivec2(gl_GlobalInvocationID.xy);
	ivec2 hsize = ivec2(P.sizes.zw);
	if (hp.x >= hsize.x || hp.y >= hsize.y) {
		return;
	}
	// Full-res UV at the centre of this half-res pixel's 2×2 footprint.
	vec2 uv = (vec2(hp) + 0.5) / vec2(hsize);

	// Reconstruct the world view ray (same math as the spatial shader, with
	// the same top-left-origin Y flip).
	vec4 ndc = vec4(uv.x * 2.0 - 1.0, -(uv.y * 2.0 - 1.0), 1.0, 1.0);
	vec4 vdir = P.inv_proj * ndc;
	vdir.xyz /= vdir.w;
	vec3 ro = P.cam_xform[3].xyz;
	vec3 rd = normalize(mat3(P.cam_xform) * vdir.xyz);

	vec3 planet_center = P.planet_center_r.xyz;
	float inner = P.shell.x;
	float outer = P.shell.y;

	vec2 outer_hit = ray_sphere(ro, rd, planet_center, outer);
	if (outer_hit.y < 0.0) {
		imageStore(half_img, hp, vec4(0.0));
		return;
	}
	float t_enter = max(outer_hit.x, 0.0);
	float t_exit = outer_hit.y;

	// Clip at the real scene surface (reverse-Z: 0 = sky / no occluder).
	// IMPORTANT: P.inv_proj is the CPU-side GL-convention projection inverse
	// (z in [-1,1]), but the depth buffer stores Vulkan reverse-Z in [0,1]
	// (1 = near, 0 = far). Convert before unprojecting — plugging the raw
	// value in reconstructed a phantom occluder mid-frustum that clipped the
	// clouds along a camera-dependent plane (the "cloud layer detaches from
	// the planet when looking around" bug).
	float scene_depth_ndc = textureLod(depth_tex, uv, 0.0).r;
	if (scene_depth_ndc > 0.0) {
		float z_gl = 1.0 - 2.0 * scene_depth_ndc;   // reverse-Z [0,1] → GL [-1,1]
		vec4 dn = vec4(uv.x * 2.0 - 1.0, -(uv.y * 2.0 - 1.0), z_gl, 1.0);
		vec4 vpos = P.inv_proj * dn;
		vpos.xyz /= vpos.w;
		vec3 wp = (P.cam_xform * vec4(vpos.xyz, 1.0)).xyz;
		t_exit = min(t_exit, length(wp - ro));
	}
	if (t_exit <= t_enter) {
		imageStore(half_img, hp, vec4(0.0));
		return;
	}

	vec3 to_sun = -normalize(P.sun_dir.xyz);
	float seg = t_exit - t_enter;
	float q = clamp(P.shell.w, 0.3, 1.0);
	float dt = max((outer - inner) / (26.0 * q), seg / (float(MAX_MARCH_STEPS) * q));
	int steps = int(clamp(ceil(seg / dt), 1.0, float(MAX_MARCH_STEPS)));
	float jitter = (hash3(vec3(vec2(hp), 11.7)) - 0.5) * 0.3;
	float light_step = (outer - inner) / 4.0;

	float cos_view_sun = dot(rd, to_sun);
	float g = 0.55;
	float forward_lobe = (1.0 - g * g) / pow(1.0 + g * g - 2.0 * g * cos_view_sun, 1.5);
	forward_lobe = clamp(forward_lobe, 0.5, 3.0);

	float transmittance = 1.0;
	vec3 scattered = vec3(0.0);
	for (int i = 0; i < MAX_MARCH_STEPS; i++) {
		if (i >= steps) { break; }
		float t = t_enter + (float(i) + 0.5 + jitter) * dt;
		vec3 pos = ro + rd * t;
		float dens = cloud_density(pos);
		if (dens > 0.001) {
			float ls = 0.0;
			ls += cloud_density(pos + to_sun * light_step * 1.0);
			ls += cloud_density(pos + to_sun * light_step * 2.5) * 0.7;
			if (t < P.scales.z && q > 0.55) {
				ls += cloud_density(pos + to_sun * light_step * 5.0) * 0.4;
			}
			float light = exp(-ls * 2.5);
			float a = 1.0 - exp(-dens * dt);
			float hf = clamp((length(pos - planet_center) - inner) / max(outer - inner, 1.0), 0.0, 1.0);
			float vfactor = mix(0.55, 1.35, hf);
			vec3 col = mix(P.shadow_color.xyz, P.cloud_color.xyz, light) * vfactor;
			scattered += transmittance * a * col;
			transmittance *= (1.0 - a);
			if (transmittance < 0.02) {
				break;
			}
		}
	}

	vec3 mid_pos = ro + rd * ((t_enter + t_exit) * 0.5);
	vec3 radial = normalize(mid_pos - planet_center);
	float day = smoothstep(-0.25, 0.25, dot(radial, to_sun));
	scattered *= mix(1.0, forward_lobe, 0.35 * day);

	float alpha = 1.0 - transmittance;
	if (alpha < 0.01) {
		imageStore(half_img, hp, vec4(0.0));
		return;
	}
	// PREMULTIPLIED: rgb is the scattered light ready to add over color·(1−a).
	vec3 lit = scattered * P.sun_color.xyz * max(day * 1.15, 0.02);
	imageStore(half_img, hp, vec4(lit, alpha));
}
