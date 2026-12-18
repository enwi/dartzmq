import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('the binaries do not contain debug symbols', () {
    // pub.dev recommends less than 100 MB for the whole package
    const maxSize = 10 * 1024 * 1024;
    final binaries = ['macos', 'ios', 'native']
        .expand((path) => Directory(path).listSync(recursive: true))
        .whereType<File>()
        .where((file) => RegExp(r'\.(a|so|dll)$').hasMatch(file.path));

    expect(binaries, isNotEmpty);
    for (final file in binaries) {
      expect(file.lengthSync(), lessThan(maxSize), reason: file.path);
    }
  });
}
