import 'package:dartzmq/dartzmq.dart';
import 'package:test/test.dart';

import 'src/utils.dart';

void main() {
  setUpAll(loadLibzmq);

  test('socket types have the same numbers as in zmq.h', () {
    expect({
      for (final type in SocketType.values) type.name: type.value
    }, {
      'pair': 0,
      'pub': 1,
      'sub': 2,
      'req': 3,
      'rep': 4,
      'dealer': 5,
      'router': 6,
      'pull': 7,
      'push': 8,
      'xPub': 9,
      'xSub': 10,
      'stream': 11,
      'server': 12,
      'client': 13,
      'radio': 14,
      'dish': 15,
      'gather': 16,
      'scatter': 17,
      'raw': 18,
      'peer': 19,
      'channel': 20,
    });
  });

  for (final types in [
    [SocketType.scatter, SocketType.gather],
    [SocketType.channel, SocketType.channel],
    [SocketType.client, SocketType.server],
  ]) {
    test('${types[0].name} can send to ${types[1].name}', () {
      final context = ZContext();
      final address = inprocAddress();
      final receiver = syncSocket(context, types[1])..bind(address);
      final sender = syncSocket(context, types[0])..connect(address);

      sender.send([42]);

      expect(receiver.recv().single.payload, [42]);
    });
  }

  test('EAGAIN is the error code for no message being available', () {
    final socket = syncSocket(ZContext(), SocketType.pull)
      ..bind(inprocAddress());

    expect(
        () => socket.recv(flags: ZMQ_DONTWAIT),
        throwsA(isA<ZeroMQException>()
            .having((e) => e.errorCode, 'errorCode', constants.EAGAIN)));
  });

  test('EADDRINUSE is the error code for an address in use', () async {
    final context = ZContext();
    final address = await tcpAddress();
    syncSocket(context, SocketType.pull).bind(address);

    expect(
        () => syncSocket(context, SocketType.pull).bind(address),
        throwsA(isA<ZeroMQException>()
            .having((e) => e.errorCode, 'errorCode', constants.EADDRINUSE)));
  });
}
