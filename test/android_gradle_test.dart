import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('the Kotlin Gradle plugin is not used', () {
    // Not supported by future versions of Flutter
    for (final file in ['android/build.gradle', 'android/settings.gradle']) {
      expect(File(file).readAsStringSync().toLowerCase(),
          isNot(contains('kotlin')),
          reason: file);
    }
  });
}
