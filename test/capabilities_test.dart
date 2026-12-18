import 'dart:io';

import 'package:dartzmq/dartzmq.dart';
import 'package:test/test.dart';

import 'src/utils.dart';

void main() {
  // Not all of the bundled binaries have been built by CI yet
  final skip = Platform.environment['DARTZMQ_TEST_CAPABILITIES'] == null
      ? 'DARTZMQ_TEST_CAPABILITIES is not set'
      : null;

  group('libzmq supports', () {
    late ZContext context;

    setUpAll(() {
      loadLibzmq();
      context = ZContext();
    });

    test('CURVE', () => expect(context.hasCURVE(), isTrue));
    test('the draft API', () => expect(context.hasDRAFT(), isTrue));
    test('IPC', () => expect(context.hasIPC(), isTrue));
  }, skip: skip);
}
