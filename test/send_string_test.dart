import 'dart:convert';

import 'package:dartzmq/dartzmq.dart';
import 'package:test/test.dart';

import 'src/utils.dart';

void main() {
  setUpAll(loadLibzmq);

  for (final string in ['', 'abc', 'é', '€', '😀']) {
    test('"$string" is sent as UTF-8', () {
      final context = ZContext();
      final address = inprocAddress();
      final receiver = syncSocket(context, SocketType.pair)..bind(address);
      final sender = syncSocket(context, SocketType.pair)..connect(address);

      sender.sendString(string);

      expect(receiver.recv().single.payload, utf8.encode(string));
    });
  }
}
