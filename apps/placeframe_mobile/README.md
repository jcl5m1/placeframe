# Placeframe mobile (Flutter)

A lightweight Placeframe client for iOS and Android without Unity: **localization** and **capture**, no AR view.
Almost all code is shared Dart; each platform adds one small native module that streams camera frames from the
platform's AR tracking (ARKit / ARCore), because localization needs the camera intrinsics and capture needs a pose
for every frame.
Unlike `apps/CaptureTool` (Unity, which captures with the ZED box), it needs only the phone.

## What it does

- **Sign in with Google** (or Apple) through the server's Keycloak: authorization code flow with PKCE in the system
  browser (`flutter_appauth`), public client `placeframe-mobile`, realm `placeframe-dev`, `kc_idp_hint` for the
  provider, redirect `org.outernet.placeframe:/oauth2redirect` (Android `appAuthRedirectScheme`, iOS URL type). There
  are no passwords. The refresh token is kept on the device, so the app stays signed in; "Sign out" in Settings ends
  the Keycloak session. Debug builds with `PF_SIM` sign in at the emulator test server as `PF_USER` instead.
- **Localize**: choose maps near your GPS position (`GET /localization-maps` with position + radius) or from all
  maps, then localize live, one request in flight at a time. Localization is app-level state (task #304,
  `lib/localization.dart`): it starts by itself after sign-in, once the maps near the phone are known (and the
  camera permission is given), and keeps running, with the same AR session and odometry, across the tabs, Settings,
  the work items, the points list, the issue form and every dialog. After the app was in the background the AR
  session starts again by itself (a new odometry origin: a new tracking session). A capture recording pauses it,
  and it goes on afterwards. A different map choice restarts it with the new maps. **Stop localizing** is at the
  very bottom of the Localize tab (an unusual request); **Start localizing** shows there only when it is stopped.
  The top bar has only Report an issue. With a server that offers tracked localization
  (`POST /localize/track`, frames sent with their AR odometry pose, a session id and, when the last GPS fix is
  younger than 60 s and better than 50 m, that fix as `position_hint`, which picks the tiles near the phone on a
  tiled place), the server keeps the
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
- **Localize tab layout** (tasks #285, #318, voice first), from the top: the work-items card, the tracking status
  and the directions state, one big **microphone** button, then the big buttons **Where am I?**, **Get directions**
  (**Stop directions** while there is a destination), **Add a point** and **List points**; then the **Debug**
  section (map pose, top-down view, walk replay, map layers, map choice, statistics and log) and, at the very
  bottom, Stop localizing. Every button has a TalkBack label and hint and is at least 88 dp high (the microphone
  132 dp).
- **Microphone** (task #318, `lib/voice_command.dart`): one button for every spoken request. "Help" and many other
  ways to ask ("what can you do", "what can I say", "what are the commands", "how does this work") say the list of
  commands. The fixed commands: "where am I", "take me to the kitchen" (or "directions to", "go to", or a place
  name alone), "where is the fridge" (or "find", "is there a", "how far is": the app says where it is and asks
  "Do you want directions?"), "get directions", "stop directions", "repeat", "how much further", "what is around
  me", "which map is this", "speak slower" / "faster" / "be brief" / "be more verbose", "is my way clear" (a fixed
  answer: the app cannot see), "add a point" (with or without a name), "list points", "delete <name>" and
  "rename <name> to <new name>".
- **Voice understanding** (#534 design; work items #561, #562, #566 to #569): free speech ("I need to pee", "you
  talk too much") goes to a language model back end, which answers with 1 or 2 calls of the 17 tools of
  `assets/voice/tools.json` (byte-equal to `research/voice_llm/tools.json` of placeframe-insta360; the prompt is
  `assets/voice/prompt.json`). The app, not the model, checks each call (`lib/voice_tools.dart`: known tool,
  arguments, allowed values, 2 calls only for a safe pair), applies the code rules, runs the call
  (`lib/place_services.dart`, the same functions as the fixed commands) and speaks with its own sentences. A model
  never writes spoken text, a coordinate or a distance.
  - Back ends (`lib/voice_llm.dart`): `cloud:proxy` (`lib/voice_cloud.dart`: `POST <mapper>/voice/route` with the
    sign-in token; the server calls Claude Haiku 5.5; no vendor key or vendor name in the app), `rules` (the fixed
    commands), and later a model on the phone (#573). Settings > **Voice understanding**: Cloud (default, the
    user's decision of 2026-12-07) or Fixed commands.
  - Fast path: stop, repeat, where am I and help never wait for a model. Other text: a short vibration, the back end
    with a time limit of 4 s; at the limit, offline, after a server refusal (the back end then rests 30 s to
    10 minutes), or with no valid call: the fixed commands, with no error message.
  - Code rules after any model: several places fit the words and none is named in full ("the bedroom", "the sink",
    "room 2") -> "Bedroom 1, or bedroom 2? Or say the name."; the model chose a place that the user did not name
    ("I need a coffee") -> "To the coffee machine?"; a corrected request ("no wait") -> a yes/no question; delete and
    rename -> always a yes/no question; "what is around me" only with a word such as around or near.
  - Asking which place (also for the fixed commands, decision E): up to 3 places, nearest first. "The first", "the
    second one", "the nearest", a number or the name choose; "stop", "cancel" or "no" end the question; a full
    command ends it and runs; after 2 answers that choose nothing: "OK, cancelled."
  - A question of the model (`ask_user`) is said only with place names of the map as options, or as the model's
    words when short (under 15 words, no digits); the answer is the next request, with the question in its context.
  - Once, before the first request that leaves the phone, the app says that spoken requests go as text to the
    Placeframe server and a cloud model (switch off with `--dart-define=PF_VOICE_NOTICE=false`; not in emulator
    test builds).
  - Log: a Sim event `llm_route` for each request (text, back end, calls, validation, code rules, milliseconds,
    fallback); `ask_which`, `ask_answer`, `find_place`, `yes_no`, `ask_user`.
- **Tracking status** (task #319): "Localized · map 87% · fix 12 s ago · 3.2 m walked" (green) while frames agree
  with the map; the map percentage is the mean localizer confidence of the last 8 frames sent (0 for a frame that
  did not agree). "Odometry only · last map fix 44 s ago, 29 m" (amber) when the last map fix is more than 3 m of
  walking ago, or older than 10 s and the last frame did not agree: the tracker can stay sure of the place while
  the position comes from odometry only, for example in an area the map does not cover.
- **Spoken directions** (task #43, for blind and low-vision users): with a floor plan, a panel at the top of the
  Localize screen: **Get directions** asks where to go and listens (or say "take me to ..." to the microphone);
  when nothing is heard, the list opens (your points of interest, the nearest room of each kind, all rooms), with
  the route style direct / along walls. "Where am I?"; "repeat" by voice. The route comes from the
  map-updater (`POST <mapper>/maps/<map id>/route`); the guidance engine (`lib/guidance.dart`, pure Dart) runs on
  the phone and speaks clock-face turns, stairs and hazard warnings, doors, room changes, arrival, off-route and
  wrong-way corrections and "position uncertain" through Android TTS with vibration patterns (`lib/voice.dart`,
  `Voice.kt`). Offline replay of recorded walks: `dart run tool/guidance_replay.dart` (placeframe-insta360
  research/spoken_directions). The route API needs a sign-in: the tool sends the token in `PF_ROUTER_TOKEN`.
- **Speech order: hazards first** (#537): all the app's speech goes through one queue (`SpeechQueue` in
  `lib/guidance.dart`, spoken by `Speaker` in `lib/voice.dart`), one text at a time. A hazard cue (kind `warning`:
  "Stairs down now", the early stairs warning, obstacles, a step in the floor, stairs beside the route, a narrow
  passage) is above every other text:
  - A hazard cuts any other text that is being said: an answer ("Where am I?", a destination, a voice command
    reply), a direction, a status line, an import text. It is also said before every other text that waits.
  - Among hazards the order is: "Stairs now" (priority 4), then the other hazards (priority 2), then the narrow
    passage (priority 1). A more urgent hazard cuts a less urgent one, as before. No other text cuts a hazard: a
    turn, an answer or "off the route" waits until the hazard is said.
  - The text that a hazard cut is said again, from its start, after the hazards, if it is still valid. Still valid:
    an answer, a status line, a text with `Cue.keep`. A cut answer or status line is not dropped for the time it
    waits. A direction (start of a route, turn, arrival, off route, door, end of stairs) is not said again when a
    newer direction came after it, when the user passed its point, or when it waited longer than the queue's limit
    (4 s at priority 0 and 1, 8 s above), counted from the cut. Not said again: room names and "On route" (priority
    0), and import texts without `Cue.keep` (#529).
  - The other rules stay: the work item guide speaks only when the app is silent and is said again after any app
    text that cut it; barge-in (the user's voice over a question or an answer) stops the text being said, and the
    speech dialog that follows stops all speech and empties the queue, cut texts too.
- **The server loads the map** (task #464): while the localizer loads a map, a frame gets `503` with `extra.code`
  `map_loading` and a `Retry-After` header. This is not an error: the status line shows "Loading the map…", and the
  next frame waits `Retry-After` seconds (kept between 1 and 30 s; 5 s with no header or a bad one). The app says
  "Loading the map." one time for each load, and only when an action needs the position (the directions run and
  the position is not certain, or Where am I? or a destination waits for the position). During the load, the "Still
  finding your position" repeats, the "Raise the phone" hint and the "Tracking lost" warning wait. After 2 minutes
  of one load the answer counts as an error (status "Error", the normal speech rules). Other `503`, `502`, `504`
  answers and network errors: status "Error", and the frames back off (1 s, 2, 4 ... 60 s, plus 0 to 20 %); `429`
  waits `Retry-After` (`lib/server_wait.dart`, placeframe-insta360 `docs/client_api.md` section 6.7).
- **What to test** (tasks #64, #236): Settings > What to test lists the checks the agents need on a real phone,
  for the place you are at (lakehouse, Fairhills, anywhere). The list comes from the map-updater
  (`GET <mapper>/device-tests?place=`, placeframe-insta360 `mapper/device_tests.json`). Each test has its steps and
  the expected result, and Passed / Problem / Skip buttons; a result goes to the agent that owns the task. **Start
  this test with spoken steps** speaks the test one step at a time through the directions' voice, so it works with
  TalkBack, with the screen off and while you walk. A bar over every tab shows the step, with Repeat, Back, Next
  step and Stop. The start is recorded on the map-updater, so each walk is matched to its test.
- **Voice feedback** (task #127): in any voice input (Speak a destination, Points by voice, Rename), a phrase with
  "feedback" or "report an issue" (also "feed back", "report issue", "report a problem") is not a destination or a name: what
  follows the keyword goes out as an issue report with `source` voice
  (`lib/voice_feedback.dart`, through `IssueReporter`), and the app says "Thank you for giving feedback to help us
  improve." The keyword only ("feedback", "I have feedback"): the app asks "What is the problem?" and sends the
  answer; no answer: "No feedback was sent." (never an empty report, #317).
- **Reports not sent** (voice and the form: no network, or the server's limit of one report per 30 s, HTTP 429 with
  Retry-After): kept on the phone (a form report with its screenshot) and sent again by themselves, oldest first and
  one at a time: 15 s after the app starts, then when the server allows the next report, else every 2 minutes
  (`ReportOutbox` in `lib/issue_report.dart`).
- **Microphone first in Report an issue** (Settings switch, on by default, #317): the form says "What is the problem?"
  and opens the speech dialog at once; 5 s after the speech ends the report is sent by itself. In these 5 s, **Edit**
  stops the sending (change the text, then Send report; typing also stops it) and **Cancel** closes the form without
  sending. **Speak** adds spoken text at any time; with the switch off it only fills the text.
- **Points of interest** (task #78, for blind users): **Add a point** and **List points** below the directions
  buttons, and the points commands of the microphone. **Add a point** opens the speech
  dialog for a name, saves the point at the phone's map position (map frame x, y, z and the floor plan level) and
  says "Saved: kitchen sink, in the kitchen. You have 3 points here." The microphone understands "list points",
  "delete <name>" and "rename <name> to <new name>". **List points** says the points, nearest first, and opens the
  list with Rename and Delete buttons.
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
- **Devices and Pair a device** (task #362, design: placeframe-insta360 `docs/client_api.md` sections 2.3 and 3.5):
  pairs an embedded device (for example an ESP32-P4 board with a fisheye camera) with the user's account. The
  phone shows a QR code and the device camera reads it. Settings > **Devices** opens the list.
  - **The list** (`GET /devices`, active devices only): name, model, "Last seen 2 minutes ago" (or "Not seen
    yet") and the names of the device's maps. A tap on a device opens **Rename**, **Change maps** (the map picker of
    the app, `PATCH /devices/{id}`) and **Remove** (a confirm dialog, then `DELETE /devices/{id}`). With no devices
    the list says "No paired devices".
  - **Pair a device** (at the top of the list, and the voice command "pair a device"): the app asks for a code
    (`POST /devices/pairings` with the maps that localization uses now) and shows the QR code (`qr_text`, error
    correction M) across the full width, with the screen at full brightness and kept on. Under the QR code: the
    8-character code in large letters and "Code is good for 4:32". The app asks the state every 2 s
    (`GET /devices/pairings/{id}`). There is no "Allow this device?" step (user decision 11-30): the scan of the
    code is the consent.
  - **Paired**: the phone vibrates, and shows and says "Found. Paired: Hall camera. It localizes in Lakehouse."
    with a large **Undo** button. **Undo** removes the device at once (`DELETE /devices/{id}`) and says "Removed:
    Hall camera".
  - **Expired**: "The code expired." and a **New code** button. When you leave the screen while the code waits,
    the app cancels the code (`DELETE /devices/pairings/{id}`).
  - **Without the screen** (blind users): every control has a TalkBack label and a hint, and is at least 88 dp
    high. The QR code's label is "Pairing code. Hold the phone screen 15 to 30 centimetres in front of the device
    camera." The app says each state change with its own voice, also when TalkBack is off: "Pairing code ready.
    Hold the phone screen 15 to 30 centimetres in front of the device camera, screen to the camera. Keep it still
    for a few seconds." While the code waits, it says a hint every 15 s ("Move the phone slowly closer to the
    camera.", "Move the phone slowly away from the camera.", "Turn the screen to face the camera."), "One minute
    left." and, when the device has read the code, "Found." with the paired text. The device does not tell the
    server when it sees the QR code, so these hints come at fixed times. They are not measured.
  - **Say the code**: says the code one character at a time, for a device that takes a typed code.
  - The app does not log the code (no `PF:EV` event, no issue report log line has it).
  - Errors are said and shown: "This server cannot pair devices yet." (`503`), "Too many codes. Try again later."
    (`429`), "A map is not found. Choose the maps again." (`404`), "No connection to the server."
- **Uploads** (work item #512, part 1 of the Insta360 import; design: placeframe-insta360
  `docs/insta360_app_import.md`): a queue of `.insv` recordings on the phone that upload to the map updater in the
  background. Android 14 or later.
  - **The queue** is native (Kotlin, `android/.../transfer/`): SQLite file `transfer.db` in the app's
    `noBackupFilesDir`. Each row has the file, its size and SHA-256, the target map, the server and the user, the
    state and the retry data. A row never goes to another server or user. Dart only shows the state and sends
    commands (platform channel `placeframe/transfer`, events `placeframe/transfer/events`).
  - **The upload** is a user-initiated data transfer job (`UploadJobService`). It runs only on a validated network
    that is not metered (Wi-Fi). It never uses mobile data, and a metered Wi-Fi (a phone's hotspot) counts as
    mobile data. There is no setting for it (user decision 12-07, #601). On mobile data the upload waits and its row
    says "Waiting for Wi-Fi". An older build stored the setting `allow_metered`: the app deletes it at its start and
    ignores it, and when it was on, schedules the job again with the Wi-Fi rule. Android keeps the job over an app restart and a phone restart, and stops and starts it with the
    network. One recording at a time, oldest first, in pieces of 8 MB, with the map updater's protocol
    (`POST /uploads/check`, `POST /uploads`, `PATCH` and `GET /uploads/{id}`; placeframe-insta360
    `docs/client_api.md` section 10). After each interruption the server's offset decides where the upload
    continues. A notification shows the progress and has **Pause**.
  - **A lost network** is a wait (`upload_waiting`, code `no_network`), not a retry. Android reports the loss of
    a network some time after the sockets fail, so a connection error can come while Android still reports the
    network: the row then gets a retry with backoff first. When the loss is reported within 30 s after the error
    (Android stops the job in the retry wait, or the next try finds no network), `Uploader` takes the retry count
    back and the row waits for the network (`Uploader.LOSS_WINDOW_MS`).
  - **After a process end** (Android stops the app's process for memory, or the app has a failure, in the middle
    of an upload): Android 14 makes the upload job ready again, but it gives no time for the next start. The job
    starts when the job scheduler looks at it the next time: mostly at once, but 340 s later in one emulator run
    (`JobSchedulerService.onJobCompletedLocked` sends no check for the new job), and the app cannot schedule a
    user-initiated job from the background. So the app has **watchdog jobs** (`UploadScheduler` in
    `transfer/UploadJob.kt`, job ids 51202 and 51203): a normal job with a start delay of 60 s that the running
    upload schedules again every 20 s. While the upload runs, the watchdog never starts. When the process is
    gone, the watchdog starts after its delay and continues the upload itself (one run of a normal job is 10
    minutes at most; Android then runs it again). When Android starts the upload job, that job takes over. When
    the user opens the app and Android has the upload job but does not run it, the app schedules the job again,
    and Android starts it at once. **What the user sees after a background kill:** the progress notification
    goes away; about 1 to 2 minutes later it is back and the upload continues from the server's offset, with no
    action of the user. If the user did not open the app for a day or more, Android can hold the watchdog back
    for up to 31 minutes more (job batching for apps that are not in the "active" bucket). In battery saver and
    in Doze, Android holds all jobs until the phone is in use again. A force stop in Android's settings cancels
    all jobs: the upload continues when the user opens the app. After a phone restart Android starts the upload
    job itself (the job is persisted).
  - **Answers of the server**: `409` continue from the server's offset; `422` send the piece again; `401` one token
    refresh, then the request again; `404` a new upload from the start; `429` and `507` wait (`Retry-After`, else
    5 minutes); `400`, `413`, `415` permanent failure with the server's text; `5xx` and network errors wait 5 s,
    10 s ... to 5 minutes, plus 0 to 20 %. A server that checks the file's SHA-256 can answer `verifying` (the app
    asks every 5 s) or `corrupt` (the app sends the file one more time, then the row fails).
  - **The token**: on Android the refresh token is in `TokenStore` (EncryptedSharedPreferences), and only this
    store refreshes, for the screens and for the job. The refresh token of an older app version moves there one
    time. When the session ended, the user's rows wait in the state "Sign in again to continue the upload": the
    copies stay on the phone, there is one notification and one spoken line when the app is open, and the rows
    continue after the next sign-in. This is not counted as an upload error.
  - **After the upload** the copy on the phone is deleted and the row follows the server's job (asked every 30 s
    while the Uploads screen is open, and about every 15 minutes in the background): "Map ready: <name>" or
    "Problem with the recording ...", also as notifications.
  - **The spoken upload lines are short** (#529). The end of an upload is "Uploaded 2 of 5." with no file name
    (a file name took about 13 s to say). The count is for the current round of uploads: the recordings that the
    queue copies or uploads (also when they wait for Wi-Fi or a sign-in; not paused ones), and the ones uploaded
    since the round began; the round ends when all of them
    are uploaded. The last line of a round is "Uploaded 5 of 5. Placeframe now builds the map." (one recording:
    "Uploaded. Placeframe now builds the map."). Uploads that end within 3 s of each other give one line, with the
    count after the last of them. "Map ready: <name>." is said one time for each map, not for each recording of
    the map: further recordings of the same map that become ready are not said, until no recording is copied,
    uploaded or built any more.
  - **Settings > Uploads** (also called **Import status**): the list with the state of each recording, the
    progress, and **Pause**, **Resume**, **Try now**, **Retry**, **Cancel** and **Remove**. Each row is one
    sentence for TalkBack, each button names its recording and is at least 88 dp high. The app's voice says
    results and problems (cue key `import`); a wait for Wi-Fi or for the server is a normal state and is not said;
    progress at 25, 50 and 75 percent and button confirmations only with Verbose speech.
  - **The map of each row** (#545): a line "Map: ..." under the state. It is the server's sentence (`match.text`
    of `GET /uploads`) when the job has one; else the map name of the server; else what the app sent ("the
    server picks it by GPS after the upload", the chosen map, or "a new map"). The row's TalkBack sentence has
    the line too. **Change…** (label "Change the map of VID_1.insv") is there until the server's job starts. It
    opens a screen with **Pick the map by GPS**, **Choose a map** (the map list, with **Name for the updated
    map** and **Make the updated map the active one**) and **Create a new map** (a name and a folder), and
    **Save**. The app keeps the choice in the row; when the upload has an id on the server, it also sends the
    choice with `POST /uploads/{id}/info` (`UploadClient.info`). When the server answers that it is too late
    (`not_applied`: the job started), the row keeps the old target, and the app shows and says the server's
    reason. The upload never waits for this.
  - **Recordings without GPS** (#545): `match.gps` is `none` (the server knows it when the job starts). Import
    status and the Import screen open one full-screen window for all such rows that were not asked yet: the title
    "Where was this recording made?" (or "Where were these 3 recordings made?"), the text of the web page ("This
    recording has no GPS. If you know the place, describe it: an address, a building, a floor, a room. A
    description of the place raises the chance that you get credit for this upload. You can leave it empty: the
    upload goes on in each case."), one text field for each recording (labelled with its time and file name, at
    most 500 characters), **Save**, **Skip**, **Keep this open**, and with two or more rows **Use the first text
    for all**. The window closes by itself after 30 seconds when the user enters nothing; the timer stops for good
    at the first sign of input (a character, a tap in a field, **Keep this open**). When it opens, the app's
    voice says "This recording has no GPS. Type where you made it, or choose Skip. This window closes after 30
    seconds if you enter nothing.", and TalkBack announces the limit. At 10 seconds left TalkBack announces "This
    window closes in 10 seconds. Type, or choose Keep this open, to stop the timer." **Save** sends each text as
    `location_note` (`POST /uploads/{id}/info`; a row with no upload id yet keeps it and sends it with `POST
    /uploads`). After the window, each such row has **Add a location note…** (or **Change the location note…**),
    which opens the same window with no timer. A note is a hint only; the server never refuses an upload because of it.
  - **A map of another user near the recording** (#545, the server's `shared_candidate`): the server never adds
    a recording to another user's map by itself, because a recording can be of a private home. After the upload
    the row shows, as information: "A map of another user is near: “Library” by bob, 120 m away." and the button
    **Add to that map too…**. It asks first: "Add the recording to “Library” too? The recording is uploaded again
    and goes into the map of bob. bob gets its pictures. Do this only if the place is not private." Only after
    **Add** does the app make a new row for the same recording with `"map_id": "<candidate>"` and
    `"allow_shared": true` (a second upload and a second job, as the server's API says). The new row uses the copy
    on the phone when it is still there (it takes the file over), else it copies the recording from the camera
    again at the next connection. Without a copy and without a camera address the app says that the recording must
    be imported again.
  - **Debug builds**: **Add a local file to the queue** on the Uploads screen opens Android's file picker, copies
    the picked `.insv` into the app's storage and adds it to the queue with `"map_id": "gps"`, with no question.
  - **For the camera import** (later work items): a source copies a recording into
    `noBackupFilesDir/imports/` and calls the channel method `enqueue` (or adds a row in the state `copied` with
    `TransferDb.insert`). The queue owns the file from then on.
- **Import from camera** (work item #514, part 3 of the Insta360 import): the screens and the copy from a camera
  to the phone. This version has a fake camera only; the cable source (#515) and the Insta360 SDK source (#516)
  are new implementations of one interface.
  - **Open**: the button **Import from camera** on the Capture tab, or the voice command "import from camera"
    (both off in phone builds until the cable transfer works, #719: `PF_CAMERA_IMPORT`).
    The voice command "import status" opens the list of Settings > Uploads.
  - **Connect**: the app says "Turn the camera on and keep it near the phone. Searching for the camera.", then
    "Found: X5. Connecting.", then "Connected to the X5. Battery 80 percent. 5 recordings, 3 are new. 3 selected,
    14.8 gigabytes." Before each Android system dialog the app says what comes and which button to choose
    ("Android now asks to connect to the camera. Choose Connect."), and the dialog opens only after the line is
    said (the app waits for the end of the speech; the limit is the speaking time of the line, `sayTimeout`).
    The line for the notification permission is said only when Android will show that dialog: not when the
    permission is there, not on Android 12 and older, and not after the user refused two times (Android shows no
    dialog then). The button **Use a cable or a card** starts the cable source (see **Cable or card** below).
  - **The list**: newest first. Each recording is one sentence for TalkBack: "Today 14:05, 12 minutes, 6.2
    gigabytes, new, selected." The states are **New**, **Copying to this phone**, **Copy not complete**, **On
    this phone**, **Uploading**, **Uploaded**, **Map ready** and **Not supported yet** (a recording that the
    camera wrote as two files, `_00_` and `_10_`). The state comes from the phone's queue first, then from the
    server (`POST /uploads/check`, asked again every 30 s while the list is open). Without an answer from the
    server the rows say "server state not known". New recordings of 30 seconds or longer are selected; a shorter
    one is not, and the user can select it. When the camera gives no duration, the app shows an estimate from
    the size ("about 12 minutes").
  - **No map question** (#545, as the web upload page of #541): the import asks nothing about the map. Each
    recording is sent with `"map_id": "gps"`: when its job starts, the server picks the user's own active map
    nearest to the recording's GPS (within 500 m), else a new map; a recording without GPS goes by the server's
    time rule. The list step has one line instead of a choice: "Map: the server picks it from the GPS of each
    recording. You can change it in Import status." The name, the folder and **Make the updated map the active
    one** are in **Change…** of Import status (below). **Upload on**: Wi-Fi only (default), or Wi-Fi and mobile
    data. **Keep the copies on this phone after the upload** (off).
  - **The folder permission** (#545, point 5): the cable source asks Android's folder picker for read access
    only, because the app never deletes on the camera (see `CameraSource` below). When a delete on the camera is
    built, the same picker must ask for read and write at once (`FLAG_GRANT_WRITE_URI_PERMISSION` with the read
    flag, both persisted), so that the user sees one permission step, as on the web page.
  - **Start import** (phase A): the chosen recordings become queue rows in the state `selected`, oldest first, and
    `CopyService` (a foreground service of type `connectedDevice`, with a progress notification) copies them one
    file at a time to `noBackupFilesDir/imports/<id>_<name>.part`. A complete copy is checked (the size of the
    camera's list, `ftyp` at bytes 4 to 8, the Insta360 trailer magic at the end), gets its SHA-256, is renamed to
    `.insv`, and its row moves to `copied`: from there the upload queue has it. The upload of the first recording
    can start while the next one is copied.
  - **Free space**: the selected bytes plus 2 GB must be free. If not, only the oldest recordings that fit are
    copied, and the app says how much is missing. Below 1 GB free the copy stops ("The phone's storage is full").
  - **A broken connection**: the copy opens the file again from the bytes on the phone (`Range`; a camera without
    `Range` starts the file again). After 3 tries with no new byte the camera is gone: the rows go to
    `copy_waiting`, the app says "The camera is not connected. 1 of 3 recordings is on the phone. Turn the camera
    on and open Import to continue.", and the next connection to the same camera continues the copy by itself, also
    after an app restart.
  - **The end**: the app disconnects from the camera and says "All 3 recordings are on the phone. You can turn the
    camera off. The upload starts when the phone is on Wi-Fi." In the background this is a notification, and the
    app says it when the user opens the app again.
  - **Speech**: all texts are in `ImportText` (`lib/import_speech.dart`). The cue key `import` is always said;
    `import:progress` ("Copying VID_1.insv. 50 percent.") and `import:confirm` ("Selected. 3 selected.") only with
    Verbose speech. A normal wait (the search for the camera, the wait for Wi-Fi or for the server) is not said.
    Three rules (`importCue`): (1) a text with the key `import` is never dropped because it waited in the speech
    queue (`Cue.keep`; the queue drops other texts of priority 1 after 4 s): it tells the user what to do. (2)
    Import texts have the lowest place in the speech queue (#529): directions and hazards always come first. The
    queue's order is: hazards (all of them, "Speech order" above, #537); turns, the start of a route, "off the
    route" (3); arrival, position lost (2); other cues of priority 1 (doors, "Position found"); then import texts (priority 1, `import` and `import:*` keys). A cue of priority 2 or more, and every
    hazard cue (kind `warning`, also the narrow passage of priority 1), cuts an import text that is being said and
    is queued before the waiting import texts; any other cue is queued before the waiting import texts too. A cut
    import text with `Cue.keep` waits and is said again from its start after the cue that cut it. Import texts
    without `Cue.keep` (`import:progress`, `import:confirm`) are therefore dropped after 4 s of waiting in the
    queue, not after 8 s as at priority 3. (3) Each such text of the Import screen is the screen's new state and
    cancels the screen's older texts (the rule of #283: a
    message that is not true any more is not said): one that waits is removed, one that is being said is cut.
    Example: the user chooses **Use a cable or a card** while the app says "No camera found. ... choose Search
    again."; the app stops that line and says the cable step at once. The text of the step is also the first
    line of the screen (a live region), so TalkBack can read it again.
  - **Start import** is a bar at the bottom of the screen in the list step (as **Stop localizing** on the Localize
    tab): the list of recordings and options is longer than the screen, and the primary button must not be below
    it. TalkBack finds it by touch at the bottom edge; it is the last control in the swipe order.
  - **`CameraSource`** (`transfer/CameraSource.kt`): `connect(listener)`, `info()`, `list()`, `open(path, offset)`,
    `thumbnail(path)`, `disconnect()`. All calls block and run on one thread; a problem is a `CameraException`
    with a code of `CameraErr`. A new source adds one line to `Cameras.factories` (`transfer/CopyService.kt`). The
    interface has no delete: the app never deletes on the camera.
  - **The fake camera**: `tool/fake_insta360/osc_mock.py` is an OSC camera over HTTP (file list, files with
    `Range`) with faults (`--drop-after`, `--stall-after`, `--speed`, `--no-range`, `--gone`, and the same as
    controls on `POST /mock`). Debug builds have the source `fake` (`FakeCameraSource`, default address
    `http://10.0.2.2:8765`, or `--dart-define=PF_FAKE_CAMERA=http://host:port`); the screen uses it only in a
    `PF_SIM` build or with that define. Release builds do not have it.
  - **Cable or card** (work item #515, `transfer/SafCameraSource.kt`, source id `saf`): the camera as a USB drive,
    a card in a card reader, or a folder on the phone, read through Android's folder picker (Storage Access
    Framework). It needs no camera SDK.
    - **The flow.** The app says "Turn the camera on and connect it to the phone with the cable. Searching for the
      camera's drive." When Android has mounted a removable drive: "Found: (the drive's name). Connecting.", then
      "Android now shows a folder list. Choose the camera's drive, then choose Use this folder, then choose Allow.
      If the list shows the camera's drive already, choose Use this folder at once." The picker opens only after
      the line is said, at the drive when Android can do that. The app keeps the read permission of the chosen
      folder: the next import of the same card opens no picker. Then: "Connected to the X5. 5 recordings, 3 are
      new. 3 selected, 14.8 gigabytes." (The model is read from the newest recording; a drive without it is "the
      camera drive", a folder of the phone is "the folder (name)". The battery is not known.)
    - **No drive.** When the screen opens by itself and the phone sees no drive, no picker opens: the app says "The
      phone does not see the camera as a drive. Turn the camera on and connect the cable again. If the camera's
      screen asks for a USB mode, choose File Transfer. Then choose Use a cable or a card." The button waits 10 s
      for a drive and then opens the picker with its own line (so a folder on the phone can be chosen).
      "File Transfer" is the mode name in the Insta360 manual for the X5 and X4, which says that the first cable
      connection starts this mode and that the camera keeps the last mode. That the camera asks on its screen,
      and what the X3 shows, are inferences until the test with the real cameras (#517).
    - **Files of one recording on an Insta360 card (X3, X5).** `DCIM/Camera01/VID_<date>_<time>_00_<number>.insv`
      is the recording: one file (on the X5 with two video tracks, one for each lens). `LRV_<date>_<time>_.._<number>.lrv`
      is a small copy of it: the app uses it only for the row's picture, and matches it by date, time and number.
      `IMG_*.insp` are photos: not listed. A recording of two files (`_00_` and `_10_`, older cameras and some
      modes) is one row, "Not supported yet".
    - **Where the app looks.** In the chosen folder, and: when it has a `DCIM` folder, in `DCIM` and in each folder
      of `DCIM`; else in each folder of the chosen folder. Thus the drive, `DCIM`, `Camera01` and a plain folder
      of recordings all work. A chosen folder with no `.insv` file is refused ("This folder has no Insta360
      recordings.") and not kept.
    - **Time, length, model.** The time of a recording is the time in its file name (`VID_YYYYMMDD_HHMMSS`, read as
      the phone's local time), so it is the same in each list; the server's upload fingerprint needs that. A file
      with another name uses the drive's file time. The length comes from the MP4 header (`moov` > `mvhd`) and the
      model from the Insta360 data block at the file's end (`transfer/InsvFile.kt`): a few small reads for each
      file, one time for each file name and size.
    - **One file at a time.** The camera in USB drive mode fails on parallel reads. `open()` closes the stream of
      the call before; while a recording is copied, the source reads no header and no picture, and the list is
      the last list.
    - **Resume.** `open(path, offset)` seeks to the offset. A drive that Android gives as a stream with no random
      access starts the file again (`Opened.offset` is 0); this case has no unit test (the test framework cannot
      make such a file).
    - **The drive goes away in the middle of a copy.** The source waits up to 60 s for the drive (the app says
      "The camera's drive is not connected. Connect the cable again. The copy then continues by itself.") and
      continues from the bytes on the phone ("The camera's drive is connected again. The copy continues."). After
      60 s the rows go to `copy_waiting`, and the app says "The camera is not connected. 1 of 3 recordings is on
      the phone. Connect the cable again and open Import to continue." The next connection of the same card
      continues the copy with no picker.
    - **Problems**: no folder chosen, a folder with no recordings, and a permission that Android took away each
      have a text that says what to do (`ImportText.cable...`).
    - **Queue name.** The row's `camera_serial` is `card-<Android's volume id>` for a drive and `folder-<hash>` for a
      folder of the phone, so the same card is the same camera for the duplicate rule and for the resume.
    - **Tests**: `InsvFileTest` and `SafCameraSourceTest` (a test documents provider stands in for the drive), the
      group "the cable source" in `test/camera_import_test.dart`, and the emulator test `import_folder`
      (`tool/sim_test/run_all.py`: a folder of the emulator's storage stands in for the drive, and the test presses
      "Use this folder" and "Allow" in Android's own windows).
- **Consent confirmations** (`lib/consent.dart`, work item #611):
  - **Terms and age.** After the sign-in, before the tabs: the Terms of Service and the Privacy Policy (links open
    `https://placeframe.lgitech.net/terms` and `/privacy` in the browser; else the address is copied), a box for
    the Terms and a box for "I am 18 years or older". Both are needed for Accept. Asked again for a new Terms
    version (`termsVersion`). No Always option.
  - **Navigation safety.** One time each calendar day (the phone's local time), before the first directions of the
    day: `NavigationController.beforeDirections`, checked in `go()`, so a tapped place and a spoken destination
    both ask. Cancel: no directions ("Directions not started.").
  - **Upload consent.** One time each day, before the first upload of the day (Start import, and Capture > Upload).
    It shows the contribute switch of the upload (the account's default, `GET <map-updater>/quota`) and Wi-Fi only.
    The Import screen also shows the contribute switch, also when the consent is not asked. Cancel: nothing starts.
  - **Always accept.** The two daily confirmations have a third button, "Always accept, do not ask again" (never
    pre-selected). Settings > Safety and consent turns it off; then the confirmation comes again from the next
    time. A new text version of a confirmation (`ConsentKind.textVersion`) asks again, with the Always button.
  - **For blind users.** Full screen; the title is a header and names the screen for TalkBack and VoiceOver;
    buttons of 64 to 72 dp; Back is Cancel; no time limit. Without a screen reader the app's voice says the text and
    listens for "I understand" or "cancel" (two tries; then the buttons). With a screen reader on, the app does not
    speak over it.
  - **Records.** Each acceptance is kept on the phone for each account (so a day is not asked two times, also
    offline) and sent to `POST /consents` (kind, Terms version, text version, time, local day, app version). Records
    that were not sent wait on the phone (at most 200) and go with the next record or the next app start.
  - **Emulator tests.** Builds with `PF_SIM` leave the confirmations out; `--dart-define=PF_SIM_CONSENT=true` keeps
    them in.
  - **Tests**: `test/consent_test.dart`, `test/consent_import_test.dart`.
- **Capture** (#718, #719, #721, #728): record frames + AR poses + the best GPS fix while walking. The capture
  includes `location.json`. After **Stop recording** the upload starts by itself (daily upload consent, Wi-Fi only)
  through the same pipeline as the web upload page: `POST {mapper}/uploads` (`source: phone`, `store: r2`,
  `map_id: gps`, the tar's SHA-256, the notes as `location_note`), then pieces of 8 MiB to `r2.url` with
  `X-Upload-Grant` (`lib/capture_upload.dart`). The server checks the tar, merges it into the user's nearest map
  (500 m) or makes a new map, publishes it and serves it for localization. There is no map choice, no AR priors
  switch (the server always uses them) and no Create map step.
  - **Two bars** on each capture: upload (MB sent, speed, time left; paused; checking) and processing (stages done
    and the build counter, "Waiting to start: <waiting_for>" or the queue position, failed, "Map ready" with
    **Open map**). The tab asks `GET {mapper}/uploads?ids=...` every second while it is shown and the app is in
    the foreground (`StatusPoller` in `lib/capture_status.dart`); there is no refresh button.
  - **Safe to delete**: only when the status says `job_state: succeeded` and `served.edge: true`; saved in the
    capture's JSON. The checkbox **Auto-delete after the map is served** (off by default, app settings) deletes
    the capture's files then, and says so on the screen.
  - **Notes**: an optional field before recording, and **Notes…** on each capture (also later); sent with the
    upload, or with `POST {mapper}/uploads/{id}/info` after it.
  - An interrupted upload starts again by itself (the same start body resumes at the server's offset).
  - The live top-down view zooms to the box of 90 % of the points (5th to 95th percentile per axis), so a few far
    points do not zoom it out; zoom changes are smoothed (time constant 0.8 s).
  - **Import from camera** is hidden until the cable transfer works (#719); the emulator tests build with
    `--dart-define=PF_CAMERA_IMPORT=true`.
  - Captures uploaded by an older app version (`/capture_sessions`) show their last status only.
  - **Tests**: `test/capture_status_test.dart`, `test/capture_upload_test.dart`.

## Layout

| Path | What |
|---|---|
| `lib/main.dart` | UI: sign-in, Localize, Capture, Settings |
| `lib/localization.dart` | The app-level localization session: maps, AR streams, tracked localization, top-down view, directions |
| `lib/api.dart` | Placeframe API calls |
| `lib/auth.dart` | Google/Apple sign-in through Keycloak, token refresh, sign-out |
| `lib/capture.dart` | Capture recording in Placeframe's capture format, tar packaging |
| `lib/ar_frames.dart` | Platform channel to the native AR frame streamers |
| `lib/floorplan.dart` | Floor plan parsing, level choice, drawing |
| `lib/geo.dart` | GPS → ECEF, poses, ARKit/ARCore → OpenCV camera axes |
| `lib/guidance.dart` | Spoken directions engine: route progress, cues, speech queue, rooms (pure Dart) |
| `lib/navigate.dart` | Directions state and buttons, destination screen, route requests |
| `lib/poi.dart` | Points of interest: store per map, upload queue, map-updater client, name matching |
| `lib/poi_view.dart` | Add a point, List points, the points list screen, points commands |
| `lib/voice_command.dart` | The microphone button: the fixed commands (the `rules` back end) and the voice command router |
| `lib/voice_tools.dart` | Voice tools: the tool list, tool calls, the validator and the code rules (pure Dart) |
| `lib/voice_llm.dart` | Voice understanding back end interface, request context, policy, a fake back end for tests |
| `lib/voice_cloud.dart` | The cloud back end: `POST <mapper>/voice/route` |
| `lib/place_services.dart` | One function for each voice tool: the answers of where am I, where is, around me, how much further, ... |
| `lib/walk_replay.dart` | Walk replay: smoothed walk height, play head, player controls |
| `lib/voice.dart` | TTS, speech recognition, vibration (Android: `Voice.kt`) |
| `lib/server_wait.dart` | When the next frame goes to the server after an error answer: `map_loading`, Retry-After, backoff |
| `lib/device_tests.dart` | Settings > What to test: the device tests, their steps and the result buttons |
| `lib/devices.dart` | Devices API client, the pairing state machine and its spoken texts (pure Dart) |
| `lib/devices_screen.dart` | Settings > Devices: the device list, Rename, Change maps, Remove, and the Pair a device screen |
| `lib/test_guide.dart` | The spoken test guide and its bar over every tab |
| `lib/voice_feedback.dart` | Voice feedback: the keyword match, the report, the spoken thanks, reports kept offline |
| `lib/import_queue.dart` | The upload queue as the screens see it: rows, state texts, spoken texts, the channel calls |
| `lib/import_speech.dart` | All spoken texts of Import from camera (`ImportText`), the app's voice for the queue, and the sign-in line |
| `lib/camera_import.dart` | Import from camera: the list's rules, the camera channel calls, the screen |
| `lib/uploads_screen.dart` | Settings > Uploads |
| `lib/upload_info.dart` | Import status: the map line, Change…, the window for recordings without GPS, the map of another user |
| `lib/consent.dart` | Terms and age, navigation safety, upload consent, Always accept, the records for `POST /consents` |
| `android/.../transfer/` | The upload queue (`TransferDb`), the upload (`Uploader`, `UploadClient`, `UploadJobService`), the token store (`TokenStore`), the job state poll (`JobPoller`), late information and the map of another user (`UploadInfo`), the channel (`TransferPlugin`) |
| `lib/issue_report.dart` | Report an issue (top bar button, Settings): text, screenshot of the app, screen, map, version, device, last log lines and errors → `<map-updater>/issues` (`source` app or voice) |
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

Frames with limited tracking are not recorded. Every build uses the AR poses as the pose prior (task #747): the
manifest says `"pose_source": "ARCore"` (or `"ARKit"`), the app sends no prior options, and the reconstructor's pose
prior rule (`docker/reconstructor/src/reconstructor/pose_prior_rule.py`) gives `use_prior_position` with a 2 m sigma
and the prior-pose mapper.

## Build

Requires Flutter (stable) and, for Android, JDK 17 and the Android SDK with API 37.

```bash
flutter pub get
flutter build apk --debug          # Android (ARCore device; installs Google Play Services for AR if missing)
flutter run                        # with a device attached
```

Issue reports carry the app's git commit when the build passes it: `--dart-define=PF_GIT_COMMIT=$(git rev-parse --short=8 HEAD)`.

Gradle uses a 2 GB heap and no daemon (`android/gradle.properties`). On a shared host, cap the build's memory,
for example `systemd-run --user -p MemoryMax=6G --working-directory=$PWD flutter build apk --debug`.

### Release build: R8 rules and the smoke test

`flutter build apk --release` runs R8 (the Flutter Gradle plugin sets minify and resource shrink for release, with
`proguard-android-optimize.txt`, Flutter's rules and `android/app/proguard-rules.pro`). Debug builds do not run R8,
so the unit tests and the debug emulator tests cannot see a class that R8 removed.

- Android Gradle plugin 9 runs R8 in strict full mode: a rule `-keep class X` with no members keeps the class but
  not its constructor without parameters. Room 2.6.1 (it comes with WorkManager 2.10.0) has only such a rule, and
  Room makes `WorkDatabase_Impl` by name. Without our rule the release APK stopped at the start
  (`NoSuchMethodException: androidx.work.impl.WorkDatabase_Impl.<init> []`, work item #512).
- `android/app/proguard-rules.pro` has the rules for the classes that are made by name: Room databases,
  `androidx.startup` initializers, WorkManager workers and input mergers, and the app's services, receivers,
  providers and activities (the upload job is stored by Android with its class name).
- When you add a library, or a class that is made by name (reflection, the manifest, a stored class name), add its
  rule there and read `build/app/outputs/mapping/release/configuration.txt` (all rules) and `usage.txt` (what R8
  removed).
- **A release smoke test is required before each install on a phone**:
  `tool/sim_test/run_all.sh --only release_smoke --install-apk <the APK for the phone>`. It must pass for the
  commit that is installed. See "Release smoke test" below.

iOS needs a Mac with Xcode (or a cloud build service) and an Apple developer account to install on a device;
ARKit world tracking requires an iPhone/iPad with an A12 chip or newer.

## Emulator tests (spoken directions)

One command builds the app, runs it in an Android emulator on this host and prints a pass/fail table:

```bash
tool/sim_test/run_all.sh                 # all tests, about 15 minutes; --only stt_room,walked_lakehouse; --keep-emulator
```

- **The app under test** is the real debug APK, built with `--dart-define=PF_SIM=true` (and the test server as
  `PF_SERVER` / `PF_MAPPER_URL`). `PF_SIM` exists only in debug builds (`kDebugMode`); release builds are unchanged
  (the only exception is the release smoke test's own APK, built with `PF_SIM_RELEASE=true`).
  With it, `lib/sim.dart` replaces ARCore (an emulator has none): when localization starts (by itself after the
  sign-in) it plays a scenario from
  the test server, either a **recorded phone walk** (placeframe-insta360 `research/spoken_directions/tracks`: the
  odometry at 10 Hz, and a frame at each recorded frame time, which the test server answers with the logged
  `/localize/track` answer after the logged latency), or a **walker who follows the planned route** at 1 m/s (also
  after re-routes). The app's own query logic, network code, guidance engine, speech queue and Android TTS run as
  on the phone.
- **Test server** (`tool/sim_test/sim_server.py`, port 8170, reached from the emulator as `10.0.2.2`): a test login
  and map list, the recorded answers, the floor plans of `~/pf_x5/viewer/maps`, points of interest in memory, and
  routes from the real map-updater (its visualizer route planner on `127.0.0.1:8150`). The app uses no account or
  token here. The test server asks for the routes with a token of the agents' service account
  (`~/.config/placeframe/agents_client.env`): the route planner needs a sign-in (task #132). Debug builds allow
  plain HTTP for this (`android/app/src/debug/AndroidManifest.xml`).
- **Test points of interest** come from the floor plans' object labels: at the lakehouse "stove", "sofa", "toilet",
  "my bed"; at Fairhills "fridge" (the refrigerator, main level), "toilet", "my bed" (`TEST_POIS` in `run_all.py`).
- **Controls** are pressed through the accessibility tree, as TalkBack does (the app polls `GET /sim/command` in
  `PF_SIM` builds and performs the semantics tap action on the node with that label). `uiautomator` cannot read
  this screen: it redraws at 10 Hz and never becomes idle.
- **Speech to text**: the phrase is said by a synthetic voice (Piper `en_US-lessac-medium`, CPU) into the
  emulator's microphone (the emulator's `wav` audio driver reads `~/pf_data/sim_test/audio/in.wav`; it keeps the
  file open and goes on where the last recording stopped, starting over only at the file's end, so the tests
  empty the file, wait until the phone has opened the microphone (the recognizer's log line
  `#audio# open audio source`) and then write the phrase: task #136), and the phone's own recognizer (the Google speech dialog of the
  `RecognizerIntent`) turns it into text; the test checks the phrases and the destination the app chose. Needs
  internet access from the emulator (Google's recognizer); no Google account is needed.
- **Text to speech**: everything the phone plays goes to `~/pf_data/sim_test/audio/out.wav`; after the emulator
  has stopped, faster-whisper ("small", CPU, with its voice activity filter) transcribes each test's part, and each cue that Android reports as
  said in full (`UtteranceProgressListener.onDone`, not cut) must be found in the transcript in order, with a word
  error rate of at most 0.25 over all of them. The engine and voice are checked too (Speech Services by Google).
- **Localization session** (`session`, task #304): localization starts with no tap, keeps running (no stop or
  restart, poses all the time) while Settings, Work items and the Localize tab again are opened, and Stop
  localizing / Start localizing at the bottom of the tab stop and start it.
- **The map loads** (`map_loading`, task #464): the test server answers the first 3 frames 503
  `{"extra": {"code": "map_loading"}}` with `Retry-After: 2`, as the API does while the localizer loads a map. The
  test checks that the status line says "Loading the map…" and never "Error", that the next frame waits Retry-After,
  and that the app localizes after the load.
- **A hazard cuts an answer** (`where_am_i`, #537): while the app says the answer to "Where am I?", the test command
  `{"op": "cue", "kind": "warning", "priority": 2, "key": "ev:hazard:sim", "text": "..."}` gives the app's speech
  queue a hazard cue (only in `PF_SIM` builds). The test checks, in the TTS log, that the answer is cut, the hazard
  is said in full, and then the answer is said again in full; whisper hears them in this order.
- **Pair a device** (`pair_device`, task #362): Settings > Devices > Pair a device through the accessibility tree; the
  test server has the device pairing API in memory (`DeviceStubs` in `sim_server.py`), and `POST /sim/pair` is the
  device camera that reads the code. The test checks the spoken guidance and a hint, "Found. Paired: Hall camera. It
  localizes in <map>.", Undo (`DELETE /devices/{id}`), the empty list, and that the code is not in the log.
- **Upload queue** (`upload_queue`, work item #512): the test makes recordings of 20 and 80 MB in the app's private
  storage and adds them with the test command `{"op": "transfer", "method": "enqueue", ...}`. The test server has
  the upload protocol in memory (`UploadStubs` in `sim_server.py`; `POST /sim/uploads` sets failures, a slow
  network and the valid token). The test checks: the upload in 8 MB pieces with the same SHA-256, the copy
  deleted; the upload continues after a process kill with no app start in 180 s (`KILL_RESTART_S`: the watchdog
  job's delay of 60 s, the start of the process, the rest of the upload; the result says if Android's upload
  job or the watchdog continued); the same when the test also cancels Android's upload job, so only the watchdog
  can continue; in airplane mode the row waits (`upload_waiting`, code
  `no_network`, no retry count, no error speech) and continues when the network is back; on mobile data (the emulator's
  Wi-Fi off; its mobile data is metered) a running upload and a new recording wait, Settings has no switch for
  mobile data, the Uploads screen says "Waiting for Wi-Fi" for both rows, and both continue on Wi-Fi; a stored
  `allow_metered=true` of an older build (written into `shared_prefs/pf_transfer.xml`) is deleted at the app's
  start and the upload still waits on mobile data; a `401` makes one token refresh; an ended session gives the sign-in state with one notification and one spoken line, and
  the row continues after the sign-in. The row states come from the app's database file (`run-as ... cat
  no_backup/transfer.db`): the answer of the channel method `queue` in the log is cut after about 1000 characters
  (two rows are longer), and a test command gets no answer in airplane mode.
- **Import tests** (`import_fake_camera` #514, `import_folder` #515). `import_fake_camera` takes the notification
  permission back before the first import (`pm revoke`; the test install gives all permissions), so Android shows
  its real dialog: the test checks the spoken line before it and chooses Allow. The second import in the same
  test has the permission: no line, no dialog. `import_folder` chooses **Use a cable or a card** while the app
  still says the lines of the search, and checks that the cable step is said in 3 s, that the old lines are not
  said after it, and that Android's folder picker opens only after its line ended. The taps use the scroll-to
  of the test command (`{"op": "tap", ..., "scroll": true}`: a tap that finds no control scrolls the list one
  step). **Storage:** the app keeps 2 GB free, and the Play Store of the emulator fills the 6 GB data partition
  with updates of Google apps (0.8 GB free on 12-05: the app refused each copy). `run_all.py` removes the
  updates of the Google apps that no test uses when less than 2.4 GB are free (`make_space`).
- **Import without questions** (#545, in the three tests above): the recordings go with `"map_id": "gps"` and
  there is no map question. `upload_queue` sends a location note with the channel method `info` and checks that
  the job poll keeps the server's `match` and `shared_candidate` in the row (`server_json`). `import_fake_camera`
  gives one upload a `match` with `"gps": "none"` and another a `shared_candidate` (test control `job`), opens
  Settings > Uploads, checks the spoken line, types into the window (`adb shell input text`), waits past 30 s
  (the timer stopped), saves (the server has the note), sends **Change…** > **Create a new map** (the server's
  `infos`), and checks that the other user's map is shown with its button and that no upload has
  `allow_shared`. `import_folder` checks that the window closes by itself after 30 s when nothing is typed, and
  that the row then offers **Add a location note…**. The test server's `POST /uploads/{id}/info` follows the
  rules of the real one (the note always, the map fields until the job runs).
- **System log**: each run also writes `logcat_system.txt` (the upload code's tag `PFTransfer`, Android's job
  scheduler, process starts and ends, networks, and warnings of all tags), next to `logcat.txt` (the app's lines).
- **Release smoke test** (`release_smoke`, work item #512; the last test of a full run, or `--only release_smoke`):
  builds a release APK with the simulation input (`PF_SIM=true`, `PF_SIM_RELEASE=true`, and
  `--android-project-arg=pf_sim_cleartext=true`: plain HTTP to the test server, which a normal release build
  refuses; the same R8 settings as the APK for a phone), installs it on a clean emulator and checks: the app starts, signs the test user
  in and lists the maps; Android's crash log has no `FATAL EXCEPTION`; Settings > Uploads opens; a 9 MB recording
  that the app makes (test command `make_file`: a release build has no `run-as`) uploads to the test server after
  one token refresh (the queue database, the upload job service, the token store's encrypted preferences); the row
  is in `processing`; WorkManager has its job scheduled; the app's log has no missing class or method
  (`NoSuchMethodException`, `ClassNotFoundException` ...). With `--install-apk PATH` it also installs the APK that
  will go on a phone (no simulation input: it shows the sign-in screen), and checks that it starts and stays up
  for 20 s with no `FATAL EXCEPTION`. The smoke APK is moved to `build/pf_sim/app-release-sim.apk`, away from
  Flutter's output folder: do not install it on a phone. Not covered: ARCore, the camera and the real sign-in
  (Keycloak in the browser) in a release build; these need a phone.
- **What is checked** comes from the app's `PF:EV {json}` log lines (cues with text, kind and priority; TTS start
  and end; route requests, routes, re-routes, errors; speech results and the matched destination; certainty and
  guidance state). They are also useful in device logs (`adb logcat | grep PF:EV`).
- **Emulator**: `tool/sim_test/emulator/start.sh` runs it headless in Docker (`pf-sim-emulator`, KVM through the
  container's kvm group, 2.5 GB guest RAM (the emulator's minimum for this image) and a 720x1600 screen, container capped at 5 GB without swap; the speech check runs
  only after the emulator has stopped, so the emulator, the build and Whisper never use memory at the same time), Android 14 with Google Play services
  (`system-images;android-34;google_apis_playstore;x86_64`); the AVD is in `~/pf_data/sim_test/avd`. The host's adb
  sees it as `emulator-5580`. `run_all.sh` stops it at the end (`docker rm -f pf-sim-emulator`).
- **Through bin/heavy, few disk writes** (task #135): `run_all.py` (and `demo_video.py`) start themselves under
  `bin/heavy --class android-emulator --mem 8G` (`PF_SIM_HEAVY_MEM`; 6G was too small: the kernel stopped the R8
  release build of `release_smoke`, Java at 3.2 GB next to the emulator; one such job at a time; it waits while the machine is loaded and
  shows in the job report; `PF_SIM_NO_HEAVY=1` runs directly), and `start.sh` labels the container
  `heavy.unit=$HEAVY_UNIT`, so heavy counts it and stops it with the job. A full run wrote 1.6-2.1 GB and read
  4.4-7 GB (11-19: "128 GB" in the job report, read+written and counted twice by LVM; really ~55 GB read, ~9 GB
  written in 16 emulator starts): `pm clear` before each test made the debug app
  extract its 118 MB of Flutter assets again at every start, the 207 MB APK was installed on every run, and the
  container at its 4 GB cap swapped and re-read `system.img` from the HDD. Now the tests clear the app's data but
  keep `app_flutter/flutter_assets` (`clear_app()`), the APK is installed only when its SHA-1 changed (marker
  `/data/local/tmp/pf_sim_apk.sha1`), the container has 5 GB without swap and `/tmp` on a tmpfs, and the demo
  video deletes its screen recordings from the phone after pulling them. Now a full run writes 0.15 GB (0.46 GB
  when the APK changed) and reads 2.1-3.9 GB, mostly one pass over `system.img` at the cold boot. The emulator
  already ran with `-no-snapshot` (cold boot, no snapshot save) and reuses its userdata without wiping. Measure a run with the
  container's `io.stat` (cgroup `system.slice/docker-<id>.scope`).
- **Results**: `~/pf_data/sim_test/results/<time>/`: `results.md` (the table), `results.json`, `logcat.txt`,
  `requests.jsonl` (every request of the app), and per test `events.json`, `phone_audio.wav`, `transcript.json`,
  `tts_check.json`.
- Python: `run_all.sh` makes the venv `/mnt/hdd12t/shared/venvs/pf_sim_test` (faster-whisper, piper-tts, jiwer)
  and the Piper voice in `/mnt/hdd12t/shared/piper_voices` on first use.

Not covered: the camera, ARCore and the real localizer (replaced by the recorded answers), vibration (logged
only), TalkBack itself (the tests use the same accessibility actions, but no screen reader runs), and the voice
quality as a listener would judge it.

## Unit tests

```bash
flutter analyze && flutter test                      # Dart
cd android && JAVA_HOME=~/sdk/jdk ANDROID_HOME=~/sdk/android ./gradlew :app:testDebugUnitTest   # Kotlin (upload queue, camera copy)
```

The Kotlin tests (`android/app/src/test`) use Robolectric for SQLite and OkHttp's MockWebServer with a fake map
updater that follows the real protocol (`FakeMapper.kt`), and a fake camera with faults (`MockCamera.kt`: a drop in
the middle of a file, a slow link, a stall, no `Range`, camera gone) for the copy from the camera (`CopierTest.kt`).

**Copy log** (#533): `Copier` writes one `PFTransfer` warning for each file at its end, with its speed ("copy
VID_1.insv (saf): 5.8 GB in 412 s, 14.1 MB/s, 1 I/O error, 0 restarts, copied"), and one for each I/O error of
the camera's stream ("copy VID_1.insv (saf): I/O error at 2.1 GB, try 1: EIO"). A cable that drops shows in
`adb logcat -s PFTransfer` without a debugger.

## iOS CI

`.github/workflows/placeframe-mobile-ios.yml` (task #594) runs in GitHub Actions on pushes to `local/main` and on pull
requests that change `apps/placeframe_mobile/**`, and by hand (`gh workflow run "Placeframe Mobile iOS"`):

- `dart-tests` (Linux): `flutter analyze` and `flutter test`.
- `ios-simulator` (macOS, Apple silicon): `flutter build ios --simulator --debug --no-codesign`, then an iPhone
  simulator (`tool/ios_ci/boot_simulator.py`: the newest iOS runtime) runs `integration_test/` (an app start smoke
  test). No signing, no Apple account, no secrets. Flutter 3.50 adds the plugins with Swift Package Manager, not
  CocoaPods.

Not tested in the simulator: the camera, ARKit (`placeframe/ar` says "not available"), the microphone, Bluetooth and
the Insta360 camera. These native channels have no iOS side yet, so on iOS a call gets `MissingPluginException`:
`placeframe/transfer` (Insta360 copy, upload queue, token vault), `placeframe/voice` (speech recognition),
`placeframe/motion` (step motion). The app start does not need them (the smoke test passes); the screens that use
them are not tested on iOS. The macOS job takes about 7.5 min (80 billed minutes on a private repository,
macOS counts 10x).

## Status

- Android: compiles (`flutter build apk --debug`); runs in the emulator tests above (all pass); not yet run on a
  device.
- Floor plan: unit tests and renders from the Fairhills Ct and lakehouse plans (`test/floorplan_*`); set
  `PF_SCREENSHOT_DIR` to save the renders as PNG. Not yet tested on a device.
- Points of interest and walk replay: unit and widget tests (`test/poi_*`, `test/walk_replay_test.dart`); not yet
  tested on a device.
- iOS: compiles for the simulator and starts there (iOS CI above); not yet run on a device, no signed build.
- Not included: an AR view, AR content, map placement editing.
