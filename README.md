# Destructible Maker

**Break anything in your Godot 4 game, with no lag.** Right-click a model, choose **Make Destructible**, blow it up.

Free (CC BY 4.0) by **Blythe Rutherford**. Use it in any project, including commercial games; just credit
"Destructible Maker by Blythe Rutherford".

- Any model: `.glb`, `.gltf`, `.fbx`, `.obj`, `.blend`, `.dae`, scenes, CSG, or a model already in your scene. The format is detected by itself.
- A blast costs about a millisecond: the pieces are baked once in the editor, so nothing is built mid-game.
- Exact collision: doorways, windows and hollow parts stay open, before and after breaking.
- Broken insides match the outside colour by themselves (or pick a colour or your own material).
- Broken pieces fall and vanish, fall and stay as solid rubble, or vanish at once: your choice.
- Floors fall when the walls under them go. Bullet damage with HP per piece. Character heads and limbs pop off.
- Multiplayer-ready: the host decides what breaks, late joiners get the broken state.
- Updates itself: the editor tells you when a new version is out and installs it in one click.

## Install

- **Godot Asset Library:** open the **AssetLib** tab in Godot, search "Destructible Maker", Download, Install.
- **itch.io:** <https://blytherutherford.itch.io/destructible-maker>
- **This repo:** copy `addons/destructible_maker` into your project's `addons` folder.

Then tick **Destructible Maker** in **Project > Project Settings > Plugins**.

## Use

1. Right-click a model (in the 3D view, the Scene dock or the FileSystem) and choose **Make Destructible**.
   It bakes right away.
2. Adjust the piece size and other settings in the **Destructible** dock if you like: it re-bakes by itself.
3. Call `DestructionServer.explode(position)` from your rocket, grenade or bullet.

The full guide is in [addons/destructible_maker/README.md](addons/destructible_maker/README.md), and the
changes in [CHANGELOG.md](addons/destructible_maker/CHANGELOG.md).

Works on Godot 4.4 and newer.
