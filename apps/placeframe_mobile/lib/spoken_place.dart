// What place a spoken request names (user, device tests poi-navigate and destination-suggest 11-29): people say
// "I'd like to go to bedroom two", "where's the front door", "kitchen please", not just a name. This takes the
// request words off and reads number words and ordinals, so the name can be matched against the map's points of
// interest and rooms (NavigationController.match / suggest). Pure Dart; tests in test/spoken_place_test.dart.

const _leads = [
  'how do i get to', 'how do i go to', 'how can i get to', 'how do i find', 'can you take me to', 'could you take me to',
  'can you guide me to', 'i would like to go to', "i'd like to go to", 'i want to go to', 'i wanna go to',
  'i need to go to', 'i need to get to', 'i am looking for', "i'm looking for", 'take me to', 'bring me to', 'guide me to',
  'walk me to', 'get me to', 'lead me to', 'show me the way to', 'show me', 'navigate to', 'directions to',
  'the way to', "let's go to", 'lets go to', 'go to', 'walk to', 'head to', 'where is', "where's", 'wheres',
  'where are', 'find', 'to',
];
const _politeness = ['please', 'could you', 'can you', 'would you', 'hey', 'ok', 'okay', 'um', 'uh', 'so', 'now'];
const _trailing = ['please', 'now', 'thanks', 'thank you', 'for me', 'again'];

const numberWords = {
  'one': 1, 'two': 2, 'three': 3, 'four': 4, 'five': 5, 'six': 6, 'seven': 7, 'eight': 8, 'nine': 9, 'ten': 10,
};
const ordinalWords = {
  'first': 1, 'second': 2, 'third': 3, 'fourth': 4, 'fifth': 5, 'sixth': 6, 'seventh': 7, 'eighth': 8, 'ninth': 9,
  'tenth': 10, '1st': 1, '2nd': 2, '3rd': 3, '4th': 4, '5th': 5,
};
// After a name, the recognizer often hears a number as a word that sounds alike ("kitchen for", "bedroom to").
const _soundAlike = {'won': 1, 'to': 2, 'too': 2, 'for': 4, 'fore': 4, 'ate': 8};

String _clean(String s) =>
    s.toLowerCase().replaceAll(RegExp(r"[^\p{L}\p{N}\s']", unicode: true), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

// "I'd like to go to bedroom two, please" -> "bedroom 2"; "the second bedroom" -> "bedroom 2"; "kitchen for" ->
// "kitchen 4". Articles are kept off the front ("the", "my" stay part of a point's name only through the matcher).
String spokenPlace(String phrase) {
  var s = _clean(phrase);
  var changed = true;
  while (changed && s.isNotEmpty) {
    changed = false;
    for (final w in [..._politeness, ..._leads]) {
      if (s == w) continue;
      if (s.startsWith('$w ')) {
        s = s.substring(w.length + 1).trim();
        changed = true;
      }
    }
    for (final w in _trailing) {
      if (s != w && s.endsWith(' $w')) {
        s = s.substring(0, s.length - w.length - 1).trim();
        changed = true;
      }
    }
  }
  var words = s.split(' ').where((w) => w.isNotEmpty).toList();
  while (words.length > 1 && const {'the', 'a', 'an'}.contains(words.first)) {
    words.removeAt(0);
  }
  // "second bedroom" -> "bedroom 2"
  if (words.length >= 2 && ordinalWords.containsKey(words.first)) {
    final n = ordinalWords[words.first]!;
    words = [...words.skip(1), '$n'];
  }
  words = [
    for (var i = 0; i < words.length; i++)
      if (numberWords.containsKey(words[i]) && i > 0)
        '${numberWords[words[i]]}'
      else if (_soundAlike.containsKey(words[i]) && i > 0 && i == words.length - 1 &&
          !const {'me', 'go', 'get', 'the', 'way', 'how', 'want', 'like', 'need', 'used'}.contains(words[i - 1]))
        '${_soundAlike[words[i]]}'
      else if (ordinalWords.containsKey(words[i]) && i > 0 && i == words.length - 1)
        '${ordinalWords[words[i]]}'
      else
        words[i]
  ];
  return words.join(' ');
}

// The phrases to match: the extracted place of each, then the phrases as said (best first, no repeats).
List<String> spokenPlaces(List<String> phrases) {
  final out = <String>[];
  for (final p in [...phrases.map(spokenPlace), ...phrases]) {
    final q = p.trim();
    if (q.isNotEmpty && !out.contains(q)) out.add(q);
  }
  return out;
}
