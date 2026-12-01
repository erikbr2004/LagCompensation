# LagCompensation for SWAT 4

Server-side lag compensation for **SWAT 4 (base game, v1.1)** multiplayer.
Players do **not** need to install anything: unmodified clients can join a server
running this mod.

Version **1.0.4**

---

## What it does

In stock SWAT 4 the server decides whether a bullet hits using the target's
**current** position. A player with high ping sees everyone slightly in the past,
so a shot that was on target on their screen can miss on the server.

This mod makes the server evaluate each shot fired by a remote player at the
moment that player actually saw it:

```
shot time = now - (round trip time + one server frame)
```

The idea is the same as the lag compensation used in Counter-Strike and other
modern shooters: if the target was under the crosshair on the shooter's screen,
the hit is registered.

## How it works

1. `LagCompensationManager` (package `LagCompensation`, server only) records the
   position, body rotation (yaw), crouch/lean state and crouch animation
   progress of every player about 100 times per second (64 samples per player).
2. The weapon base classes `SwatEquipment.ClipBasedWeapon` and
   `SwatEquipment.RoundBasedWeapon` route `BallisticFire()` through a small hook,
   `SwatEquipment.LagCompensationHook`.
3. For every target that moved, turned or crouched since the shot time, the
   bullet ray is carried by the same transform the target's body went through
   (translation, rotation around the target and, for players who crouched or
   stood up, a vertical scale that keeps the feet on the feet and the eyes on
   the eyes) and traced against the target's current body. This is equivalent
   to shooting at the past position, orientation and height, but **no actor is
   ever moved**, so there are no side effects on physics, volumes or triggers.
4. The world is still traced with the original ray, so walls keep blocking
   bullets and penetration keeps working.
5. All impacts are sorted along the original ray and handed to the stock
   `FiredWeapon.HandleBallisticImpact()`. Damage, armor, helmets, penetration and
   effects are exactly the game's own.

When the hook is not present (clients, standalone games, servers without the
mod), the stock `BallisticFire()` runs unchanged.

### Crouching

When a player crouches, the head goes down about 40 units in two steps:

- the collision center drops 16 units at once (collision height 68 -> 52),
  which the position rewind covers;
- the crouch animation lowers the model's eyes another 24 units, from 98 to 58
  units above the feet (`PawnModelApparentBaseEyeHeight` and
  `PawnModelApparentCrouchEyeHeight` in `SwatPawn.ini`).

The mod follows the animation over `CrouchTransitionTime` seconds and scales
the bullet's height between the two poses. A shot at the head of a player who
was standing on the shooter's screen is tested against the head of the player
now crouching, and the other way around. This applies to players only
(`bCompensateCrouch`); AI pawns keep the 1.0.2 behavior.

### Chat announcement

While players are on the server, the mod tells them in the chat that it is
running:

> LagCompensation v1.0.4 by «|IF|»ImLosT: your shots are checked against what
> you saw on your screen.

The title is teal and bold, the author's name keeps the clan colors and the
rest is white. The message is sent once 60 seconds after every map load, then
every `AnnouncementInterval` seconds (5 minutes by default), and never while the
server is empty. It uses the game's own `Caption` message type, which stock
clients print in the chat with its colors, so players still need nothing. The
text is fixed; `bShowAnnouncement=False` turns it off.

## Why unmodified clients can still join

| Concern | How it is handled |
|---|---|
| Package version mismatch | `LagCompensation.u` is flagged `ServerSideOnly` and is **not** in `ServerPackages`, so it is never sent to clients. |
| Modified `SwatEquipment.u` | Rebuilt with UCC's conform step against the retail file (`SystemConform`). It keeps the **same GUID** as the original (`0c9771cf-bbfb-4180-b351-c7454103666f`); the new code is appended as generation 2, which older clients ignore. |
| Config MD5 anti-cheat ("unexpected number of configuration files") | No new `.ini` file is created. Settings live in `Swat4DedicatedServer.ini` / `Swat4.ini`, which the game excludes from that check (Admin Mod uses the same approach). |
| Server browser | `Version.ini` is untouched (`ModName=SWAT 4`), so the server is listed for everyone. |

## Requirements

- SWAT 4 base game, v1.1 (`Content\System`). The Stetchkov Syndicate expansion
  is **not** supported.
- The server's retail `Content\System\SwatEquipment.u` must be the same file the
  mod was conformed against:
  - size: 361,062 bytes
  - SHA1: `CBA6AC8E063A9EEEDC8C1D1AB90B239712D62EF7`

  Check it with:
  ```
  certutil -hashfile "Content\System\SwatEquipment.u" SHA1
  ```
  If it differs, rebuild the mod using your own retail file (see
  [Building from source](#building-from-source)).

## Installation

Already running an older version? See
[Upgrading from an older version](#upgrading-from-an-older-version).

### Option A - run from the mod folder (recommended)

1. Create a `LagCompensation` folder inside your SWAT 4 folder, next to
   `Content`, and put the `.bat` files from the release in it.
2. Create `LagCompensation\System\` and copy into it all `*.ini`, `*.int` and
   `shaders.spk` from your `Content\System`, plus `LagCompensation.u` and
   `SwatEquipment.u` from the release.
3. In `LagCompensation\System\Startup.ini`, set (one line):

   ```ini
   FilePath=..\System;..\Content\Scenarios;..\Content\Maps;..\..\Content\System;..\..\Content\Scenarios;..\..\Content\Maps;..\..\Content\Test\Maps
   ```

   so the mod's packages are found before the retail ones.
4. Apply the two changes from [Server configuration](#server-configuration) to
   `LagCompensation\System\Swat4DedicatedServer.ini`.
5. Start the server with `LaunchLagCompensationServer.bat`
   (or `LaunchLagCompensation.bat` to host a non-dedicated server).

No retail file is touched.

### Option B - install into `Content\System` (e.g. game hosting)

1. Back up `Content\System\SwatEquipment.u`.
2. Copy `SwatEquipment.u` and `LagCompensation.u` into `Content\System`.
3. Apply the changes from [Server configuration](#server-configuration) to
   `Content\System\Swat4DedicatedServer.ini`.
4. Do **not** create a `LagCompensation.ini` and do **not** add anything to
   `ServerPackages`.

To uninstall, restore the backed up `SwatEquipment.u` and remove the
`ServerActors` line.

### Check that it is running

The server log (`Swat4DedicatedServer.log`) should contain, on every map load:

```
Log: Spawning: LagCompensation.LagCompensationManager
```

The mod's own messages (`LagCompensation 1.0.4: enabled=True ...` and the
`bLogShots` output) are script logs, which SWAT 4 hides by default. To see them,
comment out this line in `[Core.System]` of the server ini:

```ini
;Suppress=ScriptLog
```

## Upgrading from an older version

Only the server is updated; players don't need to do anything. Your server ini
and its settings are kept, since the release contains no `.ini` files.

1. Stop the server.
2. Open the folder that has the mod's `.u` files: `LagCompensation\System\`
   (Option A) or `Content\System\` (Option B).
3. Save a copy of the old `LagCompensation.u`, so you can roll back. If you
   used Option B, leave the backup of the original `SwatEquipment.u` you made
   when installing as it is: you need it to uninstall.
4. Copy the new files from the release into that folder:
   - **From 1.0.1, 1.0.2 or 1.0.3:** only `LagCompensation.u`.
     `SwatEquipment.u` has not changed since 1.0.1.
   - **From 1.0.0:** `LagCompensation.u` and `SwatEquipment.u`. Then move the
     settings from `LagCompensation.ini` into the
     `[LagCompensation.LagCompensationManager]` section of the server ini and
     delete `LagCompensation.ini`. While that file exists, unmodified clients
     can't connect ("unexpected number of configuration files").
5. Start the server and [check that it is running](#check-that-it-is-running).
   With script logs enabled, the startup line shows the version:
   `LagCompensation 1.0.4: enabled=True rotation=True crouch=True ...` (1.0.1
   printed `LagCompensation: enabled=True ...`, without a version).

The new settings are optional; missing keys use the defaults listed in
[Server configuration](#server-configuration). 1.0.4 adds `bShowAnnouncement`
(on by default) and `AnnouncementInterval`; 1.0.3 added `bCompensateCrouch`
(on by default) and `CrouchTransitionTime`; 1.0.2 added `bCompensateRotation`
(on by default) and `bLogPoseChangesOnly`. In the
`[LagCompensation.LagCompensationManager]` section:

- to turn off the [chat announcement](#chat-announcement), add
  `bShowAnnouncement=False`;
- to keep the 1.0.2 hit detection, add `bCompensateCrouch=False`;
- to keep the 1.0.1 hit detection, also add `bCompensateRotation=False`.

To go back to an older version, stop the server and put the old
`LagCompensation.u` back. Older versions ignore the settings added after them.

## Server configuration

In `Swat4DedicatedServer.ini` (or `Swat4.ini` for a non-dedicated server):

1. Under `[Engine.GameEngine]`, next to the other `ServerActors` lines:

   ```ini
   ServerActors=LagCompensation.LagCompensationManager
   ```

2. Add this section at the end of the file:

   ```ini
   [LagCompensation.LagCompensationManager]
   bEnabled=True
   MaxRewindTime=0.5
   PingScale=1.0
   ExtraRewindTime=0.0
   bAddServerFrameTime=True
   bUseServerMeasuredPing=True
   SampleInterval=0.01
   TeleportDistance=512
   bCompensateAI=True
   bCompensateRotation=True
   bCompensateCrouch=True
   CrouchTransitionTime=0.25
   bLogShots=False
   bLogPoseChangesOnly=False
   bShowAnnouncement=True
   AnnouncementInterval=300
   ```

| Setting | Default | Description |
|---|---|---|
| `bEnabled` | `True` | Master switch. |
| `MaxRewindTime` | `0.5` | Maximum rewind in seconds. Players with a higher ping are only compensated up to this value. It also limits abuse of a faked high ping. |
| `PingScale` | `1.0` | Fraction of the round trip time that is rewound. |
| `ExtraRewindTime` | `0.0` | Extra seconds added to every rewind. |
| `bAddServerFrameTime` | `True` | Adds the average server frame time (the shot is processed one frame after it arrives). |
| `bUseServerMeasuredPing` | `True` | Uses the server's own ping measurement, falling back to the scoreboard ping. |
| `SampleInterval` | `0.01` | Seconds between position samples. History length = 64 x this value. |
| `TeleportDistance` | `512` | A position jump larger than this (Unreal units) resets a player's history (respawns). |
| `bCompensateAI` | `True` | Also compensates AI pawns (COOP suspects and civilians). |
| `bCompensateRotation` | `True` | Also rewinds the target's body rotation (yaw). `False` behaves like 1.0.1 (position only). |
| `bCompensateCrouch` | `True` | Also corrects the height of players who crouched or stood up (see [Crouching](#crouching)). `False` behaves like 1.0.2. |
| `CrouchTransitionTime` | `0.25` | Seconds the crouch/stand animation takes; the height correction follows it. `0.25` is the engine's default blend time for movement animations. |
| `bLogShots` | `False` | Logs compensated hits to the server log, for tuning (requires `Suppress=ScriptLog` to be commented out). |
| `bLogPoseChangesOnly` | `False` | With `bLogShots`, only logs hits on targets whose crouch/lean state changed within the rewind window or whose height was corrected. |
| `bShowAnnouncement` | `True` | Names the mod and its author in the players' chat (see [Chat announcement](#chat-announcement)). Only while players are on the server and `bEnabled` is `True`. |
| `AnnouncementInterval` | `300` | Seconds between announcements, after the first one 60 seconds into the map. Values below `30` are raised to `30`. With `bLogShots`, every announcement is logged. |

All settings are optional; missing keys use the defaults above.

### Tuning

Enable `bLogShots` and test with a high-ping player shooting a running target.
If shots still need to be led ahead of the target, increase `ExtraRewindTime`
(for example `0.03` to `0.05`). If odd hits register behind the target, lower
`PingScale`.

### Measuring pose changes and the crouch correction

Lean is **not** rewound and the crouch correction is an approximation (see
[Known limitations](#known-limitations)), so both are logged. With `bLogShots`
enabled, every time a compensated bullet reaches its target the server logs a
line like:

```
LagCompensation: hit Shooter -> Target rewound 120ms, moved 35uu, turned 12deg, pose standing -> standing, region torso [pose changed 3/57]
LagCompensation: POSE CHANGED Shooter -> Target rewound 300ms, moved 16uu, turned 3deg, pose standing -> crouched, region head, eyes 98 -> 58uu, changed 260ms ago, 1.0.2: miss [pose changed 4/58]
```

- `region` is the body region the bullet hit.
- `POSE CHANGED` marks hits where the target's crouch/lean state at any moment
  between the shot time and now differs from its current state.
- `eyes A -> Buu` appears when the crouch correction was applied: the height of
  the target's eyes above its feet on the shooter's screen and now.
  `changed Xms ago` is when the target crouched or stood up.
- `1.0.2: ...` is what the 1.0.2 transform (without the crouch correction)
  would have hit: `miss` or a body region.
- A `CROUCH MISS` line marks a bullet that missed with the crouch correction
  although 1.0.2 would have hit the target, in the region shown:

  ```
  LagCompensation: CROUCH MISS Shooter -> Target rewound 150ms, moved 16uu, turned 0deg, pose standing -> crouched, eyes 98 -> 79uu, changed 120ms ago, 1.0.2: torso
  ```

- `[pose changed X/Y]` is the running count for the current map: X of the Y
  compensated hits were on a target whose pose changed.
- Every 100 compensated hits a summary line is logged with that percentage and
  the crouch correction counts: hits that 1.0.2 would have missed, hits on
  another body region than 1.0.2, and misses that 1.0.2 would have hit.
- Set `bLogPoseChangesOnly=True` to log only the hits whose pose changed or
  whose height was corrected (the `CROUCH MISS` and summary lines are still
  logged).

Counts are per bullet (each shotgun pellet counts) and reset on every map load.
If the correction works, hits that 1.0.2 would have missed clearly outnumber
the `CROUCH MISS` lines.

### Network settings worth checking

These are stock engine settings, unrelated to the mod, but SWAT 4's 2005 defaults
can make movement feel laggy even at low ping:

- Server, `[IpDrv.TcpNetDriver]`: set `MaxInternetClientRate=32000`. Without it,
  players connecting by IP can be capped at about 7,000 bytes/s.
- Client, `Swat4.ini`: `[Engine.Player] ConfiguredInternetSpeed=32000` and
  `[Engine.LevelInfo] bCapFramerate=True`.

## Building from source

The SWAT 4 script compiler (UCC) builds incrementally and needs the source code
of **every** package listed in `EditPackages`. You need the official SWAT 4 SDK
and your own copy of the game.

1. Copy the SDK's `Source\Unreal` and `Source\Game` folders into
   `LagCompensation\Source\` (do not overwrite the mod's files; see
   [Repository layout](#repository-layout)).
2. Create `LagCompensation\SystemConform\` and copy the retail `.u` files from
   `Content\System` into it (at least `SwatEquipment.u`). UCC conforms rebuilt
   packages against these files, which is what keeps the retail GUID.
3. Copy all `*.ini`, `*.int` and `shaders.spk` from `Content\System` into
   `LagCompensation\System\`, then set:
   - `Startup.ini`:
     `FilePath=..\System;..\Content\Scenarios;..\Content\Maps;..\..\Content\System;..\..\Content\Scenarios;..\..\Content\Maps;..\..\Content\Test\Maps`
   - `StartupUCC.ini` (**must be a single line**):
     `FilePath=..\Source\Game\System;..\Source\Unreal\System;..\Content;..\..\Content;..\..\Content\System;..\..\Content\Classes`
   - `Default.ini` and `UCC.ini`: add `EditPackages=LagCompensation` at the end
     of the `EditPackages` list.
4. Run `CompileLagCompensation.bat`. Expected output:

   ```
   Conforming: SwatEquipment            (only when SwatEquipment changed)
   Success - 0 error(s), 0 warning(s)
   ```

   The warning `Failed to load '..\SystemConform\LagCompensation.u'` is normal
   (the package is new, there is no original to conform to).

**Never** delete or replace the files in `SystemConform` after a release: without
them a rebuilt `SwatEquipment.u` gets a new GUID and unmodified clients can no
longer join.

## Repository layout

```
LagCompensation/
  README.md
  CompileLagCompensation.bat        builds the packages
  LaunchLagCompensationServer.bat   dedicated server with the mod
  LaunchLagCompensation.bat         game with the mod (non-dedicated host)
  Source/
    Game/
      LagCompensation/Classes/
        LagCompensationManager.uc   the lag compensation (server only)
        LagCompensation.upkg        marks the package ServerSideOnly
      SwatEquipment/Classes/
        LagCompensation/LagCompensationHook.uc   new: hook interface
        Bases/ClipBasedWeapon.uc                 modified: BallisticFire hook
        Bases/RoundBasedWeapon.uc                modified: BallisticFire hook
```

Compiled packages (`LagCompensation.u`, `SwatEquipment.u`) are distributed in
the release archive, not in the repository.

## Known limitations

- Lean and the direction the upper body aims are not rewound. Lean is measured
  instead (see
  [Measuring pose changes](#measuring-pose-changes-and-the-crouch-correction)).
- The crouch correction is vertical only, and applies to players only. The
  legs fold rather than move down, the crouched head may be a little ahead of
  the standing one, and `CrouchTransitionTime` is the engine's default blend
  time, not a value measured in SWAT 4. AI pawns keep the 1.0.2 behavior.
- Taser, pepper spray, the pepperball launcher and grenades use their own logic
  and are not compensated.
- AI shooters and the host of a non-dedicated server have no latency, so they
  are not compensated (they do not need it).
- Base game only; The Stetchkov Syndicate is not supported.

## Changelog

### 1.0.4
- Chat announcement (`bShowAnnouncement`, `AnnouncementInterval`): while
  players are on the server, the chat shows "LagCompensation v1.0.4 by
  «|IF|»ImLosT: your shots are checked against what you saw on your screen."
  60 seconds after every map load and then every 5 minutes. Stock clients
  show it without any download.
- Hit detection is the same as in 1.0.3.
- `SwatEquipment.u` is unchanged from 1.0.1. Upgrading only requires replacing
  `LagCompensation.u`; the new settings are optional.

### 1.0.3
- Crouching and standing up are now compensated for players
  (`bCompensateCrouch`, `CrouchTransitionTime`): the bullet's height is scaled
  between the pose the shooter saw and the current one, following the crouch
  animation. 1.0.2 only covered the 16 units the collision center drops.
- With `bLogShots`, hit lines show the body region hit. For corrected targets
  they also show the eye heights and what 1.0.2 would have hit, and
  `CROUCH MISS` lines show bullets that only 1.0.2 would have landed.
- `SwatEquipment.u` is unchanged from 1.0.1. Upgrading only requires replacing
  `LagCompensation.u`; the new settings are optional.

### 1.0.2
- Body rotation (yaw) is now rewound together with the position
  (`bCompensateRotation`).
- Crouch/lean state is recorded; hits on targets whose pose changed within the
  rewind window are counted and logged (`bLogShots`, `bLogPoseChangesOnly`).
- Hit logging now happens when the bullet actually reaches the target, after
  walls and other obstacles have been resolved.
- `SwatEquipment.u` is unchanged from 1.0.1. Upgrading only requires replacing
  `LagCompensation.u`; the new settings are optional.

### 1.0.1
- Settings moved into `Swat4DedicatedServer.ini` / `Swat4.ini`. A separate
  `.ini` file made unmodified clients fail to connect ("unexpected number of
  configuration files").

### 1.0.0
- First release: position-based lag compensation.

## Credits and license

- Built with the official SWAT 4 SDK by Irrational Games.
- `ClipBasedWeapon.uc` and `RoundBasedWeapon.uc` are SDK files with small
  modifications; SWAT 4 and its SDK are property of their respective owners.
  This repository does not redistribute the SDK or the game's packages.
