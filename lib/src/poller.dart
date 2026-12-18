part of 'zeromq.dart';

/// Commands sent from [_FdPoller] to [_fdPollerMain].
/// Each command consists of three 64 bit integers: command, id and fd
const int _cmdAdd = 0;
const int _cmdRemove = 1;
const int _cmdRearm = 2;
const int _cmdStop = 3;

/// Waits for sockets to become readable without blocking the calling isolate.
///
/// ZeroMQ sockets must not be shared between threads, so the sockets always
/// stay in the isolate that created them. Only their file descriptor
/// ([ZMQ_FD]) is handed to a helper isolate, which blocks until one of them is
/// signaled and then notifies the owning isolate.
///
/// A signaled file descriptor stays signaled until the owner has processed the
/// socket's pending commands. The helper therefore ignores a file descriptor
/// after reporting it, until [rearm] is called.
class _FdPoller {
  static int _nextEndpointId = 0;

  final ZMQContext _context;

  /// Called with the id of a file descriptor once it is signaled
  final void Function(int id) _onSignaled;

  /// Called once the helper isolate is running
  final void Function() _onRunning;

  final RawReceivePort _port = RawReceivePort();

  /// Socket used for waking up and controlling the helper isolate
  late final ZMQSocket _control;

  /// File descriptors added before the helper isolate was running
  final Map<int, int> _pending = {};

  /// Is the helper isolate running?
  bool _running = false;
  bool get isRunning => _running;

  Completer<void>? _stopCompleter;

  _FdPoller(this._context, this._onSignaled, this._onRunning) {
    _control = _bindings.zmq_socket(_context, ZMQ_PAIR);
    if (_control == nullptr) {
      _port.close();
      _checkErrorCode();
    }
    _setIntOption(_control, ZMQ_LINGER, 0);
    // Safeguard, so that we never block forever if the helper isolate died
    _setIntOption(_control, ZMQ_RCVTIMEO, 2000);

    final address = 'inproc://dartzmq-poller-${_nextEndpointId++}';
    final endpoint = address.toNativeUtf8();
    final rc = _bindings.zmq_bind(_control, endpoint);
    malloc.free(endpoint);
    _checkReturnCode(rc);

    _port.handler = _handleMessage;
    Isolate.spawn(
      _fdPollerMain,
      [_context.address, address, _port.sendPort],
      debugName: 'dartzmq-poller',
    ).then<void>((_) {}, onError: (Object error, StackTrace stackTrace) {
      _close();
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  /// Start watching [fd]
  void add(int id, int fd) {
    if (_running) {
      _send(_cmdAdd, id, fd);
    } else {
      _pending[id] = fd;
    }
  }

  /// Stop watching the file descriptor with the given [id].
  /// It is safe to close the corresponding socket once this function returns.
  void remove(int id) {
    if (_running) {
      _send(_cmdRemove, id);
      _waitForAck();
    } else {
      _pending.remove(id);
    }
  }

  /// Watch the file descriptor with the given [id] again after it was reported
  void rearm(int id) {
    if (_running) {
      _send(_cmdRearm, id);
    }
  }

  /// Stop the helper isolate.
  /// It is safe to close all sockets once this function returns. The returned
  /// [Future] completes when the context may be terminated.
  Future<void> stop() {
    final completer = _stopCompleter ??= Completer<void>();
    _pending.clear();
    if (_running) {
      _stopHelper();
    }
    // Otherwise the helper is stopped as soon as it reports that it is running
    return completer.future;
  }

  void _handleMessage(dynamic message) {
    if (message is int) {
      if (_running) {
        _onSignaled(message);
      }
      return;
    }

    // Helper isolate is up and running
    _running = true;
    if (_stopCompleter != null) {
      _stopHelper();
      return;
    }
    _pending.forEach((id, fd) => _send(_cmdAdd, id, fd));
    _pending.clear();
    _onRunning();
  }

  void _stopHelper() {
    _send(_cmdStop);
    _waitForAck();
    _close();
  }

  void _close() {
    _running = false;
    _port.close();
    _bindings.zmq_close(_control);
    final completer = _stopCompleter ??= Completer<void>();
    if (!completer.isCompleted) {
      completer.complete();
    }
  }

  void _send(int command, [int id = 0, int fd = 0]) {
    final data = malloc<Int64>(3);
    data.asTypedList(3).setAll(0, [command, id, fd]);
    int rc;
    do {
      rc = _bindings.zmq_send(_control, data.cast(), 3 * sizeOf<Int64>(), 0);
    } while (rc < 0 && _bindings.zmq_errno() == constants.EINTR);
    malloc.free(data);
    _checkReturnCode(rc);
  }

  void _waitForAck() {
    final frame = ZMQBindings.allocateMessage();
    _bindings.zmq_msg_init(frame);
    int rc;
    do {
      rc = _bindings.zmq_msg_recv(frame, _control, 0);
    } while (rc < 0 && _bindings.zmq_errno() == constants.EINTR);
    _bindings.zmq_msg_close(frame);
    malloc.free(frame);
    if (rc < 0) {
      log('Poller isolate did not respond', name: 'dartzmq');
    }
  }
}

/// Entry point of the helper isolate used by [_FdPoller]
Future<void> _fdPollerMain(List<Object> args) async {
  // Maximum time to block. The isolate regularly has to return to its event
  // loop, so that hot reload, hot restart and debugging keep working.
  const maxBlockTime = Duration(milliseconds: 500);

  final context = ZMQContext.fromAddress(args[0] as int);
  final endpoint = (args[1] as String).toNativeUtf8();
  final sendPort = args[2] as SendPort;

  final control = _bindings.zmq_socket(context, ZMQ_PAIR);
  _setIntOption(control, ZMQ_LINGER, -1);
  final rc = _bindings.zmq_connect(control, endpoint);
  malloc.free(endpoint);
  _checkReturnCode(rc);

  final frame = ZMQBindings.allocateMessage();
  _bindings.zmq_msg_init(frame);
  final ack = malloc<Uint8>()..value = 0;

  /// Sends an acknowledgement
  void sendAck() {
    while (_bindings.zmq_send(control, ack.cast(), 1, 0) < 0 &&
        _bindings.zmq_errno() == constants.EINTR) {}
  }

  final fds = <int, int>{};
  final armed = <int>{};
  var items = _PollItems(16);
  var running = true;

  sendPort.send(null);

  final sinceYield = Stopwatch()..start();
  while (running) {
    if (armed.length + 1 > items.capacity) {
      items.free();
      items = _PollItems((armed.length + 1) * 2);
    }
    items.set(0, control, 0);
    final ids = armed.toList(growable: false);
    for (var i = 0; i < ids.length; ++i) {
      items.set(i + 1, nullptr, fds[ids[i]]!);
    }

    final count = _bindings.zmq_poll(
        items.pointer, ids.length + 1, maxBlockTime.inMilliseconds);
    if (count < 0 && _bindings.zmq_errno() == ETERM) {
      break;
    }

    if (count > 0) {
      for (var i = 0; i < ids.length; ++i) {
        if (items.isSignaled(i + 1)) {
          armed.remove(ids[i]);
          sendPort.send(ids[i]);
        }
      }

      while (running &&
          _bindings.zmq_msg_recv(frame, control, ZMQ_DONTWAIT) >= 0) {
        final data = _bindings.zmq_msg_data(frame).cast<Uint8>();
        final command =
            Uint8List.fromList(data.asTypedList(3 * sizeOf<Int64>()))
                .buffer
                .asInt64List();
        final id = command[1];
        switch (command[0]) {
          case _cmdAdd:
            fds[id] = command[2];
            armed.add(id);
            break;
          case _cmdRemove:
            fds.remove(id);
            armed.remove(id);
            sendAck();
            break;
          case _cmdRearm:
            if (fds.containsKey(id)) {
              armed.add(id);
            }
            break;
          case _cmdStop:
            sendAck();
            running = false;
            break;
        }
      }
    }

    if (running && (count <= 0 || sinceYield.elapsed > maxBlockTime)) {
      await Future<void>.delayed(Duration.zero);
      sinceYield.reset();
    }
  }

  items.free();
  malloc.free(ack);
  _bindings.zmq_msg_close(frame);
  malloc.free(frame);
  _bindings.zmq_close(control);
}

/// Native array of `zmq_pollitem_t`, whose layout differs on Windows
class _PollItems {
  final int capacity;
  final Pointer<Void> pointer;

  _PollItems(this.capacity)
      : pointer = malloc
            .allocate<Uint8>(capacity *
                (Platform.isWindows
                    ? sizeOf<ZMQPollItemWindows>()
                    : sizeOf<ZMQPollItem>()))
            .cast();

  void set(int index, ZMQSocket socket, int fd) {
    if (Platform.isWindows) {
      pointer.cast<ZMQPollItemWindows>()[index]
        ..socket = socket
        ..fd = fd
        ..events = ZMQ_POLLIN
        ..revents = 0;
    } else {
      pointer.cast<ZMQPollItem>()[index]
        ..socket = socket
        ..fd = fd
        ..events = ZMQ_POLLIN
        ..revents = 0;
    }
  }

  bool isSignaled(int index) =>
      (Platform.isWindows
          ? pointer.cast<ZMQPollItemWindows>()[index].revents
          : pointer.cast<ZMQPollItem>()[index].revents) !=
      0;

  void free() => malloc.free(pointer);
}

void _setIntOption(ZMQSocket socket, int option, int value) {
  final ptr = malloc<Int32>()..value = value;
  final rc =
      _bindings.zmq_setsockopt(socket, option, ptr.cast(), sizeOf<Int32>());
  malloc.free(ptr);
  _checkReturnCode(rc);
}

/// Returns the file descriptor of [socket] or null if it does not have one,
/// which is the case for the thread safe (draft) socket types
int? _getFd(ZMQSocket socket) {
  // SOCKET on Windows, int on all other platforms
  final size = Platform.isWindows ? 8 : 4;
  final value = malloc<Int64>()..value = 0;
  final length = malloc<Size>()..value = size;
  final rc = _bindings.zmq_getsockopt(socket, ZMQ_FD, value.cast(), length);
  final fd = size == 8 ? value.value : value.cast<Int32>().value;
  malloc.free(value);
  malloc.free(length);
  return rc < 0 ? null : fd;
}

/// Processes pending commands of [socket] and returns whether a message can be
/// received
bool _isReadable(ZMQSocket socket) {
  final value = malloc<Int32>()..value = 0;
  final length = malloc<Size>()..value = sizeOf<Int32>();
  int rc;
  do {
    rc = _bindings.zmq_getsockopt(socket, ZMQ_EVENTS, value.cast(), length);
  } while (rc < 0 && _bindings.zmq_errno() == constants.EINTR);
  final events = value.value;
  malloc.free(value);
  malloc.free(length);
  _checkReturnCode(rc);
  return events & ZMQ_POLLIN != 0;
}
