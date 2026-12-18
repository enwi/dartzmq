import 'dart:typed_data';

import 'package:dartzmq/dartzmq.dart';
import 'package:test/test.dart';

import 'src/utils.dart';

void main() {
  late ZContext context;

  setUpAll(() {
    loadLibzmq();
    context = ZContext();
  });

  for (final transport in ['inproc', 'tcp']) {
    group('using $transport', () {
      late String address;

      setUp(() async {
        address = transport == 'tcp' ? await tcpAddress() : inprocAddress();
      });

      test('a message is received unchanged', () {
        final receiver = syncSocket(context, SocketType.pull)..bind(address);
        final sender = syncSocket(context, SocketType.push)..connect(address);
        final data = List.generate(100000, (i) => i & 0xFF);

        sender.send(data);

        expect(receiver.recv().single.payload, data);
      });

      test('req and rep exchange messages', () {
        final server = syncSocket(context, SocketType.rep)..bind(address);
        final client = syncSocket(context, SocketType.req)..connect(address);

        for (var i = 0; i < 10; ++i) {
          client.send([i]);
          expect(payloads(server.recv()), [
            [i],
          ]);
          server.send([i, i]);
          expect(payloads(client.recv()), [
            [i, i],
          ]);
        }
      });
    });
  }

  test('a multi-part message keeps its frames, including empty ones', () {
    final address = inprocAddress();
    final receiver = syncSocket(context, SocketType.pair)..bind(address);
    final sender = syncSocket(context, SocketType.pair)..connect(address);

    sender.sendMessage(
      ZMessage()
        ..add(ZFrame(Uint8List(0)))
        ..add(ZFrame(Uint8List.fromList([1, 2])))
        ..add(ZFrame(Uint8List(0))),
    );

    final message = receiver.recv();
    expect(payloads(message), [
      [],
      [1, 2],
      [],
    ]);
    expect(message.map((frame) => frame.hasMore), [true, true, false]);
  });

  test('a string is received unchanged', () {
    final address = inprocAddress();
    final receiver = syncSocket(context, SocketType.pair)..bind(address);
    final sender = syncSocket(context, SocketType.pair)..connect(address);

    sender.sendString('My message');

    expect(String.fromCharCodes(receiver.recv().single.payload), 'My message');
  });

  test('a sub socket only receives subscribed topics', () {
    final address = inprocAddress();
    final publisher = syncSocket(context, SocketType.xPub)..bind(address);
    final subscriber = syncSocket(context, SocketType.sub)
      ..connect(address)
      ..subscribe('b');
    publisher.recv(); // Wait for the subscription

    publisher.sendString('a1');
    publisher.sendString('b1');

    expect(String.fromCharCodes(subscriber.recv().single.payload), 'b1');
  });

  test('a closed socket can not be used', () {
    final socket = context.createSyncSocket(SocketType.pair)
      ..close()
      ..close();

    expect(() => socket.send([1]), throwsStateError);
    expect(() => socket.recv(), throwsStateError);
    expect(() => socket.bind(inprocAddress()), throwsStateError);
  });

  test('errors are reported as ZeroMQException', () {
    final socket = syncSocket(context, SocketType.pair);

    expect(() => socket.connect('unknown://'), throwsA(isA<ZeroMQException>()));
    expect(() => socket.setOption(ZMQ_LINGER, 1.5), throwsArgumentError);
  });

  test('the draft API is available', () {
    // Required by the poller
    expect(context.hasDRAFT(), isTrue);
  });
}
