# Destructible Maker

Break anything in your Godot 4 game, with no lag when it breaks.

You bake an object once in the editor. In the game, a blast only flips a few pixels in a small mask texture
and turns off a few collision shapes. Nothing is built or freed during the blast, so a blast costs about a
millisecond. Works on Godot 4.4 and newer (tested on 4.4.1 and 4.8 beta 5).

Free under CC BY 4.0 by **Blythe Rutherford**: use it in anything, including commercial games, and put
"Destructible Maker by Blythe Rutherford" in your credits.

## Install

**From the Asset Library (easiest, and updates come the same way):** in Godot open the **AssetLib** tab,
search "Destructible Maker", click **Download**, then **Install**.

**By hand:** copy the `destructible_maker` folder into your project's `addons/` folder.

Then open **Project > Project Settings > Plugins** and tick **Destructible Maker**. This also adds the
`DestructionServer` autoload.

## Updates

Once a day the editor checks for a newer version. When there is one, the **Destructible** dock shows a
banner: click **Update now** (it downloads and installs it, then restart the editor) or **Release notes**.
Your baked objects keep working: re-bake them to get improvements in the bake itself.
Turn the check off in **Editor Settings > Destructible Maker > Check For Updates**.

## Make something breakable

1. **Right-click** the thing to break and choose **Make Destructible**. Right-click it wherever you see
   it, with nothing to choose (the file type is detected by itself):
   - **in the 3D view**: a quick right-click on the object (holding and dragging still moves the camera);
   - in the **Scene** dock: a model you dropped in (its root node, with all its parts), a `MeshInstance3D`,
     a group of meshes or a CSG shape;
   - in the **FileSystem**: a model file (`.glb`, `.gltf`, `.fbx`, `.obj`, `.blend`, `.dae`) or a `.tscn`.
2. That's it: it bakes right away. Small things become props that fall and tumble (*Rigid*), big things
   standing structures held up from the bottom (*Static*). The object is replaced by its breakable version
   (**Ctrl+Z** brings the old one back). For a model file, a ready `.tscn` is saved next to it: drag it
   into your level.
3. Want it different? The **Destructible** dock on the right shows the settings. Change **Piece size**
   (*Chunky* to *Fine*), **Shuffle cracks**, the **Pattern** (*Uniform*, *Impact-focused*, *Layered*
   bricks) or the **Physics**, and it re-bakes by itself a moment later. Coloured lines in the 3D view show
   where it will crack. (Untick **Bake automatically** to bake only when you click **Bake**: handy for
   very big models.)
4. Press Play and call `DestructionServer.explode(position)` from your rocket or grenade.

Baked files are saved next to the source in `<name>_destructible/`. To re-bake, select the destructible
node, change settings, and click **Bake** again: the files are overwritten cleanly and the piece ids stay
the same for the same seed and size.

**Character parts (heads, limbs):** right-click a `Skeleton3D`, a `BoneAttachment3D` or a skinned mesh and
choose **Make Destructible Part**. Pick the bone, click **Bake**. Call `pop(direction, strength)` on the
`DestructiblePart3D` it adds; `reset()` brings it back.

### Settings worth knowing

- **Broken pieces**: what happens to pieces once they break off.
  - *Fall, then vanish* (default): they tumble and disappear after a few seconds.
  - *Fall and stay*: they land and stay as solid rubble you can walk on (up to `rubble_max` per object,
    200 by default; the oldest go first). `reset()` clears it.
  - *Vanish at once*: no falling pieces at all (cheapest).
  Changing it (or **Debris**) applies to the object straight away, with no re-bake.
- **Collision**: *Exact* (default) makes each standing piece collide with its own shape, so doorways,
  windows, corners and hollow parts stay open, before and after breaking. *Convex hulls* is a little cheaper
  but fills dents and openings. Rigid props and flying debris use one simple convex shape per piece.
- **Inside colour / Inside material**: what the broken insides look like. With **Match outside** on (the
  default) they take the colour of the outside next to them, from plain colours, textures and vertex
  colours: a red chair breaks red, a wooden board breaks wood-brown. They're a little darker, with a light
  grain, so the cracks still show. Untick it to pick one colour. Or drop any material in **Inside
  material** (stone, bare wood, raw metal, glowing lava): it overrides both.
- **Max triangles** (default 60 000): very detailed models (scans, AI-generated models, sculpts) are
  simplified to about this many triangles before breaking, so baking takes seconds instead of minutes.
  0 = never simplify.

## Warnings you might see

- **Mesh isn't closed – broken insides may look hollow.** The mesh has holes, so cut faces can't always be capped.
- **Very detailed model: simplified from … to … triangles.** See *Max triangles* above.
- **Piece count over 4096 – lower the piece size.** Bake is blocked above 4096 pieces.
- **The parent … has its own collision.** Remove that collision or it will keep blocking after the object breaks.

## Scripting

```gdscript
# Anything in range breaks (radius 4 + 2.5 * power when radius is left out).
DestructionServer.explode(hit_position, -1.0, power)

# One object.
var ids: PackedStringArray = $House.explode(world_pos, radius, power)
$House.damage_at(world_pos, 25.0)          # bullets: HP per piece
$House.break_pieces(["House/12", "House/13"])
$House.reset()
$House.broken_pieces = Destructible3D.BrokenPieces.FALL_AND_STAY   # or FALL_THEN_VANISH, VANISH

$House.pieces_broken.connect(func(ids): print(ids.size(), " pieces fell"))
$House.fully_destroyed.connect(func(): print("gone"))

$Character/Skeleton3D/HeadAttachment/DestructibleHead.pop(Vector3.UP, 6.0)
```

How a blast decides: pieces inside 55% of the radius always break; between 55% and 100% a piece breaks
when a hash of its id says so, so every machine gets the same answer. Pieces that lose their path to the
foundation (bottom 5% by default) fall too.

## Multiplayer

Set **Network Mode** to *Host* on the host and *Client* on clients (or tick **Multiplayer-safe IDs** when
baking, which sets Host). The host decides and sends broken ids (and resets) through the
`DestructionServer` autoload. Late joiners get the full broken state when they connect. Node paths must
match on every peer.

```gdscript
var lost := $House.get_destroyed()   # save or send
$House.apply_state(lost)             # load or receive
```

## Why it doesn't lag

- One mesh holds every piece. A small mask texture (one texel per piece) hides broken pieces in the vertex shader: a blast writes a few texels and calls `ImageTexture.update()` once.
- Until a section is hit, a clean "intact" mesh is shown instead.
- Collision: one `StaticBody3D` per section (8–16 pieces). Broken shapes are disabled, never freed.
- The blast point is turned into local space once; whole sections are skipped by their bounding box.
- Debris comes from a pool: at most 6 per blast and 28 alive, 3.6 s each, on layer 16 so it never pushes players (mask 1). Debris shapes have at most 42 points, and parked debris is kinematic, so waking it is cheap.
- Everything slow happens when you bake, in the editor: cutting, collision shapes, and the mesh data rubble
  needs. The game only loads files; debris materials and physics are warmed up at load.
- *Fall and stay* rubble: all of an object's rubble is one static body and one merged mesh (one draw call
  per material, built on a worker thread). Pieces that drop straight down are placed a few per frame.
  Measured: a blast 0.2–1 ms, no frame after it slower than a normal frame.

## Limits

- With *Fall, then vanish*, pieces past the debris budget disappear instead of tumbling. With *Fall and
  stay*, they drop straight down onto whatever is under them instead.
- Rubble positions are not synced over the network (pieces that drop straight down land the same everywhere).
- A `Rigid` object's body position is not synced over the network; use your game's own sync for that.
- Popping a character part hides everything weighted to that bone and its child bones.
- Baking runs in GDScript on a worker thread: about 1–10 s for most models.

Licence: CC BY 4.0, see LICENSE. Changes: see CHANGELOG.md.
