# Changelog

## 1.1.1 (2026-12-02)

**New name: Destroy Anything** (it was Destructible Maker). Only the name changes: the folder is still
`addons/destructible_maker`, and your scenes, scripts and baked objects keep working as they are.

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
and stay* (they land and stay as solid rubble you can walk on), or *Vanish at once*. Rubble stays cheap:
one static body and one merged mesh per object, built on a worker thread from data saved at bake time.

**Open models break as solids.** A head open at the neck, a helmet or a mug without a base used to
break as a paper-thin shell you could see through. Small holes are now filled before cutting (hidden
while intact, drawn with the inside material once broken); flat sheets and cards are left as they are.

**Insides match the outside.** Broken insides used to be a plain stone colour on everything. Now they take
the colour of the outside surface next to them (plain colours, textures and vertex colours), so a red chair
breaks red and a wooden board breaks wood-brown, with a light grain so cut faces aren't flat. Untick
**Match outside** to pick one colour, or set an **Inside material** to use your own.

**Glowing glTF models keep their look when broken.** Pieces of a model with an emission texture turned
solid white (the colour and the texture were added instead of multiplied).

**Smoother editor.** Make Destructible on an object that is already destructible bakes it again. Bake
progress shows at the top of the dock. The crack preview hides when nothing is selected and when its
model's scene is closed.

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
- New licence: CC BY 4.0. Free for any use; credit "Destroy Anything by Blythe Rutherford".

## 1.0.0 (2026-11-30)

First release.
