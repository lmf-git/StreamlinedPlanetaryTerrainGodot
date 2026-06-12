class_name Grenade
extends RigidBody3D

## Thrown explosive. Parented to the PLANET node so the trajectory co-rotates
## with the terrain (same reasoning as bullet.gd). Project gravity is 0, so
## planetary gravity is integrated manually each physics tick. After `fuse`
## seconds it asks the world for an explosion — which digs a crater, damages
## buildings, shoves rigid bodies and replicates to every peer when online.

const FUSE_SEC     := 2.8
const CRATER_RADIUS := 7.0
const GRAVITY      := 22.0

var _age := 0.0
var _world : PlanetaryWorld


func _ready() -> void:
	collision_layer = 0
	collision_mask = 1          # terrain / buildings / streets
	gravity_scale = 0.0
	mass = 0.4
	continuous_cd = true        # fast small body vs thin colliders

	var cs := CollisionShape3D.new()
	var sph := SphereShape3D.new()
	sph.radius = 0.07
	cs.shape = sph
	add_child(cs)

	var mi := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 0.07
	sm.height = 0.14
	sm.radial_segments = 12
	sm.rings = 6
	mi.mesh = sm
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.18, 0.25, 0.16)
	mat.roughness = 0.6
	mat.metallic = 0.3
	mi.material_override = mat
	add_child(mi)

	# Blinking fuse light.
	var light := OmniLight3D.new()
	light.light_color = Color(1.0, 0.25, 0.1)
	light.light_energy = 0.0
	light.omni_range = 0.8
	add_child(light)
	var tw := create_tween().set_loops()
	tw.tween_property(light, "light_energy", 2.0, 0.18)
	tw.tween_property(light, "light_energy", 0.0, 0.18)

	var n : Node = self
	while n != null and not (n is PlanetaryWorld):
		n = n.get_parent()
	_world = n as PlanetaryWorld


func _physics_process(delta: float) -> void:
	# Gravity toward the planet centre in WORLD space (linear_velocity is
	# world-space; the parent planet node sits at the planet centre).
	var parent := get_parent() as Node3D
	if parent != null:
		var down := (parent.global_position - global_position).normalized()
		linear_velocity += down * GRAVITY * delta
	_age += delta
	if _age >= FUSE_SEC:
		if _world != null:
			_world.explode(global_position, CRATER_RADIUS)
		queue_free()
