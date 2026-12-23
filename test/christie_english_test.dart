import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:projector_grid/features/workspace/domain/christie_english.dart';

void main() {
  test('Russian firmware labels display in English without changing command values', () {
    final controls = jsonDecode(
      File('test/fixtures/christie/m_4k25_controls.json').readAsStringSync(),
    ) as Map;
    final source = Map<String, dynamic>.from(controls['ITP']);
    final translated = englishChristieData(source);
    final original = source['list'] as List;
    final options = translated['list'] as List;
    expect(options.map((e) => e['idx']), original.map((e) => e['idx']));
    expect(options.first['text'], 'Off');
    expect(original.first['text'], 'Выкл.');
    for (final option in options) {
      expect(RegExp(r'[А-Яа-я]').hasMatch(option['text'] as String), false);
      expect((option['text'] as String).startsWith('Option '), false);
    }
    expect(translated['value'], source['value']);
  });
}
