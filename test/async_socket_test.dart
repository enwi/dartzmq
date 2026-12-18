import 'package:dartzmq/dartzmq.dart';
import 'package:test/test.dart';

import 'src/utils.dart';

void main() {
  late ZContext context;

  setUpAll(() {
    loadLibzmq();
    context = ZContext(pollingInterval: const Duration(milliseconds: 10));
  });

  group('asynchronous sockets', () {
    test('messages are received in order', () async {
      final address = inprocAddress();
      final receiver = asyncSocket(context, SocketType.pull)..bind(address);
      final sender = asyncSocket(context, SocketType.push)..connect(address);

      for (var i = 0; i < 1000; ++i) {
        sender.send([i & 0xFF, i >> 8]);
      }

      final received = await receiver.payloads
          .take(1000)
          .map((payload) => payload[0] | payload[1] << 8)
          .toList();
      expect(received, List.generate(1000, (i) => i));
    });

    test('a router can reply to a dealer', () async {
      final address = await tcpAddress();
      final server = asyncSocket(context, SocketType.router)..bind(address);
      final client = asyncSocket(context, SocketType.dealer)..connect(address);
      server.messages.listen(server.sendMessage);

      client.send([], flags: ZMQ_SNDMORE);
      client.send([42]);

      expect(payloads(await client.messages.first), [
        [],
        [42],
      ]);
    });

    test('frames and payloads are streamed individually', () async {
      final address = inprocAddress();
      final receiver = asyncSocket(context, SocketType.pair)..bind(address);
      final sender = asyncSocket(context, SocketType.pair)..connect(address);

      sender.send([1], flags: ZMQ_SNDMORE);
      sender.send([2]);

      final frames = await receiver.frames.take(2).toList();
      expect(frames.map((frame) => frame.payload), [
        [1],
        [2],
      ]);
    });

    test('the message stream is closed with the socket', () async {
      final socket = asyncSocket(context, SocketType.pull)
        ..bind(inprocAddress());
      final done = expectLater(socket.messages, emitsDone);

      socket.close();

      await done;
    });
  }, skip: skipAsync);
}
