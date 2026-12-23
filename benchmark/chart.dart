// Draws the charts of the README from the results in benchmark/results:
//   dart run benchmark/chart.dart
//
// Each results file is the --json output of a benchmark run, see bench.dart.
// The charts are SVG files in doc/benchmark that follow the reader's light or
// dark theme.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// A line of the charts: [file] in benchmark/results, drawn as [style]
class Series {
  final String label;
  final String file;
  final String style;
  final bool dashed;

  const Series(this.label, this.file, this.style, {this.dashed = false});
}

/// Receiver ← peer. The library is told apart by color, the peer by dashes and
/// the old release is drawn as a gray reference line.
const series = [
  Series('dartzmq ← dartzmq', 'dartzmq.jsonl', 'dartzmq'),
  Series('dartzmq ← omq', 'dartzmq-omq-peer.jsonl', 'dartzmq', dashed: true),
  Series('omq ← omq', 'omq.jsonl', 'omq'),
  Series('omq ← dartzmq', 'omq-dartzmq-peer.jsonl', 'omq', dashed: true),
  Series('dartzmq 1.0.0 ← dartzmq', 'dartzmq-1.0.0.jsonl', 'old'),
];

const width = 960.0;
const panelGap = 48.0;
const titleHeight = 34.0;
const legendHeight = 44.0;
const plotHeight = 300.0;
const bottom = 46.0;
const right = 16.0;
const charWidth = 7.2; // of a 13px label, to make room for it

void main() {
  final results = {
    for (final s in series)
      s.label: [
        for (final line
            in File('benchmark/results/${s.file}').readAsLinesSync())
          if (line.trim().isNotEmpty) jsonDecode(line) as Map<String, dynamic>
      ]
  };
  Directory('doc/benchmark').createSync(recursive: true);
  File('doc/benchmark/throughput.svg').writeAsStringSync(_chart(
    results,
    test: 'throughput',
    field: 'msgs_per_s',
    title: 'PUSH/PULL throughput, messages per second (log scale)',
    axis: 'messages per second',
    log: true,
    format: _count,
  ));
  File('doc/benchmark/throughput-bytes.svg').writeAsStringSync(_chart(
    results,
    test: 'throughput',
    field: 'mb_per_s',
    title: 'PUSH/PULL throughput, bytes per second (log scale)',
    axis: 'bytes per second',
    log: true,
    format: _bytes,
  ));
  File('doc/benchmark/latency.svg').writeAsStringSync(_chart(
    results,
    test: 'latency',
    field: 'p50_us',
    title: 'REQ/REP round trip, median in µs',
    axis: 'median round trip in µs',
    log: false,
    format: (v) => '${v.round()}',
  ));
}

String _chart(
  Map<String, List<Map<String, dynamic>>> results, {
  required String test,
  required String field,
  required String title,
  required String axis,
  required bool log,
  required String Function(num) format,
}) {
  num value(Map<String, dynamic> r) => r[field] as num;
  final rows = {
    for (final entry in results.entries)
      entry.key: entry.value.where((r) => r['test'] == test).toList()
  };
  final all = rows.values.expand((r) => r).map(value).toList();
  final sizes = {for (final r in rows.values.expand((r) => r)) r['size'] as int}
      .toList()
    ..sort();

  // The y axis is shared by both panels, so that they can be compared
  final double low, high;
  final List<num> ticks;
  if (log) {
    low = pow(10, (log10(all.reduce(min)) * 4).floor() / 4).toDouble();
    high = pow(10, (log10(all.reduce(max)) * 4).ceil() / 4).toDouble();
    ticks = [
      for (var e = log10(low).floor(); e <= log10(high).ceil(); ++e)
        for (final m in [1, 2, 5])
          if (m * pow(10, e) >= low && m * pow(10, e) <= high) m * pow(10, e)
    ];
  } else {
    final step = _niceStep(all.reduce(max) / 5);
    low = 0;
    high = (all.reduce(max) / step).ceil() * step;
    ticks = [for (var t = 0.0; t <= high + step / 2; t += step) t];
  }
  // Room for the tick labels and the rotated title of the y axis
  final left =
      ticks.map((t) => format(t).length).reduce(max) * charWidth + 14 + 22;
  final panelWidth = (width - panelGap - right) / 2 - left;
  final top = legendHeight + 34;
  final height = top + plotHeight + bottom;

  double y(num v) => log
      ? top +
          plotHeight *
              (1 - (log10(v) - log10(low)) / (log10(high) - log10(low)))
      : top + plotHeight * (1 - (v - low) / (high - low));
  double x(int size, double x0) =>
      x0 +
      panelWidth *
          (log2(size) - log2(sizes.first)) /
          (log2(sizes.last) - log2(sizes.first));

  final out = StringBuffer()
    ..writeln('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 $width '
        '${(titleHeight + height).round()}" width="$width" '
        'height="${(titleHeight + height).round()}" '
        'font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, '
        'Arial, sans-serif" font-size="13">')
    ..writeln('<title>$title, sync and async, by message size</title>')
    ..writeln('<style>'
        '.t{fill:#1f2328}.m{fill:#59636e}.g{stroke:#d1d9e0}.a{stroke:#818b98}'
        '.l{fill:none}.dartzmq{stroke:#257de0}.omq{stroke:#f47230}.old{stroke:#8c959f}'
        '.p{stroke:#ffffff}.p.dartzmq{fill:#257de0}.p.omq{fill:#f47230}'
        '.p.old{fill:#8c959f}'
        '@media (prefers-color-scheme: dark){'
        '.t{fill:#f0f6fc}.m{fill:#9198a1}.g{stroke:#3d444d}.a{stroke:#656c76}'
        '.dartzmq{stroke:#338ced}.omq{stroke:#e76624}.old{stroke:#6e7681}'
        '.p{stroke:#0d1117}.p.dartzmq{fill:#338ced}.p.omq{fill:#e76624}'
        '.p.old{fill:#6e7681}}'
        '</style>')
    ..writeln('<text class="t" x="0" y="20" font-size="17" font-weight="600">'
        '$title</text>')
    // Everything else goes below the title
    ..writeln('<g transform="translate(0 $titleHeight)">');

  // Legend
  var lx = 0.0;
  for (final s in series) {
    out
      ..writeln('<line class="${s.style}" x1="$lx" x2="${lx + 28}" y1="16" '
          'y2="16" stroke-width="2.5"${_dash(s)}/>')
      ..writeln('<text class="t" x="${lx + 36}" y="20">${s.label}</text>');
    lx += 36 + s.label.length * charWidth + 28;
  }
  out.writeln('<text class="m" x="0" y="${legendHeight - 4}">Receiver ← peer: '
      'the receiver or REQ client is measured, the peer sends or echoes.'
      '</text>');

  const modes = ['sync', 'async'];
  for (var i = 0; i < modes.length; ++i) {
    final mode = modes[i];
    final x0 = left + i * (left + panelWidth + panelGap);
    out.writeln('<text class="t" x="${x0 - left}" y="${top - 14}" '
        'font-weight="600">${mode == 'sync' ? 'Sync' : 'Async'}: '
        '${mode == 'sync' ? 'ZSyncSocket.recv' : 'ZSocket.messages'}'
        '</text>');
    for (final t in ticks) {
      out
        ..writeln('<line class="g" x1="$x0" x2="${x0 + panelWidth}" '
            'y1="${_r(y(t))}" y2="${_r(y(t))}"/>')
        ..writeln('<text class="m" x="${x0 - 8}" y="${_r(y(t) + 4)}" '
            'text-anchor="end">${format(t)}</text>');
    }
    out.writeln('<line class="a" x1="$x0" x2="${x0 + panelWidth}" '
        'y1="${top + plotHeight}" y2="${top + plotHeight}"/>');
    // Every other size label, ending with the largest, so that they never run
    // into each other
    for (var j = 0; j < sizes.length; ++j) {
      final size = sizes[j];
      final sx = _r(x(size, x0));
      out
        ..writeln('<line class="g" x1="$sx" x2="$sx" y1="$top" '
            'y2="${top + plotHeight}"/>')
        ..writeln('<line class="a" x1="$sx" x2="$sx" '
            'y1="${top + plotHeight}" y2="${top + plotHeight + 5}"/>');
      if ((sizes.length - 1 - j).isEven) {
        out.writeln('<text class="m" x="$sx" y="${top + plotHeight + 20}" '
            'text-anchor="middle">${_size(size)}</text>');
      }
    }
    out
      ..writeln('<text class="m" x="${x0 + panelWidth / 2}" '
          'y="${top + plotHeight + 40}" text-anchor="middle">message size</text>')
      ..writeln('<text class="m" text-anchor="middle" transform="translate('
          '${_r(x0 - left + 12)} ${_r(top + plotHeight / 2)}) rotate(-90)">'
          '$axis</text>');

    // The old release first, so that it stays behind the others
    for (final s in [
      ...series.where((s) => s.style == 'old'),
      ...series.where((s) => s.style != 'old')
    ]) {
      final points = [
        for (final r in rows[s.label]!.where((r) => r['mode'] == mode))
          Point(x(r['size'] as int, x0), y(value(r)))
      ]..sort((a, b) => a.x.compareTo(b.x));
      final d = points.map((p) => '${_r(p.x)},${_r(p.y)}').join(' L');
      out.writeln('<path class="l ${s.style}" d="M$d" fill="none" '
          'stroke-width="2" stroke-linejoin="round"${_dash(s)}/>');
      for (final p in points) {
        out.writeln('<circle class="p ${s.style}" cx="${_r(p.x)}" '
            'cy="${_r(p.y)}" r="3.5" stroke-width="1.5"/>');
      }
    }
  }
  out.writeln('</g></svg>');
  return out.toString();
}

String _dash(Series s) => s.style == 'old'
    ? ' stroke-dasharray="2 4" stroke-linecap="round"'
    : s.dashed
        ? ' stroke-dasharray="7 4"'
        : '';

double log10(num v) => log(v) / ln10;
double log2(num v) => log(v) / ln2;

double _niceStep(double raw) {
  final magnitude = pow(10, log10(raw).floor()).toDouble();
  for (final m in [1, 2, 2.5, 5, 10]) {
    if (m * magnitude >= raw) return m * magnitude;
  }
  return 10 * magnitude;
}

String _r(double v) => v.toStringAsFixed(1);

String _size(int bytes) => bytes >= 1024 ? '${bytes ~/ 1024} KiB' : '$bytes B';

String _count(num v) {
  if (v >= 1e6) return '${_trim(v / 1e6)}M';
  if (v >= 1e3) return '${_trim(v / 1e3)}k';
  return _trim(v);
}

/// [megabytes] per second, the unit of the results
String _bytes(num megabytes) => megabytes >= 1000
    ? '${_trim(megabytes / 1000)} GB/s'
    : '${_trim(megabytes)} MB/s';

String _trim(num v) =>
    v == v.roundToDouble() ? v.round().toString() : v.toStringAsFixed(1);
