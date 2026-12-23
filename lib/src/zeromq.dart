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

  /// Do we need to shutdown?
  bool _shutdown = false;

  /// Used for shutting down asynchronously
  Completer? _stopCompleter;

  /// Keeps track of all sockets created by [createSocket].
  final List<ZBaseSocket> _createdSockets = [];

  /// Waits for messages of all [_listeners], only exists while there are any
  _Poller? _poller;

  /// [_Poller]s that have to stop before the context can be terminated
  final Set<Future<void>> _stoppingPollers = {};

  /// Keeps track of all sockets that are listened to, by [_Listener.id]
  final Map<int, _Listener> _listeners = {};

  /// Create a new global ZContext
  ///
  /// Messages of all socket types are received as soon as they arrive.
  ///
  /// Note only one context should exist throughout your application
  /// and it should be closed if the app is disposed
  ZContext() {
    _context = _bindings.zmq_ctx_new();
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
    _stopPoller();
    completer.complete(
        Future.wait(_stoppingPollers).then((_) => _shutdownInternal()));
    return completer.future;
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
  /// EINTR, EAGAIN and EFSM have to be handled rather than thrown.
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
          // REQ and REP sockets have to send before they can receive again
          if (errorCode == EFSM) {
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
  /// about messages that became available that way. Thread safe sockets do not
  /// need this, but it does not hurt either.
  void _scheduleReceive(_Listener listener) {
    if (listener.receiveScheduled) {
      return;
    }
    listener.receiveScheduled = true;
    scheduleMicrotask(() => _receive(listener));
  }

  /// Receive all messages available for [listener]
  void _receive(_Listener listener) {
    // Return to the event loop from time to time, so that a constant stream of
    // messages can not block the whole isolate
    const maxMessages = 1000;

    listener.receiveScheduled = false;
    var done = false;
    try {
      for (var i = 0; i < maxMessages && !done; ++i) {
        // Stop if the socket is not listened to anymore or has no message.
        // Checking ZMQ_EVENTS processes all pending commands, which resets the
        // file descriptor and might make more messages available. It is only
        // done once no message was received, as it is much slower than
        // receiving.
        done = !_listeners.containsKey(listener.id) ||
            (!_receiveMessage(listener.socket) &&
                !_isReadable(listener.socket._socket));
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
        _poller?.rearm(listener.id);
      }
    }
  }

  /// Receives the messages of the socket with the given [id], as reported by
  /// [_poller]
  void _handleSignaled(int id) {
    final listener = _listeners[id];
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

    final listener = _Listener(socket);
    final poller =
        _poller ??= _Poller(_context, _handleSignaled, _stopPollerIfUnused);
    _listeners[listener.id] = listener;
    socket._listener = listener;
    final fd = _getFd(socket._socket);
    if (fd != null) {
      poller.addFd(listener.id, fd);
    } else {
      // Thread safe (draft) sockets do not have a file descriptor
      poller.addSocket(listener.id, socket._socket);
    }
    // There might already be messages
    _scheduleReceive(listener);
  }

  void _stopListening(ZSocket socket) {
    final listener = socket._listener;
    if (listener == null) {
      return;
    }
    socket._listener = null;
    _listeners.remove(listener.id);
    _poller?.remove(listener.id);
    _stopPollerIfUnused();
  }

  /// Stops [_poller] if there are no listeners left.
  ///
  /// It is kept while its isolate is still starting, so that it can be reused
  /// and there is never more than one of them starting at the same time.
  void _stopPollerIfUnused() {
    if (_listeners.isEmpty && (_poller?.isRunning ?? false)) {
      _stopPoller();
    }
  }

  void _stopPoller() {
    final poller = _poller;
    if (poller == null) {
      return;
    }
    _poller = null;
    final stopped = poller.stop();
    _stoppingPollers.add(stopped);
    stopped.whenComplete(() => _stoppingPollers.remove(stopped));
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

    _bindings.zmq_ctx_term(_context);
  }
}

/// A socket that is listened to by using [ZContext._poller]
class _Listener {
  // 0 is not a valid id of [_Poller]
  static int _nextId = 1;

  final int id = _nextId++;
  final ZSocket socket;

  /// Is [ZContext._receive] already scheduled?
  bool receiveScheduled = false;

  /// Was the socket reported by [ZContext._poller] and has to be rearmed?
  bool signaled = false;

  _Listener(this.socket);
}
