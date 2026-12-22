part of 'zeromq.dart';

// Event driven receiving
// ======================
//
// [ZContext] has to notice when a socket can receive a message, without
// blocking its isolate and without using the socket in another thread, as
// ZeroMQ sockets are not thread safe.
//
// Every socket that is not thread safe has a file descriptor ([ZMQ_FD]) that
// is signaled whenever the state of the socket might have changed. Only these
// file descriptors are handed to a helper isolate ([_fdPollerMain]), which
// blocks in `zmq_poll` until one of them is signaled and then sends the id of
// the socket back to the owning isolate. The owning isolate then receives all
// available messages itself (see [ZContext._receive]).
//
// Overview of one message:
//
//   owning isolate                       helper isolate
//   --------------                       --------------
//   _FdPoller.add(id, fd)  -- control --> watch fd
//                                        fd is signaled, stop watching fd
//   ZContext._handleSignaled(id) <-- port -- send id
//   receive all messages
//   _FdPoller.rearm(id)    -- control --> watch fd again
//
// Commands are sent through a PAIR socket using the inproc transport
// ("control"). This socket is polled by the helper as well, so a command
// wakes it up immediately. Signals are sent back through a [SendPort], which
// is handled by the event loop of the owning isolate.
//
// Thread safe (draft) socket types do not have a file descriptor and are
// still polled using the `pollingInterval` of [ZContext].

/// Command of [_FdPoller] to start watching a file descriptor
///
/// Each command sent to [_fdPollerMain] consists of three 64 bit integers:
/// the command, the id of the file descriptor and the file descriptor itself.
/// Unused values are 0.
const int _cmdAdd = 0;

/// Command to stop watching a file descriptor, answered with an
/// acknowledgement
const int _cmdRemove = 1;

/// Command to watch a file descriptor again after it was signaled
const int _cmdRearm = 2;

/// Command to stop the helper isolate, answered with an acknowledgement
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
///
/// File descriptors are identified by an id chosen by the caller, as the same
/// number might be reused by the operating system once a socket is closed.
///
/// Lifecycle:
/// 1. The constructor spawns the helper isolate. File descriptors added until
///    it is running are kept in [_pending].
/// 2. Once the helper reports that it is running, the pending file
///    descriptors are sent to it and [_onRunning] is called.
/// 3. [stop] stops the helper isolate and closes the control socket. A
///    stopped poller can not be started again, a new one has to be created.
///
/// All methods have to be called from the isolate that created the poller.
class _FdPoller {
  /// Used for a unique inproc endpoint of each poller of the process
  static int _nextEndpointId = 0;

  /// Context of the control socket, shared with the helper isolate
  final ZMQContext _context;

  /// Called with the id of a file descriptor once it is signaled
  final void Function(int id) _onSignaled;

  /// Called once the helper isolate is running, e.g. to stop it again if all
  /// sockets were removed in the meantime
  final void Function() _onRunning;

  /// Receives messages of the helper isolate, see [_handleMessage]
  final RawReceivePort _port = RawReceivePort();

  /// Socket used for waking up and controlling the helper isolate.
  /// It is bound by this isolate and connected by the helper isolate.
  late final ZMQSocket _control;

  /// File descriptors added before the helper isolate was running, by id
  final Map<int, int> _pending = {};

  /// Is the helper isolate running and accepting commands?
  bool _running = false;

  /// Whether the helper isolate is running and accepting commands
  bool get isRunning => _running;

  /// Set once [stop] was called and completed once the helper isolate stopped
  Completer<void>? _stopCompleter;

  /// Creates the control socket and spawns the helper isolate.
  ///
  /// [_onSignaled] is called with the id of a file descriptor every time it
  /// was signaled and [_onRunning] once the helper isolate is running.
  ///
  /// Throws a [ZeroMQException] if the control socket can not be created.
  _FdPoller(this._context, this._onSignaled, this._onRunning) {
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
      _fdPollerMain,
      [_context.address, address, _port.sendPort],
      debugName: 'dartzmq-poller',
    ).then<void>((_) {}, onError: (Object error, StackTrace stackTrace) {
      _close();
      Error.throwWithStackTrace(error, stackTrace);
    });
  }

  /// Start watching [fd], which is identified by [id] from now on.
  ///
  /// [id] is reported to [_onSignaled] every time [fd] is signaled. After that
  /// the file descriptor is not watched until [rearm] is called.
  void add(int id, int fd) {
    if (_running) {
      _send(_cmdAdd, id, fd);
    } else {
      _pending[id] = fd;
    }
  }

  /// Stop watching the file descriptor with the given [id].
  ///
  /// It is safe to close the corresponding socket once this function returns:
  /// it blocks until the helper isolate acknowledged the command, so the
  /// helper never polls a closed file descriptor, or one that was reused by
  /// the operating system for something else.
  ///
  /// A signal of [id] that is already on its way might still be reported to
  /// [_onSignaled] afterwards, so callers have to ignore unknown ids.
  void remove(int id) {
    if (_running) {
      _send(_cmdRemove, id);
      _waitForAck();
    } else {
      _pending.remove(id);
    }
  }

  /// Watch the file descriptor with the given [id] again after it was reported.
  ///
  /// Has to be called once all pending commands of the socket were processed,
  /// e.g. by reading [ZMQ_EVENTS] until no message can be received anymore.
  /// Until then the file descriptor stays signaled, and watching it would only
  /// make the helper isolate spin.
  ///
  /// Unknown ids are ignored, e.g. if the file descriptor was removed in the
  /// meantime.
  void rearm(int id) {
    if (_running) {
      _send(_cmdRearm, id);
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
    final completer = _stopCompleter ??= Completer<void>();
    _pending.clear();
    if (_running) {
      _stopHelper();
    }
    // Otherwise the helper is stopped as soon as it reports that it is running
    return completer.future;
  }

  /// Handles a message of the helper isolate: `null` once it is running,
  /// otherwise the id of a signaled file descriptor.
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
    _pending.forEach((id, fd) => _send(_cmdAdd, id, fd));
    _pending.clear();
    _onRunning();
  }

  /// Stops the running helper isolate and waits until it acknowledged that
  /// it does not use the control socket anymore
  void _stopHelper() {
    _send(_cmdStop);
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

  /// Sends [command] for the file descriptor [fd] with the given [id] to the
  /// helper isolate, retrying if a signal interrupted the call.
  ///
  /// Never blocks for long, as the inproc PAIR socket queues the command until
  /// the helper isolate reads it.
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

/// Entry point of the helper isolate used by [_FdPoller].
///
/// [args] contains the address of the context, the endpoint of the control
/// socket and the [SendPort] used for reporting to the [_FdPoller].
///
/// The helper waits for the control socket and all armed file descriptors in
/// one call to `zmq_poll`. A signaled file descriptor is reported by sending
/// its id and disarmed until a [_cmdRearm] command arrives. The helper runs
/// until it receives [_cmdStop] or the context is terminated.
Future<void> _fdPollerMain(List<Object> args) async {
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

  // All watched file descriptors, by id
  final fds = <int, int>{};

  // Ids of the file descriptors that are polled, i.e. that were not reported
  // since they were added or rearmed
  final armed = <int>{};

  // Poll items: the control socket at index 0, followed by the armed file
  // descriptors. Grows when needed.
  var items = _PollItems(16);
  var running = true;

  // Reports the signaled file descriptors of [ids], whose poll items start at
  // index 1, and disarms them
  void reportSignaled(List<int> ids) {
    for (var i = 0; i < ids.length; ++i) {
      if (!items.isSignaled(i + 1)) {
        continue;
      }
      armed.remove(ids[i]);
      sendPort.send(ids[i]);
    }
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

  // Tell the owner that commands are accepted now
  sendPort.send(null);

  // Time since the isolate last returned to its event loop
  final sinceYield = Stopwatch()..start();
  while (running) {
    // Rebuild the poll items, as the armed file descriptors change constantly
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
      // The context was terminated, so the control socket can not be used
      // anymore
      break;
    }

    if (count > 0) {
      // Report signaled file descriptors before processing commands, so that a
      // rearm command that is already queued can arm them again
      reportSignaled(ids);
      processCommands();
    }

    // zmq_poll blocks the whole isolate, which therefore has to return to its
    // event loop regularly. Doing so after a timeout or error, or after
    // [maxBlockTime] of constant activity, keeps the latency low.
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
///
/// On Windows the file descriptor is a 64 bit `SOCKET` instead of an `int`.
/// The array has to be released using [free].
class _PollItems {
  /// Maximum number of items
  final int capacity;

  /// Address of the first item, as expected by `zmq_poll`
  final Pointer<Void> pointer;

  /// Allocates an uninitialized array of [capacity] items

  _PollItems(this.capacity)
      : pointer = malloc
            .allocate<Uint8>(capacity *
                (Platform.isWindows
                    ? sizeOf<ZMQPollItemWindows>()
                    : sizeOf<ZMQPollItem>()))
            .cast();

  /// Polls the item at [index] for incoming messages.
  ///
  /// Either [socket] is a ZeroMQ socket, or it is [nullptr] and [fd] is a file
  /// descriptor.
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

  /// Whether `zmq_poll` reported any event for the item at [index]
  bool isSignaled(int index) =>
      (Platform.isWindows
          ? pointer.cast<ZMQPollItemWindows>()[index].revents
          : pointer.cast<ZMQPollItem>()[index].revents) !=
      0;

  /// Releases the native memory
  void free() => malloc.free(pointer);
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
