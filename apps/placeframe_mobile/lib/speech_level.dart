// Verbose speech (task #321, user issue 20261129-193954-3c3e9f): which spoken texts the app says always, and which
// only when Settings > Verbose speech is on. This file is the one place for that split: every text the app says goes
// through Speaker (lib/voice.dart), and Speaker asks speechLevelOf() for the level of the text's cue key.
//
// Needed (always said, the default): spoken directions and corrections, 'lost' / 'found' when it matters (while
// guiding, or when an action waits for the position), answers to Where am I? (with what is ahead), answers to
// commands and questions, errors. A key that is not in the table is needed: a new text is never lost by mistake.
//
// Verbose (said only when Verbose speech is on): every tracking change with the map confidence, the reassurance
// while walking, work item steps that the guide says by itself (auto-advance), confirmations of button presses, and
// the hint to the commands list after a voice command.
//
// To move a text to the other level: change its line in [speechLevels].

enum SpeechLevel { needed, verbose }

// Cue keys (Cue.key) to level. A key that ends in ':' is a prefix ('ev:' = every 'ev:door:...' key).
const speechLevels = <String, SpeechLevel>{
  // Directions and corrections (lib/guidance.dart).
  'start': SpeechLevel.needed, // "To the sink, 11 metres. Turn to 9 o'clock, ..."
  'turn:': SpeechLevel.needed, // turns, before and at the turn
  'ev:': SpeechLevel.needed, // doors, stairs, hazards, rooms on the way
  'arrive': SpeechLevel.needed,
  'arrive:pre': SpeechLevel.needed,
  'off': SpeechLevel.needed, // off the route, re-routing
  'wrong': SpeechLevel.needed, // walking the wrong way
  'bear': SpeechLevel.needed, // "Bear left."
  'facing': SpeechLevel.needed, // "The route is at 3 o'clock."
  'stuck': SpeechLevel.needed,
  'wall': SpeechLevel.needed,
  'reassure': SpeechLevel.verbose, // "On route, 8 metres to the turn."
  // Position.
  'where': SpeechLevel.needed, // Where am I?
  'repeat': SpeechLevel.needed, // Repeat: the next instruction
  'lost': SpeechLevel.needed, // lost for 30 s while guiding
  'stalled': SpeechLevel.needed, // no camera tracking for 30 s while guiding
  'certain': SpeechLevel.needed, // "Tracking is back." after a lost warning
  'finding': SpeechLevel.needed, // an action waits for the position
  'loading': SpeechLevel.needed, // "Loading the map.": the server loads the map and an action waits for the position
  'tracking': SpeechLevel.verbose, // every change: "Position found. 95 percent sure."
  // Answers, questions and confirmations.
  'go': SpeechLevel.needed, // "Starting directions to the sink."
  'ask': SpeechLevel.needed, // "Where would you like to go?"
  'suggest': SpeechLevel.needed, // suggestions, "I could not find that."
  'confirm': SpeechLevel.verbose, // "Directions stopped.", "Localizing.", "Here is the list of places."
  'hint': SpeechLevel.verbose, // "Say help to hear what you can say." after a voice command
  // The work item guide (lib/test_guide.dart).
  'test_guide': SpeechLevel.needed, // the question for the result
  'guide': SpeechLevel.needed, // a step said for a button (start, Next, Back, Repeat), and the result
  'guide:auto': SpeechLevel.verbose, // the next step, said by itself when the app saw the step done
  'guide:confirm': SpeechLevel.verbose, // "Work item stopped."
  // Import from camera and the upload of recordings (lib/import_speech.dart, lib/import_queue.dart). A normal wait
  // (the search for the camera, the wait for Wi-Fi or for the server) is not said at all.
  'import': SpeechLevel.needed, // each step of the connection, which button to choose in an Android dialog, the start
  // and the end of the copy, uploaded, map ready, problems with what to do, "Sign in again to continue"
  'import:progress': SpeechLevel.verbose, // "Copying. 50 percent.", "Uploading. 50 percent." at 25, 50 and 75 percent
  'import:confirm': SpeechLevel.verbose, // "Selected. 3 selected.", "Paused.", "Cancelled.", "Removed."
};

SpeechLevel speechLevelOf(String key) {
  final exact = speechLevels[key];
  if (exact != null) return exact;
  for (final e in speechLevels.entries) {
    if (e.key.endsWith(':') && key.startsWith(e.key)) return e.value;
  }
  return SpeechLevel.needed;
}

// True when a text with this cue key is said with Verbose speech [verbose] on or off.
bool spoken(String key, {required bool verbose}) => verbose || speechLevelOf(key) == SpeechLevel.needed;
