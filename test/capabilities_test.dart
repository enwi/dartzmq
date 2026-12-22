import 'package:dartzmq/dartzmq.dart';
import 'package:test/test.dart';

import 'src/utils.dart';

void main() {
  group('libzmq supports', () {
    late ZContext context;

    setUpAll(() {
      loadLibzmq();
      context = ZContext();
    });

    test('CURVE', () => expect(context.hasCURVE(), isTrue));
    test('the draft API', () => expect(context.hasDRAFT(), isTrue));
    test('IPC', () => expect(context.hasIPC(), isTrue));
  });
}
