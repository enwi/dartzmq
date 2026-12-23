import 'dart:async';

import 'package:dartzmq/dartzmq.dart';
import 'package:test/test.dart';

import 'src/utils.dart';

void main() {
  setUpAll(loadLibzmq);

  ZContext createContext() {
    final context = ZContext();
    addTearDown(context.stop);
    return context;
  }

  test('messages are received immediately', () async {
    final context = createContext();
    final address = await tcpAddress();
    final server = asyncSocket(context, SocketType.router)..bind(address);
    final client = asyncSocket(context, SocketType.dealer)..connect(address);
    server.messages.listen(server.sendMessage);
    final replies = StreamIterator(client.messages);

    for (var i = 0; i < 1000; ++i) {
      client.send([i & 0xFF]);
      await replies.moveNext();
      expect(replies.current.single.payload, [i & 0xFF]);
    }
  });

  test('REQ and REP sockets can be listened to', () async {
    // Both can only receive again after sending, until then receiving fails
    // with EFSM instead of EAGAIN
    final context = createContext();
    final address = await tcpAddress();
    final server = asyncSocket(context, SocketType.rep)..bind(address);
    final client = asyncSocket(context, SocketType.req)..connect(address);
    server.messages.listen(server.sendMessage);
    final replies = StreamIterator(client.messages);

    for (var i = 0; i < 1000; ++i) {
      client.send([i & 0xFF]);
      await replies.moveNext();
      expect(replies.current.single.payload, [i & 0xFF]);
    }
  });

  for (final transport in ['inproc', 'tcp']) {
    test('no message is missed while sending using $transport', () async {
      // Sending can reset the file descriptor of a socket that has messages
      const count = 5000;
      final context = createContext();
      final address = transport == 'tcp' ? await tcpAddress() : inprocAddress();
      final sockets = [
        asyncSocket(context, SocketType.pair)..bind(address),
        asyncSocket(context, SocketType.pair)..connect(address),
      ];

      final done = sockets.map((socket) {
        final completer = Completer<void>();
        var received = 0;
        socket.messages.listen((_) {
          if (++received == count) {
            completer.complete();
          } else {
            socket.send([1]);
          }
        });
        return completer.future;
      }).toList();
      for (final socket in sockets) {
        socket.send([1]);
      }

      await Future.wait(done);
    });
  }

  test('many messages are received in order', () async {
    const count = 50000;
    final context = createContext();
    final address = inprocAddress();
    final receiver = asyncSocket(context, SocketType.pull)
      ..setOption(ZMQ_RCVHWM, 0)
      ..bind(address);
    final sender = asyncSocket(context, SocketType.push)
      ..setOption(ZMQ_SNDHWM, 0)
      ..connect(address);

    for (var i = 0; i < count; ++i) {
      sender.send([i & 0xFF, i >> 8]);
    }

    var expected = 0;
    await for (final payload in receiver.payloads.take(count)) {
      if ((payload[0] | payload[1] << 8) != expected++) {
        fail('Wrong order');
      }
    }
  });

  test('sockets can be closed while others receive messages', () async {
    final context = createContext();
    final address = inprocAddress();
    final receiver = asyncSocket(context, SocketType.pull)..bind(address);
    final sender = asyncSocket(context, SocketType.push)..connect(address);
    receiver.messages.listen((_) {});

    for (var i = 0; i < 100; ++i) {
      final otherAddress = await tcpAddress();
      final other = asyncSocket(context, SocketType.pull)..bind(otherAddress);
      final otherSender = asyncSocket(context, SocketType.push)
        ..connect(otherAddress);
      sender.send([1]);
      otherSender.send([i]);
      expect((await other.messages.first).single.payload, [i]);
      other.close();
      otherSender.close();
    }
  });

  test('receiving can be started and stopped repeatedly', () async {
    final context = createContext();

    for (var i = 0; i < 100; ++i) {
      final address = inprocAddress();
      final receiver = asyncSocket(context, SocketType.pull)..bind(address);
      final sender = asyncSocket(context, SocketType.push)..connect(address);
      if (i.isEven) {
        sender.send([i]);
        expect((await receiver.messages.first).single.payload, [i]);
      } else {
        receiver.messages.listen((_) {});
      }
      receiver.close();
      sender.close();
    }
  });

  group('thread safe sockets', () {
    test('receive messages immediately', () async {
      final context = createContext();
      final address = await tcpAddress();
      final server = asyncSocket(context, SocketType.channel)..bind(address);
      final client = asyncSocket(context, SocketType.channel)..connect(address);
      server.messages.listen(server.sendMessage);
      final replies = StreamIterator(client.messages);

      for (var i = 0; i < 1000; ++i) {
        client.send([i & 0xFF]);
        await replies.moveNext();
        expect(replies.current.single.payload, [i & 0xFF]);
      }
    });

    test('receive many messages in order', () async {
      const count = 50000;
      final context = createContext();
      final address = inprocAddress();
      final server = asyncSocket(context, SocketType.server)
        ..setOption(ZMQ_RCVHWM, 0)
        ..bind(address);
      final client = asyncSocket(context, SocketType.client)
        ..setOption(ZMQ_SNDHWM, 0)
        ..connect(address);

      for (var i = 0; i < count; ++i) {
        client.send([i & 0xFF, i >> 8]);
      }

      var expected = 0;
      await for (final payload in server.payloads.take(count)) {
        if ((payload[0] | payload[1] << 8) != expected++) {
          fail('Wrong order');
        }
      }
    });

    test('can be listened to repeatedly together with other sockets', () async {
      final context = createContext();
      final pullAddress = inprocAddress();
      final pull = asyncSocket(context, SocketType.pull)..bind(pullAddress);
      final push = asyncSocket(context, SocketType.push)..connect(pullAddress);
      final pulled = StreamIterator(pull.messages);

      for (var i = 0; i < 100; ++i) {
        final address = inprocAddress();
        final server = asyncSocket(context, SocketType.server)..bind(address);
        final client = asyncSocket(context, SocketType.client)
          ..connect(address);
        client.send([i]);
        push.send([i]);
        expect((await server.messages.first).single.payload, [i]);
        expect(await pulled.moveNext(), isTrue);
        expect(pulled.current.single.payload, [i]);
        server.close();
        client.close();
      }
    });
  });

  test('events of a monitored socket are received', () async {
    final context = createContext();
    final address = await tcpAddress();
    asyncSocket(context, SocketType.router).bind(address);
    final socket = context.createMonitoredSocket(SocketType.dealer);
    addTearDown(socket.close);

    final connected =
        socket.events.firstWhere((event) => event.event == ZEvent.CONNECTED);
    socket.connect(address);

    await connected;
  });

  group('stop completes', () {
    test('without any socket', () => ZContext().stop());

    test('directly after starting to listen', () async {
      final context = ZContext();
      final socket = context.createSocket(SocketType.pull)
        ..bind(inprocAddress());
      final done = expectLater(socket.messages, emitsDone);

      await context.stop();
      await done;
    });

    test('while listening', () async {
      final context = ZContext();
      context.createSocket(SocketType.pull)
        ..bind(inprocAddress())
        ..messages.listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 100));

      await Future.wait([context.stop(), context.stop()]);
    });
  }, timeout: const Timeout(Duration(seconds: 10)));
}
