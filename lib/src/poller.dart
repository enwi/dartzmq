part of 'zeromq.dart';

// Event driven receiving
// ======================
//
// [ZContext] has to notice when a socket can receive a message, without
// blocking its isolate. Most ZeroMQ sockets are not thread safe, so they must
// only be used by the isolate that created them.
//
// A helper isolate ([_pollerMain]) therefore waits in `zmq_poller_wait_all`
// and sends the id of every socket that might have become readable back to
// the owning isolate, which then receives all available messages itself (see
// [ZContext._receive]). The helper waits for
// - the file descriptor ([ZMQ_FD]) of sockets that are not thread safe. Only
//   the file descriptor is used by the helper, never the socket itself.
// - thread safe (draft) sockets like [SocketType.server] directly, as they do
//   not have a file descriptor, but may be used by any thread.
//
// Overview of one message:
//
//   owning isolate                       helper isolate
//   --------------                       --------------
//   _Poller.addFd(id, fd)  -- control --> watch fd
//                                        fd is signaled, stop watching fd
//   ZContext._handleSignaled(id) <-- port -- send id
//   receive all messages
//   _Poller.rearm(id)      -- control --> watch fd again
//
// Commands are sent through a PAIR socket using the inproc transport
// ("control"). This socket is part of the `zmq_poller` as well, so a command
// wakes the helper up immediately. Signals are sent back through a
// [SendPort], which is handled by the event loop of the owning isolate.

/// Commands of [_Poller] to its helper isolate.
///
/// Each command sent to [_pollerMain] consists of three 64 bit integers: the
/// [index] of the command, the id of the socket and a value depending on the
/// command. Unused values are 0.
enum _Command {
  /// Start watching a file descriptor, which is the value
  addFd,

  /// Start watching a thread safe socket, whose address is the value
  addSocket,

  /// Stop watching a socket, answered with an acknowledgement
  remove,

  /// Watch a socket again after it was signaled
  rearm,

  /// Stop the helper isolate, answered with an acknowledgement
  stop,
}

/// Waits for sockets to become readable without blocking the calling isolate.
///
/// Sockets stay in the isolate that created them. A helper isolate waits for
/// them and notifies the owning isolate, see the overview at the top of this
/// file.
///
/// A file descriptor stays signaled until the owner has processed the pending
/// commands of its socket, and a thread safe socket stays readable until the
/// owner has received its messages. The helper therefore stops watching a
/// socket after reporting it, until [rearm] is called.
///
/// Sockets are identified by an id chosen by the caller, which must be greater
/// than 0. File descriptors can not be used for this, as the same number might
/// be reused by the operating system once a socket is closed, and thread safe
/// sockets do not have one.
///
/// Lifecycle:
/// 1. The constructor spawns the helper isolate. Sockets added until it is
///    running are kept in [_pending].
/// 2. Once the helper reports that it is running, the pending sockets are sent
///    to it and [_onRunning] is called.
/// 3. [stop] stops the helper isolate and closes the control socket. A
///    stopped poller can not be started again, a new one has to be created.
///
/// All methods have to be called from the isolate that created the poller.
class _Poller {
  /// Used for a unique inproc endpoint of each poller of the process
  static int _nextEndpointId = 0;

  /// Context of the control socket, shared with the helper isolate
  final ZMQContext _context;

  /// Called with the id of a socket once it might have become readable
  final void Function(int id) _onSignaled;

  /// Called once the helper isolate is running, e.g. to stop it again if all
  /// sockets were removed in the meantime
  final void Function() _onRunning;

  /// Receives messages of the helper isolate, see [_handleMessage]
  final RawReceivePort _port = RawReceivePort();

  /// Socket used for waking up and controlling the helper isolate.
  /// It is bound by this isolate and connected by the helper isolate.
  late final ZMQSocket _control;

  /// Add commands of sockets added before the helper isolate was running, by
  /// id. Each one consists of the command and its value.
  final Map<int, MapEntry<_Command, int>> _pending = {};

  /// Is the helper isolate running and accepting commands?
  bool _running = false;

  /// Whether the helper isolate is running and accepting commands
  bool get isRunning => _running;

  /// Set once [stop] was called and completed once the helper isolate stopped
  Completer<void>? _stopCompleter;

  /// Creates the control socket and spawns the helper isolate.
  ///
  /// [_onSignaled] is called with the id of a socket every time it might have
  /// become readable and [_onRunning] once the helper isolate is running.
  ///
  /// Throws a [ZeroMQException] if the control socket can not be created.
  _Poller(this._context, this._onSignaled, this._onRunning) {
    _control = _bindings.zmq_socket(_context, ZMQ_PAIR);
    if (_control == nullptr) {
      _port.close();
      _checkErrorCode();
    }
    // Never block when closing the socket, even if the helper isolate died
    _setIntOption(_control, ZMQ_LINGER, 0);
    // Safeguard, so that we never block forever if the helper isolate died
    _setIntOption(_control, ZMQ_RCVTIMEO, 2000);

    final address = 'inproc://dartzmq-poller-${_nextEndpointId++}';
    final endpoint = address.toNativeUtf8();
    final rc = _bindings.zmq_bind(_control, endpoint);
    malloc.free(endpoint);
    _checkReturnCode(rc);

    _port.handler = _handleMessage;
    // The helper isolate only receives the address of the context, as native
    // resources can not be sent to another isolate. It connects its own end of
    // the control socket to the endpoint bound above.
    Isolate.spawn(
      _pollerMain,
      [_context.address, address, _port.sendPort],
      debugName: 'dartzmq-poller',
    ).then<void>((_) {}, onError: (Object error, StackTrace stackTrace) {
      _close();
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  /// Start watching the file descriptor [fd] of a socket that is not thread
  /// safe, see [_getFd]. The socket is identified by [id] from now on.
  ///
  /// [id] is reported to [_onSignaled] every time [fd] is signaled. After that
  /// it is not watched until [rearm] is called.
  void addFd(int id, int fd) => _add(_Command.addFd, id, fd);

  /// Start watching the thread safe [socket], which is identified by [id] from
  /// now on.
  ///
  /// [id] is reported to [_onSignaled] every time a message can be received.
  /// After that the socket is not watched until [rearm] is called.
  void addSocket(int id, ZMQSocket socket) =>
      _add(_Command.addSocket, id, socket.address);

  void _add(_Command command, int id, int value) {
    assert(id > 0);
    if (_running) {
      _send(command, id, value);
    } else {
      _pending[id] = MapEntry(command, value);
    }
  }

  /// Stop watching the socket with the given [id].
  ///
  /// It is safe to close the socket once this function returns: it blocks
  /// until the helper isolate acknowledged the command, so the helper never
  /// polls a closed socket or file descriptor, or one that was reused by the
  /// operating system for something else.
  ///
  /// A signal of [id] that is already on its way might still be reported to
  /// [_onSignaled] afterwards, so callers have to ignore unknown ids.
  void remove(int id) {
    if (_running) {
      _send(_Command.remove, id);
      _waitForAck();
    } else {
      _pending.remove(id);
    }
  }

  /// Watch the socket with the given [id] again after it was reported.
  ///
  /// Has to be called once all available messages were received, which also
  /// processes the pending commands of the socket and thereby resets its file
  /// descriptor. Until then the socket would be reported again and again, and
  /// the helper isolate would only spin.
  ///
  /// Unknown ids are ignored, e.g. if the socket was removed in the meantime.
  void rearm(int id) {
    if (_running) {
      _send(_Command.rearm, id);
    }
  }

  /// Stop the helper isolate.
  ///
  /// It is safe to close all sockets once this function returns. The returned
  /// [Future] completes when the context may be terminated, which is later if
  /// the helper isolate is still starting: it is stopped as soon as it is
  /// running, as the control socket of the helper has to be closed before the
  /// context is terminated.
  ///
  /// Calling this function more than once returns the same [Future].
  Future<void> stop() {
    final stopCompleter = _stopCompleter;
    if (stopCompleter != null) {
      return stopCompleter.future;
    }
    final completer = _stopCompleter = Completer<void>();
    _pending.clear();
    if (_running) {
      _stopHelper();
    }
    // Otherwise the helper is stopped as soon as it reports that it is running
    return completer.future;
  }

  /// Handles a message of the helper isolate: `null` once it is running,
  /// otherwise the id of a signaled socket.
  void _handleMessage(dynamic message) {
    if (message is int) {
      // Signals that arrive after the poller was stopped are ignored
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
    _pending.forEach((id, command) => _send(command.key, id, command.value));
    _pending.clear();
    _onRunning();
  }

  /// Stops the running helper isolate and waits until it acknowledged that
  /// it does not use any socket anymore
  void _stopHelper() {
    _send(_Command.stop);
    _waitForAck();
    _close();
  }

  /// Releases all resources of this isolate and completes [stop].
  /// Also used if the helper isolate could not be spawned.
  void _close() {
    _running = false;
    _port.close();
    _bindings.zmq_close(_control);
    final completer = _stopCompleter ??= Completer<void>();
    if (!completer.isCompleted) {
      completer.complete();
    }
  }

  /// Sends [command] with the given socket [id] and [value] to the helper
  /// isolate, retrying if a signal interrupted the call.
  ///
  /// Never blocks for long, as the inproc PAIR socket queues the command until
  /// the helper isolate reads it.
  void _send(_Command command, [int id = 0, int value = 0]) {
    final data = malloc<Int64>(3);
    data.asTypedList(3).setAll(0, [command.index, id, value]);
    int rc;
    do {
      rc = _bindings.zmq_send(_control, data.cast(), 3 * sizeOf<Int64>(), 0);
    } while (rc < 0 && _bindings.zmq_errno() == constants.EINTR);
    malloc.free(data);
    _checkReturnCode(rc);
  }

  /// Blocks until the helper isolate sent an acknowledgement, at most
  /// [ZMQ_RCVTIMEO] (2 seconds) in case the helper isolate died.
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

/// A socket watched by [_pollerMain]
class _PollerItem {
  /// File descriptor of a socket that is not thread safe
  final int fd;

  /// Thread safe socket, [nullptr] if [fd] is used
  final ZMQSocket socket;

  /// Is the socket watched, i.e. was it not reported since it was added or
  /// rearmed?
  bool armed = true;

  _PollerItem.fd(this.fd) : socket = nullptr;

  _PollerItem.socket(this.socket) : fd = 0;

  /// Adds this item to [poller] with the given [id] as user data
  void add(ZMQPoller poller, int id) {
    final userData = Pointer<Void>.fromAddress(id);
    _checkReturnCode(socket == nullptr
        ? _bindings.zmq_poller_add_fd(poller, fd, userData, ZMQ_POLLIN)
        : _bindings.zmq_poller_add(poller, socket, userData, ZMQ_POLLIN));
  }

  /// Watches this item if [armed] is true, otherwise it is ignored by [poller]
  void setArmed(ZMQPoller poller, bool armed) {
    this.armed = armed;
    final events = armed ? ZMQ_POLLIN : 0;
    _checkReturnCode(socket == nullptr
        ? _bindings.zmq_poller_modify_fd(poller, fd, events)
        : _bindings.zmq_poller_modify(poller, socket, events));
  }

  /// Removes this item from [poller]
  void remove(ZMQPoller poller) {
    _checkReturnCode(socket == nullptr
        ? _bindings.zmq_poller_remove_fd(poller, fd)
        : _bindings.zmq_poller_remove(poller, socket));
  }
}

/// Entry point of the helper isolate used by [_Poller].
///
/// [args] contains the address of the context, the endpoint of the control
/// socket and the [SendPort] used for reporting to the [_Poller].
///
/// The helper waits for the control socket and all armed sockets in one
/// `zmq_poller`. A signaled socket is reported by sending its id and disarmed
/// until a [_Command.rearm] command arrives. The helper runs until it receives
/// [_Command.stop] or the context is terminated.
Future<void> _pollerMain(List<Object> args) async {
  // Maximum time to block. The isolate regularly has to return to its event
  // loop, so that hot reload, hot restart and debugging keep working.
  const maxBlockTime = Duration(milliseconds: 500);

  final context = ZMQContext.fromAddress(args[0] as int);
  final endpoint = (args[1] as String).toNativeUtf8();
  final sendPort = args[2] as SendPort;

  final control = _bindings.zmq_socket(context, ZMQ_PAIR);
  // Deliver the last acknowledgement, even though the socket is closed right
  // after sending it
  _setIntOption(control, ZMQ_LINGER, -1);
  final rc = _bindings.zmq_connect(control, endpoint);
  malloc.free(endpoint);
  _checkReturnCode(rc);

  // The control socket is the only item without user data (id 0)
  var poller = _bindings.zmq_poller_new();
  _checkReturnCode(
      _bindings.zmq_poller_add(poller, control, nullptr, ZMQ_POLLIN));

  // Reused for every command
  final frame = ZMQBindings.allocateMessage();
  _bindings.zmq_msg_init(frame);
  // Content of an acknowledgement, which is a single byte
  final ack = malloc<Uint8>()..value = 0;

  // Sends an acknowledgement
  void sendAck() {
    while (_bindings.zmq_send(control, ack.cast(), 1, 0) < 0 &&
        _bindings.zmq_errno() == constants.EINTR) {}
  }

  // All watched sockets, by id
  final items = <int, _PollerItem>{};

  // Receives the events of `zmq_poller_wait_all`. Grows when needed.
  var capacity = 16;
  var events = malloc<ZMQPollerEvent>(capacity);
  var running = true;

  // Reports and disarms the signaled sockets of the first [count] events.
  // Returns whether there are commands, i.e. the control socket was signaled.
  bool reportSignaled(int count) {
    var hasCommands = false;
    for (var i = 0; i < count; ++i) {
      final id = events[i].userData.address;
      if (id == 0) {
        hasCommands = true;
        continue;
      }
      final item = items[id];
      if (item != null && item.armed) {
        item.setArmed(poller, false);
        sendPort.send(id);
      }
    }
    return hasCommands;
  }

  // Processes all queued commands without blocking
  void processCommands() {
    while (
        running && _bindings.zmq_msg_recv(frame, control, ZMQ_DONTWAIT) >= 0) {
      final data = _bindings.zmq_msg_data(frame).cast<Uint8>();
      // Copy the data first, as it might not be aligned for 64 bit integers
      final command = Uint8List.fromList(data.asTypedList(3 * sizeOf<Int64>()))
          .buffer
          .asInt64List();
      final id = command[1];
      final type = _Command.values[command[0]];
      switch (type) {
        case _Command.addFd:
        case _Command.addSocket:
          final item = type == _Command.addFd
              ? _PollerItem.fd(command[2])
              : _PollerItem.socket(ZMQSocket.fromAddress(command[2]));
          item.add(poller, id);
          items[id] = item;
          break;
        case _Command.remove:
          items.remove(id)?.remove(poller);
          sendAck();
          break;
        case _Command.rearm:
          final item = items[id];
          if (item != null && !item.armed) {
            item.setArmed(poller, true);
          }
          break;
        case _Command.stop:
          running = false;
          break;
      }
    }
  }

  // Tell the owner that commands are accepted now
  sendPort.send(null);

  // Time since the isolate last returned to its event loop
  final sinceYield = Stopwatch()..start();
  while (running) {
    if (items.length + 1 > capacity) {
      malloc.free(events);
      capacity = (items.length + 1) * 2;
      events = malloc<ZMQPollerEvent>(capacity);
    }

    final count = _bindings.zmq_poller_wait_all(
        poller, events, items.length + 1, maxBlockTime.inMilliseconds);
    if (count < 0 && _bindings.zmq_errno() == ETERM) {
      // The context was terminated, so the control socket can not be used
      // anymore
      break;
    }

    // Report signaled sockets before processing commands, so that a rearm
    // command that is already queued can arm them again
    if (reportSignaled(count)) {
      processCommands();
    }

    // zmq_poller_wait_all blocks the whole isolate, which therefore has to
    // return to its event loop regularly. Doing so after a timeout or error,
    // or after [maxBlockTime] of constant activity, keeps the latency low.
    if (running && (count <= 0 || sinceYield.elapsed > maxBlockTime)) {
      await Future<void>.delayed(Duration.zero);
      sinceYield.reset();
    }
  }

  // Destroying the poller detaches it from all thread safe sockets, which
  // therefore have to be open still: the owner only closes them after the
  // acknowledgement below.
  final pollerPointer = malloc<ZMQPoller>()..value = poller;
  _bindings.zmq_poller_destroy(pollerPointer);
  malloc.free(pollerPointer);
  poller = nullptr;
  if (!running) {
    sendAck();
  }

  malloc.free(events);
  malloc.free(ack);
  _bindings.zmq_msg_close(frame);
  malloc.free(frame);
  _bindings.zmq_close(control);
}

/// Sets the integer [option] of [socket] to [value].
///
/// Throws a [ZeroMQException] on failure.
void _setIntOption(ZMQSocket socket, int option, int value) {
  final ptr = malloc<Int32>()..value = value;
  final rc =
      _bindings.zmq_setsockopt(socket, option, ptr.cast(), sizeOf<Int32>());
  malloc.free(ptr);
  _checkReturnCode(rc);
}

/// Returns the file descriptor of [socket] or null if it does not have one,
/// which is the case for the thread safe (draft) socket types.
///
/// The file descriptor is signaled when the socket might have become readable
/// or writable, and stays signaled until [_isReadable] was called. It must
/// only be used for waiting, never for reading or writing.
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
/// received.
///
/// Reading [ZMQ_EVENTS] resets the file descriptor of the socket (see
/// [_getFd]). Messages that became available this way are not signaled
/// anymore, so they have to be received right away.
///
/// Much slower than receiving a message, as libzmq always checks for new
/// commands here, which takes a system call. Receiving with [ZMQ_DONTWAIT]
/// only does so from time to time.
///
/// Throws a [ZeroMQException] on failure.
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
