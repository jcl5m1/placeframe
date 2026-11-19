import 'package:flutter_test/flutter_test.dart';
import 'package:placeframe_mobile/navigate.dart';

void main() {
  test('a point name in a sentence gets "the" unless it has its own article or owner', () {
    expect(spokenPoi('stove'), 'the stove');
    expect(spokenPoi('kitchen sink'), 'the kitchen sink');
    expect(spokenPoi('my bed'), 'my bed');
    expect(spokenPoi('The fridge'), 'The fridge');
    expect(spokenPoi("Anna's desk"), "Anna's desk");
    expect(spokenPoi('theatre seat'), 'the theatre seat');
  });
}
