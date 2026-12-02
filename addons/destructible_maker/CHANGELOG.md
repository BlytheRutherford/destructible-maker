# Changelog

## 1.1.0 (2026-12-02)

Update recommended for everyone. Re-bake your objects afterwards to get the new collision.

**No more invisible walls.** Standing pieces now collide with their own shape instead of a convex hull.
On ten real models (glTF and FBX: a castle, vehicles, weapons, characters, scanned props) rays hit
collision where nothing was drawn 30–54% of the time; now 0%. Rigid props get one shape per piece instead
of one hull round the whole object, and lose collision where pieces break off.

**One right-click does it all.** Right-click an object in the 3D view, the Scene dock or the
FileSystem, choose **Make Destructible**, and it bakes straight away with settings picked from the
object's size. The dock shows the settings: change the piece size or anything else and it re-bakes by
itself (untick **Bake automatically** to bake only on demand). The crack preview now stays on the model
(it used to fill the model's whole bounding box, and briefly showed the previous object's lines).

**Choose what broken pieces do.** New **Broken pieces** setting: *Fall, then vanish* (as before), *Fall
and stay* (they land and stay as solid rubble you can walk on), or *Vanish at once*.

**Any model, any format, found by itself.**
- Right-click works on a model already in your scene (its root node), groups of meshes and CSG, not only
  on a single `MeshInstance3D`.
- The FileSystem menu offers every format Godot can import: `.glb`, `.gltf`, `.fbx`, `.obj`, `.blend`,
  `.dae`, `.tscn`, and formats added by other importer plugins.
- The dock names what it found ("FBX model, 3 meshes, 12k triangles") and picks Rigid or Static and a
  piece size from the object's size.
- Mirrored parts (negative scale, common in FBX files) no longer come out inside out.
- Models made of hundreds of parts no longer fail (materials are shared, up to 250).
- Clear messages when Godot can't import a `.blend` or `.fbx`.

**Big models bake fast.** Very detailed models are simplified first (*Max triangles*, default 60 000),
and cutting only looks at nearby triangles. A 98k-triangle castle: 32 s → 10 s. A 315k-triangle AI model:
now 6 s (it used to take minutes).

**Looks right after breaking.** Broken pieces read roughness, metalness and ambient occlusion from the
right texture channels (glTF and FBX pack them into one texture), so they no longer look shinier or duller
than the unbroken model.

**Faster blasts.** Debris shapes have at most 42 points and parked debris is kinematic: spawning debris is
about three times cheaper.

**Also:**
- Update check: the dock tells you when a new version is out and can install it for you.
- `reset()` on the host is sent to clients.
- `damage_at()` skips far sections (faster bullets on big objects).
- Skinned meshes with an empty skeleton path (the parent skeleton) are found for character parts.
- New licence: CC BY 4.0. Free for any use; credit "Destructible Maker by Blythe Rutherford".

## 1.0.0 (2026-11-30)

First release.
