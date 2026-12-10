# Castle of Illusion for macOS (native port)

A native **Apple Silicon** port of *Disney Castle of Illusion Starring Mickey Mouse*, the 2014 Mac
App Store release by Feral Interactive (SEGA Studios Australia, 2013). It runs on **macOS 15 or
later** with **Metal**.

The original Mac game is a 32-bit Intel app. Rosetta 2 has no 32-bit support, so it cannot run on
current macOS. This port does not emulate it. It **recompiles the original binary ahead of time**
into C, which Xcode compiles natively for arm64. Native Swift and C code replaces the parts of
the platform underneath the game: Direct3D 9, input, audio output, and the Windows, Steam and
Feral layers.

![Title screen](Screenshots/title.webp)

![Enchanted Forest](Screenshots/enchanted-forest.webp)

![The apple chase](Screenshots/apple-chase.webp)

## You need your own copy of the game

This repository contains **no code or data of the original game**.
- **At build time:** the recompiler reads the game binary from your copy and writes the C sources
  into Xcode's build folder, never into the project.
- **At run time:** the port reads the game data (`data.pak`) in place from the same copy.

The port expects Feral's Mac App Store version, `Castle of Illusion.app`: version 1.0, Feral build
55267, with the bundle id `com.feralinteractive.castleofillusion`. It checks that the bundle is
this game and that the executable is the original 32-bit Intel build.

## Status

The game is **playable** at 60 fps: title, menus, cutscenes, the castle hub and the levels, with
sound, music, saves and controllers.

| Area | State |
| --- | --- |
| Graphics | Direct3D 9 and D3DX on Metal. The game's 80 compiled `fx_2_0` effects are translated to Metal shaders. Shaders and pipelines are prepared ahead of time, so there are no stalls in play. |
| Video menu | Resolution, Full Screen (macOS full screen in its own Space), AntiAlias (4× MSAA) and Brightness all work. |
| Sound | The game's own FMOD Ex mixer, recompiled like the rest of the game, plays through CoreAudio. |
| Keyboard | The game's own PC controls (see below). |
| Controllers | Pads that macOS supports (Xbox, DualShock 4, DualSense, Switch Pro, MFi) go through the GameController framework. The PlayStation 3 controller (DualShock 3, USB only) has its own driver, with the player LED and rumble. Only the DualShock 3 has actually been tested. |
| Rumble | Supported. **Controller → Test Rumble** in the menu bar checks it. Rumble on the DualShock 3 is not confirmed yet. |
| Saves | Saving and loading work; a save from the original Mac game can be brought over (see below). |

**Deliberate changes from the original:**
- **Mouse pointer:** the game takes no mouse input, so the pointer is hidden while it is over the
  game window. Over the title bar, the menu bar and other apps it is the normal arrow. The
  optional first-person camera (see Controls) uses the mouse to look around.
- **Key-press hints** ("Press Space to jump", "Press Esc to skip") fade after 30 seconds. The
  original kept them on screen until Mickey left the hint's area or the cutscene ended. Menu
  prompts are unchanged.

**Known limits:**
- The DualShock 3 works over USB only, because macOS does not pair it over Bluetooth.
- The Enchanted Forest and the castle hub have been checked most closely; the later worlds have
  been played less.

## Building

**Requirements:**
- A Mac with Apple Silicon and macOS 15 or later.
- Xcode. The project uses folder-synchronised groups and was built with Xcode 27.2.
- Your copy of `Castle of Illusion.app`.

**Steps:**
1. Put the game at `OriginalAssets/Castle of Illusion.app`, next to the `CastleOfIllusion`
   folder. To keep it elsewhere, change the build setting `COI_GAME_APP` instead.
2. Open `CastleOfIllusion/CastleOfIllusion.xcodeproj`.
3. Under **Signing & Capabilities**, choose your own team for the `CastleOfIllusion` target.
4. Build and run the **CastleOfIllusion** scheme. Debug and Release are both optimised and run
   at full speed.

The first build translates about 19,000 game functions and takes a few minutes. After that, only
what changed is rebuilt. Both configurations build with **zero warnings**.

**Third-party code:** none, only Apple's frameworks. FMOD Ex, Bullet and tinyxml2 are part of the
original binary and are recompiled from your copy along with the game.

## Running

**Choosing the game:**
- **From Xcode:** the scheme passes the game's location as a launch argument
  (`-GameAppPath "<path to Castle of Illusion.app>"`).
- **Started on its own:** the app asks for `Castle of Illusion.app` the first time and remembers
  the choice.

**Saves and settings** go to `~/Library/Application Support/CastleOfIllusion/`:

| File | What |
| --- | --- |
| `RemoteStorage/Metagame.dat` | The save game. |
| `registry.txt` | Game options the PC version kept in the Windows registry. |
| `display.txt` | Resolution, full screen and antialiasing. |
| `pipelines.txt` | Metal pipelines learned on this Mac, prepared at the next start. |

**Bringing over a save from the original Mac game:** quit the port, then copy (do not move)

    ~/Library/Containers/com.feralinteractive.castleofillusion/Data/Library/Application Support/Feral Interactive/Castle of Illusion/SaveData/Metagame.dat

to `~/Library/Application Support/CastleOfIllusion/RemoteStorage/Metagame.dat`. The main menu
then offers **Continue**.

### Controls

**Keyboard:** the game's controls screen lists three layouts.

| Layout | Move | Jump | Throw |
| --- | --- | --- | --- |
| 1 (default) | Arrow keys | Space | Ctrl |
| 2 | E, S, D, F | Space | Ctrl |
| 3 | Arrow keys | X | S |

Return confirms. Esc goes back, pauses, or skips a cutscene.

**App shortcuts:**

| Shortcut | Action |
| --- | --- |
| ⌃⌘F | Full screen |
| ⌃⌘P | First-person camera on or off |
| ⌘M | Minimise |
| ⌘H | Hide |
| ⌘Q | Quit |

The window title shows the frame rate.

### First-person camera (experimental)

**View ▸ First-Person Camera** (⌃⌘P) puts the camera in Mickey's head. It is off by default,
and the game is unchanged while it is off.

| Input | In first person |
| --- | --- |
| Mouse | Looks around. The pointer is locked to the window while first person is on; switching to another app frees it. |
| W, A, S, D | Move relative to where you look. On the side-scrolling paths Mickey still only moves along the path. |
| C | Ducks, like ↓ or the stick held down. |
| Left click | Throws. |
| Arrow keys, Space, Ctrl, pads | As usual. In the 3D areas the game makes them relative to the view. |

Until you move the mouse, the view simply turns with Mickey. The view sinks while Mickey ducks
or slides. As in the original, he can only duck on the side-scrolling paths, not in the 3D
areas. Cutscenes, level starts, deaths and respawns keep the game's own camera.

The levels were built to be seen from the side, so first person shows their edges and missing
backs, and the forest's light shafts can turn the view almost white up close.

## How it works

| Part | Where | What it does |
| --- | --- | --- |
| Recompiler | `CastleOfIllusion/Tools/coirecomp` | Reads the i386 Mach-O and decodes every function (checked against `objdump`), then writes C for the game, the engine and the bundled libraries: 18,842 functions in 128 shards. Feral's Direct3D/OpenGL layer, Lua, CryptoPP and the Cocoa code are left out and replaced natively. A short hook list lets the port wrap a single game function. |
| Loader and runtime | `CastleOfIllusion/Runtime` | Maps the binary into a guest address space and runs the static initialisers and `WinMain` on a game thread. Provides libc, pthreads, C++ runtime, Win32, Steam and Feral platform functions. |
| Direct3D 9 on Metal | `Runtime/Direct3D` | Devices, resources, render states and effects. The effect translator turns D3D9 shader bytecode into Metal Shading Language. |
| Input | `Runtime/Input` | Keyboard to DirectInput; GameController and the DualShock 3 to XInput; rumble. |
| Audio | `Runtime/Audio` | A CoreAudio output unit for FMOD's recompiled mixer. |
| App | `CastleOfIllusion/App` | Window, Metal layer, full screen, menus, the game locator. |

## License

The port's own source code and documentation are released under the [MIT License](LICENSE).

**The license does not cover:**
- **The game:** its code, data, music, characters and artwork. That includes the C sources the
  recompiler writes from your copy at build time; they stay in Xcode's build folder and are not
  part of this project.
  
## Legal

*Castle of Illusion Starring Mickey Mouse* is © SEGA and © Disney. This is an unofficial
project, not affiliated with or endorsed by SEGA, Disney or Feral Interactive. It contains no
game code or assets and works only with a copy of the game you own.
