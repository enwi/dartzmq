library dartzmq;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:developer';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'bindings.dart';

part 'constants.dart';
part 'container.dart';
part 'exception.dart';
part 'monitor.dart';
part 'poller.dart';
part 'socket.dart';

// Native bindings
final ZMQBindings _bindings = ZMQBindings();

/// High-level wrapper around the ØMQ C++ api.
class ZContext {
  /// Native context
  late final ZMQContext _context;

  /// Native poller used for sockets without a file descriptor
  late final ZMQPoller _poller;

  /// Do we need to shutdown?
  bool _shutdown = false;

  /// Used for shutting down asynchronously
  Completer? _stopCompleter;

  /// Polling interval for [_poll] function in [_timer] period
  late final Duration _pollingInterval;

  /// Timer used for running [_poll] function
  Timer? _timer;

  /// Keeps track of all sockets created by [createSocket].
  final List<ZBaseSocket> _createdSockets = [];

  /// Waits for messages of all [_fdListeners], only exists while there are any
  _FdPoller? _fdPoller;

  /// [_FdPoller]s that have to stop before the context can be terminated
  final Set<Future<void>> _stoppingFdPollers = {};

  /// Keeps track of all sockets that are listened to by their file descriptor.
  final Map<int, _FdListener> _fdListeners = {};

  /// Keeps track of all sockets that are listened to by periodic polling.
  /// Maps raw zeromq sockets [ZMQSocket] to our wrapper class [ZSocket].
  final Map<ZMQSocket, ZSocket> _polledSockets = {};

  /// Create a new global ZContext
  ///
  /// Messages are received as soon as they arrive. The only exception are the
  /// draft socket types [SocketType.server], [SocketType.client],
  /// [SocketType.radio], [SocketType.dish], [SocketType.channel],
  /// [SocketType.peer], [SocketType.scatter] and [SocketType.gather], which
  /// have to be polled periodically.
  /// [pollingInterval] is the interval used for polling these sockets.
  ///
  /// Note only one context should exist throughout your application
  /// and it should be closed if the app is disposed
  ZContext({Duration pollingInterval = const Duration(seconds: 1)}) {
    _context = _bindings.zmq_ctx_new();
    _poller = _bindings.zmq_poller_new();
    _pollingInterval = pollingInterval;
  }

  /// Shutdown zeromq and close all sockets asynchronously.
  /// The returned [Future] will complete once everything has been stopped
  Future stop() {
    final running = _stopCompleter;
    if (running != null) {
      return running.future;
    }
    final completer = _stopCompleter = Completer();
    _shutdown = true;
    _timer?.cancel();
    _timer = null;
    _stopFdPoller();
    completer.complete(
        Future.wait(_stoppingFdPollers).then((_) => _shutdownInternal()));
    return completer.future;
  }

  /// Starts the periodic polling task if it was not started already
  void _startPolling() {
    _timer ??= Timer.periodic(_pollingInterval, (timer) => _poll());
  }

  /// Polling task receiving and handling messages of [_polledSockets]
  void _poll() {
    final socketCount = _polledSockets.length;
    final pollerEvents =
        malloc.allocate<ZMQPollerEvent>(sizeOf<ZMQPollerEvent>() * socketCount);
    try {
      final availableEventCount =
          _bindings.zmq_poller_wait_all(_poller, pollerEvents, socketCount, 0);
      for (var eventIdx = 0; eventIdx < availableEventCount; ++eventIdx) {
        final socket = _polledSockets[pollerEvents[eventIdx].socket]!;
        while (_isReadable(socket._socket) && _receiveMessage(socket)) {}
      }
    } finally {
      malloc.free(pollerEvents);
    }
  }

  /// Receive a single, possibly multi-part, message without blocking and add it
  /// to the stream of [socket].
  ///
  /// Returns false if there was no message. This is not an error, as the
  /// socket is checked whenever a message might be available. Throws a
  /// [ZeroMQException] for any other error, e.g. ETERM once the context is
  /// terminated.
  ///
  /// The return code is checked here instead of by [_checkReturnCode], as
  /// EINTR and EAGAIN have to be handled rather than thrown.
  bool _receiveMessage(ZSocket socket) {
    final frame = ZMQBindings.allocateMessage();
    _bindings.zmq_msg_init(frame); // always returns 0
    try {
      final zMessage = ZMessage();
      while (true) {
        final rc = _bindings.zmq_msg_recv(frame, socket._socket, ZMQ_DONTWAIT);
        if (rc < 0) {
          final errorCode = _bindings.zmq_errno();
          // A signal interrupted the call before a frame was received, so
          // nothing is lost by simply trying again
          if (errorCode == constants.EINTR) {
            continue;
          }
          // No message available, which ZMQ_DONTWAIT reports as EAGAIN.
          // ZeroMQ delivers all frames of a multi-part message at once, so
          // this only happens for the first frame and never drops a partially
          // received message.
          if (errorCode == constants.EAGAIN) {
            return false;
          }
          throw ZeroMQException(errorCode);
        }

        final data = _bindings.zmq_msg_data(frame).cast<Uint8>();
        final copyOfData = Uint8List.fromList(data.asTypedList(rc));
        final hasMore = _bindings.zmq_msg_more(frame) != 0;
        zMessage.add(ZFrame(copyOfData, hasMore: hasMore));
        if (!hasMore) {
          socket._controller.add(zMessage);
          return true;
        }
      }
    } finally {
      _bindings.zmq_msg_close(frame);
      malloc.free(frame);
    }
  }

  /// Schedules receiving of all messages available for [listener].
  ///
  /// Has to be called every time pending commands of the socket might have been
  /// processed. Doing so resets the file descriptor, which thus won't notify us
  /// about messages that became available that way.
  void _scheduleReceive(_FdListener listener) {
    if (listener.receiveScheduled) {
      return;
    }
    listener.receiveScheduled = true;
    scheduleMicrotask(() => _receive(listener));
  }

  /// Receive all messages available for [listener]
  void _receive(_FdListener listener) {
    // Return to the event loop from time to time, so that a constant stream of
    // messages can not block the whole isolate
    const maxMessages = 1000;

    listener.receiveScheduled = false;
    var done = false;
    try {
      for (var i = 0; i < maxMessages && !done; ++i) {
        // Stop if the socket is not listened to anymore or has no message
        done = !_fdListeners.containsKey(listener.id) ||
            !_isReadable(listener.socket._socket) ||
            !_receiveMessage(listener.socket);
      }
    } catch (_) {
      done = true;
      rethrow;
    } finally {
      if (!done) {
        listener.receiveScheduled = true;
        Timer.run(() => _receive(listener));
      } else if (listener.signaled) {
        listener.signaled = false;
        _fdPoller?.rearm(listener.id);
      }
    }
  }

  void _handleSignaled(int id) {
    final listener = _fdListeners[id];
    if (listener == null) {
      return;
    }
    listener.signaled = true;
    if (!listener.receiveScheduled) {
      _receive(listener);
    }
  }

  /// Check whether a specified [capability] is available in the library.
  /// This allows bindings and applications to probe a library directly,
  /// for transport and security options.
  ///
  /// Capabilities shall be lowercase strings. The following capabilities are defined:
  /// * `ipc` - the library supports the ipc:// protocol
  /// * `pgm` - the library supports the pgm:// protocol
  /// * `tipc` - the library supports the tipc:// protocol
  /// * `norm` - the library supports the norm:// protocol
  /// * `curve` - the library supports the CURVE security mechanism
  /// * `gssapi` - the library supports the GSSAPI security mechanism
  /// * `draft` - the library is built with the draft api
  ///
  /// You can also use one of the direct functions [hasIPC], [hasPGM],
  /// [hasTIPC], [hasNORM], [hasCURVE], [hasGSSAPI] and [hasDRAFT] instead.
  ///
  /// Returns true if supported, false if not
  bool hasCapability(final String capability) {
    final ptr = capability.toNativeUtf8();
    final result = _bindings.zmq_has(ptr);
    malloc.free(ptr);
    return result == 1;
  }

  /// Check if the library supports the ipc:// protocol
  ///
  /// Returns true if supported, false if not
  bool hasIPC() {
    return hasCapability('ipc');
  }

  /// Check if the library supports the pgm:// protocol
  ///
  /// Returns true if supported, false if not
  bool hasPGM() {
    return hasCapability('pgm');
  }

  /// Check if the library supports the tipc:// protocol
  ///
  /// Returns true if supported, false if not
  bool hasTIPC() {
    return hasCapability('tipc');
  }

  /// Check if the library supports the norm:// protocol
  ///
  /// Returns true if supported, false if not
  bool hasNORM() {
    return hasCapability('norm');
  }

  /// Check if the library supports the CURVE security mechanism
  ///
  /// Returns true if supported, false if not
  bool hasCURVE() {
    return hasCapability('curve');
  }

  /// Check if the library supports the GSSAPI security mechanism
  ///
  /// Returns true if supported, false if not
  bool hasGSSAPI() {
    return hasCapability('gssapi');
  }

  /// Check if the library is built with the draft api
  ///
  /// Returns true if supported, false if not
  bool hasDRAFT() {
    return hasCapability('draft');
  }

  /// Create a new asynchronous socket of the given [mode]
  ZSocket createSocket(final SocketType mode) {
    final socket = _bindings.zmq_socket(_context, mode.value);
    final apiSocket = ZSocket(socket, this);
    _createdSockets.add(apiSocket);
    return apiSocket;
  }

  /// Create a new synchronous socket of the given [mode]
  ZSyncSocket createSyncSocket(final SocketType mode) {
    final socket = _bindings.zmq_socket(_context, mode.value);
    final apiSocket = ZSyncSocket(socket, this);
    _createdSockets.add(apiSocket);
    return apiSocket;
  }

  /// Create a new monitored socket of the given [mode] and optional [event]s
  /// to monitor
  MonitoredZSocket createMonitoredSocket(final SocketType mode,
      {final int event = ZMQ_EVENT_ALL}) {
    final socket = _bindings.zmq_socket(_context, mode.value);
    final apiSocket = MonitoredZSocket(socket, this, event);
    _createdSockets.add(apiSocket);
    return apiSocket;
  }

  void _listen(ZSocket socket) {
    if (_shutdown || socket._closed) {
      return;
    }

    final fd = _getFd(socket._socket);
    if (fd == null) {
      final rc = _bindings.zmq_poller_add(
          _poller, socket._socket, nullptr, ZMQ_POLLIN);
      _checkReturnCode(rc);
      _polledSockets[socket._socket] = socket;
      _startPolling();
      return;
    }

    final listener = _FdListener(socket);
    final fdPoller = _fdPoller ??=
        _FdPoller(_context, _handleSignaled, _stopFdPollerIfUnused);
    _fdListeners[listener.id] = listener;
    socket._listener = listener;
    fdPoller.add(listener.id, fd);
    // There might already be messages
    _scheduleReceive(listener);
  }

  void _stopListening(ZSocket socket) {
    final listener = socket._listener;
    if (listener != null) {
      socket._listener = null;
      _fdListeners.remove(listener.id);
      _fdPoller?.remove(listener.id);
      _stopFdPollerIfUnused();
      return;
    }

    if (_polledSockets.remove(socket._socket) == null) {
      return;
    }
    _bindings.zmq_poller_remove(_poller, socket._socket);
    if (_polledSockets.isEmpty) {
      _timer?.cancel();
      _timer = null;
    }
  }

  /// Stops [_fdPoller] if there are no listeners left.
  ///
  /// It is kept while its isolate is still starting, so that it can be reused
  /// and there is never more than one of them starting at the same time.
  void _stopFdPollerIfUnused() {
    if (_fdListeners.isEmpty && (_fdPoller?.isRunning ?? false)) {
      _stopFdPoller();
    }
  }

  void _stopFdPoller() {
    final fdPoller = _fdPoller;
    if (fdPoller == null) {
      return;
    }
    _fdPoller = null;
    final stopped = fdPoller.stop();
    _stoppingFdPollers.add(stopped);
    stopped.whenComplete(() => _stoppingFdPollers.remove(stopped));
  }

  void _handleSocketClosed(ZBaseSocket socket) {
    if (!_shutdown) {
      _createdSockets.remove(socket);
    }
    if (socket is ZSocket) {
      _stopListening(socket);
    }
  }

  void _shutdownInternal() {
    for (final socket in _createdSockets) {
      socket.close();
    }
    _createdSockets.clear();

    // The poller has to be destroyed before terminating the context
    final pollerPointer = malloc<ZMQPoller>()..value = _poller;
    _bindings.zmq_poller_destroy(pollerPointer);
    malloc.free(pollerPointer);

    _bindings.zmq_ctx_term(_context);
  }
}

/// A socket that is listened to by using its file descriptor
class _FdListener {
  static int _nextId = 0;

  final int id = _nextId++;
  final ZSocket socket;

  /// Is [ZContext._receive] already scheduled?
  bool receiveScheduled = false;

  /// Was the file descriptor signaled and has to be rearmed?
  bool signaled = false;

  _FdListener(this.socket);
}
