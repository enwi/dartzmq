// Measures the throughput (PUSH/PULL) and latency (REQ/REP) of dartzmq
// between two processes over TCP loopback.
//
// Compile it first, as the JIT is slower and warms up during the measurement:
//   dart compile exe benchmark/bench.dart -o build/bench
//   build/bench [--duration=1] [--warmup=0.2] [--json]
//
// On macOS run tool/build_macos_test_library.sh first, on Linux set
// LD_LIBRARY_PATH to the directory of libzmq.so, see the README.
//
// The main process measures, the other side runs in a second process that is
// started for every measurement:
// - Throughput: a sender pushes messages of a fixed size as fast as possible,
//   the main process receives them either from the [ZSocket.messages] stream
//   ("async") or by calling [ZSyncSocket.recv] in a loop ("sync").
// - Latency: an echo server answers requests, the main process sends a request
//   and waits for the reply, either from the stream of a [ZSocket] ("async")
//   or by calling [ZSyncSocket.recv] ("sync").
//
// Set BENCH_PEER to another compiled program that understands the same peer
// commands to run it as the other side, e.g. a port of this benchmark to
// another ZeroMQ library.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartzmq/dartzmq.dart';

const throughputSizes = [
  16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, //
  16384, 32768
];
const latencySizes = [16, 32, 64, 128, 256, 512, 1024, 2048, 4096];

/// How long the other process keeps running after the measurement, so that the
/// measurement never waits for it
const peerGrace = Duration(seconds: 2);

Future<void> main(List<String> args) async {
  _loadLibzmq();
  if (args.isNotEmpty && args.first == 'peer') {
    return _peer(args.skip(1).toList());
  }

  final options = {
    for (final arg in args.where((arg) => arg.startsWith('--')))
      arg.substring(2).split('=').first:
          arg.contains('=') ? arg.split('=')[1] : 'true',
  };
  final duration = _seconds(options['duration'] ?? '1');
  final warmup = _seconds(options['warmup'] ?? '0.2');
  final json = options.containsKey('json');

  final results = <Map<String, Object>>[];
  void report(Map<String, Object> result) {
    results.add(result);
    stderr.writeln(jsonEncode(result));
  }

  for (final mode in ['sync', 'async']) {
    for (final size in throughputSizes) {
      report(await _throughput(mode, size, warmup, duration));
    }
  }
  for (final mode in ['sync', 'async']) {
    for (final size in latencySizes) {
      report(await _latency(mode, size, warmup, duration));
    }
  }

  if (json) {
    for (final result in results) {
      stdout.writeln(jsonEncode(result));
    }
  } else {
    _printTables(results);
  }
}

/// Receives messages of [size] bytes from a sender process for [duration]
Future<Map<String, Object>> _throughput(
    String mode, int size, Duration warmup, Duration duration) async {
  final address = await _tcpAddress();
  final context = ZContext();
  final total = warmup + duration;

  var count = 0;
  var bytes = 0;
  late Duration elapsed;
  // Starts with the first message, so that connecting is not measured
  final clock = Stopwatch();
  var measuring = false;

  // Returns true once the measurement is complete
  bool received(int length) {
    if (!clock.isRunning) {
      clock.start();
    }
    if (!measuring && clock.elapsed >= warmup) {
      measuring = true;
      count = 0;
      bytes = 0;
      clock
        ..reset()
        ..start();
    }
    ++count;
    bytes += length;
    if (measuring && clock.elapsed >= duration) {
      elapsed = clock.elapsed;
      return true;
    }
    return false;
  }

  final peer = await _startPeer(
      ['push', address, '$size', '${(total + peerGrace).inMilliseconds}']);
  if (mode == 'sync') {
    final socket = context.createSyncSocket(SocketType.pull)
      ..setOption(ZMQ_RCVTIMEO, 5000)
      ..setOption(ZMQ_LINGER, 0)
      ..bind(address);
    while (!received(socket.recv().first.payload.length)) {}
    socket.close();
  } else {
    final socket = context.createSocket(SocketType.pull)
      ..setOption(ZMQ_LINGER, 0)
      ..bind(address);
    final done = Completer<void>();
    final subscription = socket.messages.listen((message) {
      if (received(message.first.payload.length) && !done.isCompleted) {
        done.complete();
      }
    });
    await done.future.timeout(total + const Duration(seconds: 5));
    await subscription.cancel();
    socket.close();
  }
  await _stopPeer(peer);
  await context.stop();

  final seconds = elapsed.inMicroseconds / 1e6;
  return {
    'test': 'throughput',
    'mode': mode,
    'size': size,
    'messages': count,
    'msgs_per_s': (count / seconds).round(),
    'mb_per_s': double.parse((bytes / seconds / 1e6).toStringAsFixed(1)),
  };
}

/// Measures round trips with messages of [size] bytes to an echo process
Future<Map<String, Object>> _latency(
    String mode, int size, Duration warmup, Duration duration) async {
  final address = await _tcpAddress();
  final context = ZContext();
  final payload = Uint8List(size);
  final samples = <int>[];
  final roundTrip = Stopwatch();
  final clock = Stopwatch();

  final peer = await _startPeer(['rep', address]);
  if (mode == 'sync') {
    final socket = context.createSyncSocket(SocketType.req)
      ..setOption(ZMQ_RCVTIMEO, 5000)
      ..setOption(ZMQ_LINGER, 0)
      ..connect(address);
    clock.start();
    while (clock.elapsed < warmup + duration) {
      roundTrip
        ..reset()
        ..start();
      socket.send(payload);
      socket.recv();
      if (clock.elapsed >= warmup) {
        samples.add(roundTrip.elapsedMicroseconds);
      }
    }
    socket.close();
  } else {
    final socket = context.createSocket(SocketType.req)
      ..setOption(ZMQ_LINGER, 0)
      ..connect(address);
    final replies = StreamIterator(socket.messages);
    clock.start();
    while (clock.elapsed < warmup + duration) {
      roundTrip
        ..reset()
        ..start();
      socket.send(payload);
      if (!await replies.moveNext().timeout(const Duration(seconds: 5))) {
        throw StateError('Socket closed');
      }
      if (clock.elapsed >= warmup) {
        samples.add(roundTrip.elapsedMicroseconds);
      }
    }
    await replies.cancel();
    socket.close();
  }
  await _stopPeer(peer);
  await context.stop();

  samples.sort();
  int percentile(double p) => samples[((samples.length - 1) * p).round()];
  return {
    'test': 'latency',
    'mode': mode,
    'size': size,
    'round_trips': samples.length,
    'p50_us': percentile(0.5),
    'p99_us': percentile(0.99),
  };
}

/// The other side of a measurement, runs in its own process
Future<void> _peer(List<String> args) async {
  final context = ZContext();
  switch (args.first) {
    case 'push':
      // Sends messages as fast as possible until the time is up
      final address = args[1];
      final payload = Uint8List(int.parse(args[2]));
      final until = Duration(milliseconds: int.parse(args[3]));
      final socket = context.createSyncSocket(SocketType.push)
        ..setOption(ZMQ_SNDTIMEO, 500)
        ..setOption(ZMQ_LINGER, 0)
        ..connect(address);
      final clock = Stopwatch()..start();
      try {
        while (clock.elapsed < until) {
          for (var i = 0; i < 64; ++i) {
            socket.send(payload);
          }
        }
      } on ZeroMQException {
        // The receiver is done and does not read anymore
      }
      socket.close();
      break;
    case 'rep':
      // Echoes requests until there were none for a second
      final socket = context.createSyncSocket(SocketType.rep)
        ..setOption(ZMQ_RCVTIMEO, 1000)
        ..setOption(ZMQ_LINGER, 0)
        ..bind(args[1]);
      stdout.writeln('ready');
      try {
        while (true) {
          socket.send(socket.recv().first.payload);
        }
      } on ZeroMQException {
        // No more requests
      }
      socket.close();
      break;
  }
  await context.stop();
  // Exit without waiting for anything else, e.g. stdout of the parent
  exit(0);
}

Future<Process> _startPeer(List<String> args) async {
  // A compiled executable starts itself, otherwise the script is run again
  const compiled = bool.fromEnvironment('dart.vm.product');
  // BENCH_PEER runs another compiled benchmark as the peer
  final other = Platform.environment['BENCH_PEER'];
  final process = await Process.start(other ?? Platform.resolvedExecutable, [
    if (!compiled && other == null) Platform.script.toFilePath(),
    'peer',
    ...args,
  ]);
  process.stderr.transform(utf8.decoder).listen(stderr.write);
  final lines =
      process.stdout.transform(utf8.decoder).transform(const LineSplitter());
  if (args.first == 'rep') {
    // The echo server binds, so wait until it is ready
    await lines.firstWhere((line) => line == 'ready');
  } else {
    lines.listen((_) {});
  }
  return process;
}

Future<void> _stopPeer(Process process) async {
  final exitCode = await process.exitCode.timeout(peerGrace * 3, onTimeout: () {
    process.kill();
    return -1;
  });
  if (exitCode != 0) {
    stderr.writeln('Peer exited with $exitCode');
  }
}

/// Returns an unused local TCP address
Future<String> _tcpAddress() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return 'tcp://127.0.0.1:$port';
}

Duration _seconds(String value) =>
    Duration(microseconds: (double.parse(value) * 1e6).round());

/// Makes libzmq available outside of Flutter, like the tests do
void _loadLibzmq() {
  final path = Platform.environment['DARTZMQ_LIBRARY'] ??
      (Platform.isMacOS ? 'build/test/libzmq.dylib' : null);
  if (path != null) {
    DynamicLibrary.open(File(path).absolute.path);
  }
}

void _printTables(List<Map<String, Object>> results) {
  String row(List<Object> cells) =>
      '| ${cells.map((cell) => '$cell'.padLeft(10)).join(' | ')} |';
  String size(Object bytes) {
    final value = bytes as int;
    return value >= 1024 ? '${value ~/ 1024} KiB' : '$value B';
  }

  Map<String, Object> find(String test, String mode, int size) =>
      results.firstWhere((result) =>
          result['test'] == test &&
          result['mode'] == mode &&
          result['size'] == size);

  stdout
    ..writeln('PUSH/PULL throughput, msgs/s (MB/s)')
    ..writeln(row(['size', 'sync', 'async']))
    ..writeln(row(['---', '---', '---']));
  for (final bytes in throughputSizes) {
    final sync = find('throughput', 'sync', bytes);
    final async = find('throughput', 'async', bytes);
    stdout.writeln(row([
      size(bytes),
      '${sync['msgs_per_s']} (${sync['mb_per_s']})',
      '${async['msgs_per_s']} (${async['mb_per_s']})',
    ]));
  }

  stdout
    ..writeln()
    ..writeln('REQ/REP latency, p50 / p99 in µs')
    ..writeln(row(['size', 'sync', 'async']))
    ..writeln(row(['---', '---', '---']));
  for (final bytes in latencySizes) {
    final sync = find('latency', 'sync', bytes);
    final async = find('latency', 'async', bytes);
    stdout.writeln(row([
      size(bytes),
      '${sync['p50_us']} / ${sync['p99_us']}',
      '${async['p50_us']} / ${async['p99_us']}',
    ]));
  }
}
