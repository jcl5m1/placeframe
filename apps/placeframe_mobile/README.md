# Placeframe mobile (Flutter)

A lightweight Placeframe client for iOS and Android without Unity: **localization** and **capture**, no AR view.
Almost all code is shared Dart; each platform adds one small native module that streams camera frames from the
platform's AR tracking (ARKit / ARCore), because localization needs the camera intrinsics and capture needs a pose
for every frame.
Unlike `apps/CaptureTool` (Unity, which captures with the ZED box), it needs only the phone.

## What it does

- **Log in** to a Placeframe server (Keycloak password grant, client `placeframe-api`, realm `placeframe-dev`; the
  same flow as the Unity client).
- **Localize**: choose maps near your GPS position (`GET /localization-maps` with position + radius) or from all
  maps, then localize live, one request in flight at a time. With a server that offers tracked localization
  (`POST /localize/track`, frames sent with their AR odometry pose and a session id), the server keeps the
  candidate places and returns the most probable pose; otherwise the app uses single-frame `POST /localize` and
  aligns each match to the AR odometry itself. Shows a top-down view: the map's points near the phone's height
  (`GET /reconstructions/{id}/points`), the phone's path registered to the map, and the localizations; the pose
  updates at 10 Hz from AR odometry between localizations.
- **Floor plan**: with a map-updater (`PF_MAPPER_URL`, or the setting), the app gets the map's vector floor plan
  (`GET <mapper>/maps/<map id>/floorplan`, schema `placeframe.floorplan/1`) with the same token and draws it over
  the slices. It shows the level the phone is on: the phone's height along the plan's `gravity_up`, minus a 1.4 m
  holding height, is compared to the midpoints between the level floors. On stairs, the level changes only 0.35 m
  past a midpoint. Layer switches under the view (walls, walkable area, rooms, objects, object names, stairs and
  hazards, walking graph, map points) are kept on the phone. A map without a floor plan (404) shows the slices
  only.
- **Spoken directions** (task #43, for blind and low-vision users): with a floor plan, a panel at the top of the
  Localize screen: choose a destination by voice or from a list (your points of interest, the nearest room of each
  kind, all rooms), route style direct / along walls, "Where am I?", "Repeat". The route comes from the
  map-updater (`POST <mapper>/maps/<map id>/route`); the guidance engine (`lib/guidance.dart`, pure Dart) runs on
  the phone and speaks clock-face turns, stairs and hazard warnings, doors, room changes, arrival, off-route and
  wrong-way corrections and "position uncertain" through Android TTS with vibration patterns (`lib/voice.dart`,
  `Voice.kt`). Offline replay of recorded walks: `dart run tool/guidance_replay.dart` (placeframe-insta360
  research/spoken_directions).
- **Points of interest** (task #78, for blind users): under the directions panel. **Add point** opens the speech
  dialog for a name, saves the point at the phone's map position (map frame x, y, z and the floor plan level) and
  says "Saved: kitchen sink, in the kitchen. You have 3 points here." **Points by voice** understands "list points",
  "delete <name>" and "rename <name> to <new name>". **My points** lists the points with Rename and Delete buttons.
  Every action and every error is spoken (for example "Not localized yet, so I cannot place the point"). Without
  speech recognition, a text field asks for the name. The points are kept per map on the phone and uploaded to the
  map-updater (`GET`/`POST <mapper>/maps/<map id>/pois`, `PATCH`/`DELETE <mapper>/maps/<map id>/pois/<poi id>`,
  schema `placeframe.pois/1`); changes made offline wait in a queue on the phone and upload in order later. The
  spoken destination request uses them: `PoiStore.forMap(mapId).pois`, `match(phrases)`, `Poi.routeGoal`. The
  route endpoint also accepts `{"poi": id}` or `{"poi_name": name}` as start or goal.
- **Walk replay** (task #79): the walk path uses the camera height smoothed along the walk (median over 1.5 s).
  Under the top-down view: Play / Pause / Stop, speed 1×, 4×, 16×, and a scrubber; a tap on the path selects a
  point. While the walk plays or is paused part way, the view follows the yellow marker and shows the slices, map
  points and floor level within ±1 m of the walk height there. The planned route (magenta) and the points of
  interest are drawn on the level shown.
- **Capture**: record frames + AR poses + the best GPS fix while walking, then upload (`POST /capture_sessions`),
  build (`POST /reconstructions`), follow the build status and create a map when it succeeds. The capture includes
  `location.json`, so Placeframe places the new map on the globe and **Nearby** finds it.

## Layout

| Path | What |
|---|---|
| `lib/main.dart` | UI: login, Localize, Capture, Settings |
| `lib/api.dart` | Placeframe API calls |
| `lib/auth.dart` | Keycloak login and token refresh |
| `lib/capture.dart` | Capture recording in Placeframe's capture format, tar packaging |
| `lib/ar_frames.dart` | Platform channel to the native AR frame streamers |
| `lib/floorplan.dart` | Floor plan parsing, level choice, drawing |
| `lib/geo.dart` | GPS → ECEF, poses, ARKit/ARCore → OpenCV camera axes |
| `lib/guidance.dart` | Spoken directions engine: route progress, cues, speech queue, rooms (pure Dart) |
| `lib/navigate.dart` | Directions panel, destination screen, route requests |
| `lib/poi.dart` | Points of interest: store per map, upload queue, map-updater client, name matching |
| `lib/poi_view.dart` | Add point, Points by voice, My points |
| `lib/walk_replay.dart` | Walk replay: smoothed walk height, play head, player controls |
| `lib/voice.dart` | TTS, speech recognition, vibration (Android: `Voice.kt`) |
| `android/.../ArFrameStreamer.kt` | ARCore session without a view (offscreen EGL), CPU image → JPEG |
| `ios/Runner/AppDelegate.swift` | `ArFramesPlugin`: ARKit session without a view, captured image → JPEG |

Both native modules send the same message per frame: `jpeg`, `width`, `height`, `fx`, `fy`, `cx`, `cy` (pixels, of
that image), `pose` (camera-to-world, column-major 4x4, ARKit/ARCore camera axes), `timestamp`, `tracking`.
Images are sent in sensor orientation (`orientation: TOP_LEFT`); the Dart side converts poses to Placeframe's
`OPENCV` axis convention.

## Capture format

```
manifest.json          axis_convention OPENCV, one rig, one camera (intrinsics of the first frame)
rig0/frames.csv        timestamp,tx,ty,tz,qx,qy,qz,qw  (world-from-camera, OpenCV camera axes, AR world y-up)
rig0/camera0/<ts>.jpg
location.json          best GPS fix: latitude, longitude, altitude, horizontal_accuracy, map_up_axis "y"
```

Frames with limited tracking are not recorded. Builds use Placeframe's default options unless "Use AR poses as
position priors" is on (`use_prior_position`, 2 m sigma).

## Build

Requires Flutter (stable) and, for Android, JDK 17 and the Android SDK with API 37.

```bash
flutter pub get
flutter build apk --debug          # Android (ARCore device; installs Google Play Services for AR if missing)
flutter run                        # with a device attached
```

Gradle uses a 2 GB heap and no daemon (`android/gradle.properties`). On a shared host, cap the build's memory,
for example `systemd-run --user -p MemoryMax=6G --working-directory=$PWD flutter build apk --debug`.

iOS needs a Mac with Xcode (or a cloud build service) and an Apple developer account to install on a device;
ARKit world tracking requires an iPhone/iPad with an A12 chip or newer.

## Status

- Android: compiles (`flutter build apk --debug`); not yet run on a device.
- Floor plan: unit tests and renders from the Fairhills Ct and lakehouse plans (`test/floorplan_*`); set
  `PF_SCREENSHOT_DIR` to save the renders as PNG. Not yet tested on a device.
- Points of interest and walk replay: unit and widget tests (`test/poi_*`, `test/walk_replay_test.dart`); not yet
  tested on a device.
- iOS: written but not compiled (no macOS build host was available).
- Not included: an AR view, AR content, map placement editing.
