import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'store.dart';

enum InkTool { scroll, pen, highlighter, eraser }

class InkStroke {
  InkStroke(this.color, this.width, this.highlighter, [List<Offset>? pts])
      : points = pts ?? <Offset>[];

  final int color; // 0xAARRGGBB
  final double width; // fraction of page width
  final bool highlighter;
  final List<Offset> points; // normalised 0..1 inside the page

  Map<String, dynamic> toJson() => {
        'c': color,
        'w': width,
        'h': highlighter,
        'p': [
          for (final o in points) ...[o.dx, o.dy]
        ],
      };

  factory InkStroke.fromJson(Map<String, dynamic> j) {
    final raw = (j['p'] as List).cast<num>();
    final pts = <Offset>[];
    for (int i = 0; i + 1 < raw.length; i += 2) {
      pts.add(Offset(raw[i].toDouble(), raw[i + 1].toDouble()));
    }
    return InkStroke(
      (j['c'] as num).toInt(),
      (j['w'] as num).toDouble(),
      j['h'] as bool,
      pts,
    );
  }
}

class _InkAction {
  _InkAction(this.added, this.page, this.strokes);
  final bool added; // true = strokes were added, false = strokes were removed
  final int page;
  final List<InkStroke> strokes;
}

class InkModel extends ChangeNotifier {
  final Map<int, List<InkStroke>> _strokes = {};
  final List<_InkAction> _history = [];
  final ValueNotifier<bool> drawing = ValueNotifier<bool>(false);

  InkTool _tool = InkTool.scroll;
  InkTool _activeTool = InkTool.scroll;
  int penColor = 0xFF000000;
  int highlighterColor = 0xFFFBC02D;
  double penWidth = 3;
  double highlighterWidth = 18;
  double eraserRadius = 16;
  bool invertInk = false;
  bool stylusOnly = false;
  bool scribbleErase = true;

  File? _file;
  Timer? _timer;
  int? _activePointer;
  int _page = 0;
  Size? _size;
  InkStroke? _current;
  List<InkStroke> _erased = [];

  InkTool get tool => _tool;
  bool get isDrawing => _tool != InkTool.scroll;
  bool get canUndo => _history.isNotEmpty;

  int get color => _tool == InkTool.highlighter ? highlighterColor : penColor;
  set color(int v) {
    if (_tool == InkTool.highlighter) {
      highlighterColor = v;
    } else {
      penColor = v;
    }
    notifyListeners();
  }

  double get width {
    switch (_tool) {
      case InkTool.highlighter:
        return highlighterWidth;
      case InkTool.eraser:
        return eraserRadius;
      default:
        return penWidth;
    }
  }

  set width(double v) {
    switch (_tool) {
      case InkTool.highlighter:
        highlighterWidth = v;
        break;
      case InkTool.eraser:
        eraserRadius = v;
        break;
      default:
        penWidth = v;
    }
    notifyListeners();
  }

  List<InkStroke> strokesOf(int page) => _strokes[page] ?? const [];

  Set<int> get pagesWithInk => {
        for (final e in _strokes.entries)
          if (e.value.isNotEmpty) e.key
      };

  void setTool(InkTool t) {
    _tool = t;
    drawing.value = t != InkTool.scroll;
    notifyListeners();
  }

  void setInvert(bool v) {
    invertInk = v;
    notifyListeners();
  }

  void setStylusOnly(bool v) {
    stylusOnly = v;
    notifyListeners();
  }

  void setScribbleErase(bool v) {
    scribbleErase = v;
    notifyListeners();
  }

  // ----- load / save -----

  Future<void> attach(String pdfPath) async {
    _strokes.clear();
    _history.clear();
    final key = await Store.keyFor(pdfPath);
    final dir = await Store.docs();
    final f = File('${dir.path}/ink_$key.json');
    _file = f;
    if (await f.exists()) {
      try {
        final data = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        final pages = data['pages'] as Map<String, dynamic>;
        for (final e in pages.entries) {
          _strokes[int.parse(e.key)] = [
            for (final s in (e.value as List))
              InkStroke.fromJson(s as Map<String, dynamic>)
          ];
        }
      } catch (_) {}
    }
    notifyListeners();
  }

  Map<String, dynamic> _data() => {
        'pages': {
          for (final e in _strokes.entries)
            if (e.value.isNotEmpty)
              '${e.key}': [for (final s in e.value) s.toJson()]
        }
      };

  void _scheduleSave() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 400), flush);
  }

  /// Writes the notes to disk right now.
  void flush() {
    _timer?.cancel();
    _timer = null;
    final f = _file;
    if (f == null) return;
    try {
      f.writeAsStringSync(jsonEncode(_data()));
    } catch (_) {}
  }

  /// Copies the notes of one PDF to another PDF whose chosen pages were
  /// widened by [factor] (new width = old width * factor).
  static Future<void> migrate({
    required String fromPdf,
    required String toPdf,
    required Set<int> widenedPages,
    required double factor,
  }) async {
    try {
      final fk = await Store.keyFor(fromPdf);
      final tk = await Store.keyFor(toPdf);
      final src = await Store.readJson('ink_$fk.json');
      final pages = src['pages'] as Map<String, dynamic>?;
      if (pages == null) return;
      final out = <String, dynamic>{};
      for (final e in pages.entries) {
        final n = int.parse(e.key);
        if (!widenedPages.contains(n)) {
          out[e.key] = e.value;
          continue;
        }
        out[e.key] = [
          for (final s in (e.value as List))
            () {
              final m = Map<String, dynamic>.from(s as Map);
              final raw = (m['p'] as List).cast<num>();
              m['p'] = [
                for (int i = 0; i < raw.length; i++)
                  i.isEven ? raw[i].toDouble() / factor : raw[i].toDouble()
              ];
              m['w'] = (m['w'] as num).toDouble() / factor;
              return m;
            }()
        ];
      }
      await Store.writeJson('ink_$tk.json', {'pages': out});
    } catch (_) {}
  }

  // ----- pointer handling -----

  void down(int id, int page, Offset pos, Size size) {
    if (_activePointer != null || _tool == InkTool.scroll) return;
    _activePointer = id;
    _activeTool = _tool;
    _page = page;
    _size = size;
    if (_tool == InkTool.eraser) {
      _erased = [];
      _eraseAt(page, pos, size);
    } else {
      final hl = _tool == InkTool.highlighter;
      final px = hl ? highlighterWidth : penWidth;
      final s = InkStroke(
        hl ? highlighterColor : penColor,
        px / size.width,
        hl,
        [Offset(pos.dx / size.width, pos.dy / size.height)],
      );
      _current = s;
      (_strokes[page] ??= []).add(s);
    }
    notifyListeners();
  }

  void move(int id, Offset pos, Size size) {
    if (id != _activePointer) return;
    if (_activeTool == InkTool.eraser) {
      _eraseAt(_page, pos, size);
    } else {
      final c = _current;
      if (c == null) return;
      final p = Offset(pos.dx / size.width, pos.dy / size.height);
      if ((p - c.points.last).distance * size.width < 0.8) return;
      c.points.add(p);
    }
    notifyListeners();
  }

  void up(int id) {
    if (id != _activePointer) return;
    _activePointer = null;
    if (_activeTool == InkTool.eraser) {
      if (_erased.isNotEmpty) {
        _history.add(_InkAction(false, _page, _erased));
        _scheduleSave();
      }
      _erased = [];
    } else if (_current != null) {
      final s = _current!;
      _current = null;
      if (scribbleErase && _activeTool == InkTool.pen && _scribbleErase(s)) {
        // the scribble removed older strokes and vanished itself
      } else {
        _history.add(_InkAction(true, _page, [s]));
      }
      _scheduleSave();
    }
    notifyListeners();
  }

  void undo() {
    if (_history.isEmpty || _activePointer != null) return;
    final a = _history.removeLast();
    final list = (_strokes[a.page] ??= []);
    if (a.added) {
      for (final s in a.strokes) {
        list.remove(s);
      }
    } else {
      list.addAll(a.strokes);
    }
    _scheduleSave();
    notifyListeners();
  }

  // ----- scribble to erase -----

  /// If [s] looks like a back-and-forth scribble that covers older strokes,
  /// removes those strokes and the scribble itself and returns true.
  bool _scribbleErase(InkStroke s) {
    final size = _size;
    if (size == null) return false;
    final pts = [
      for (final p in s.points) Offset(p.dx * size.width, p.dy * size.height)
    ];
    if (pts.length < 12) return false;

    final simp = <Offset>[pts.first];
    for (final p in pts) {
      if ((p - simp.last).distance >= 8) simp.add(p);
    }
    if (simp.length < 8) return false;

    double len = 0;
    double minX = simp.first.dx, maxX = simp.first.dx;
    double minY = simp.first.dy, maxY = simp.first.dy;
    for (int i = 0; i < simp.length; i++) {
      if (i > 0) len += (simp[i] - simp[i - 1]).distance;
      minX = math.min(minX, simp[i].dx);
      maxX = math.max(maxX, simp[i].dx);
      minY = math.min(minY, simp[i].dy);
      maxY = math.max(maxY, simp[i].dy);
    }
    final diag =
        math.sqrt((maxX - minX) * (maxX - minX) + (maxY - minY) * (maxY - minY));
    if (diag < 20 || len < 3.5 * diag) return false;

    int reversals = 0;
    for (int i = 2; i < simp.length; i++) {
      final a = simp[i - 1] - simp[i - 2];
      final b = simp[i] - simp[i - 1];
      final cos = (a.dx * b.dx + a.dy * b.dy) / (a.distance * b.distance);
      if (cos < -0.3) {
        reversals++;
        i++;
      }
    }
    if (reversals < 4) return false;

    final list = _strokes[_page];
    if (list == null) return false;
    final hit = <InkStroke>[];
    for (final t in list) {
      if (identical(t, s)) continue;
      final tp = [
        for (final p in t.points) Offset(p.dx * size.width, p.dy * size.height)
      ];
      if (tp.isEmpty) continue;
      final r = 14 + t.width * size.width / 2;
      int near = 0;
      for (final p in tp) {
        for (int i = 1; i < simp.length; i++) {
          if (_segDist(p, simp[i - 1], simp[i]) <= r) {
            near++;
            break;
          }
        }
      }
      if (near / tp.length >= 0.4) hit.add(t);
    }
    if (hit.isEmpty) return false;

    list.remove(s);
    for (final t in hit) {
      list.remove(t);
    }
    _history.add(_InkAction(false, _page, hit));
    return true;
  }

  // ----- erasing -----

  void _eraseAt(int page, Offset pos, Size size) {
    final list = _strokes[page];
    if (list == null) return;
    list.removeWhere((s) {
      final r = eraserRadius + s.width * size.width / 2;
      final hit = _hits(s, pos, size, r);
      if (hit) _erased.add(s);
      return hit;
    });
  }

  bool _hits(InkStroke s, Offset pos, Size size, double r) {
    Offset px(Offset n) => Offset(n.dx * size.width, n.dy * size.height);
    final pts = s.points;
    if (pts.length == 1) return (px(pts[0]) - pos).distance <= r;
    for (int i = 1; i < pts.length; i++) {
      if (_segDist(pos, px(pts[i - 1]), px(pts[i])) <= r) return true;
    }
    return false;
  }

  double _segDist(Offset p, Offset a, Offset b) {
    final ab = b - a;
    final l2 = ab.dx * ab.dx + ab.dy * ab.dy;
    if (l2 == 0) return (p - a).distance;
    final ap = p - a;
    final t = ((ap.dx * ab.dx + ap.dy * ab.dy) / l2).clamp(0.0, 1.0).toDouble();
    final proj = Offset(a.dx + ab.dx * t, a.dy + ab.dy * t);
    return (p - proj).distance;
  }

  @override
  void dispose() {
    flush();
    drawing.dispose();
    super.dispose();
  }
}

class InkPainter extends CustomPainter {
  InkPainter(this.strokes, this.invert);
  final List<InkStroke> strokes;
  final bool invert;

  @override
  void paint(Canvas canvas, Size size) {
    for (final s in strokes) {
      int c = s.color;
      if (invert) c = (c & 0xFF000000) | (~c & 0x00FFFFFF);
      if (s.highlighter) c = (0x59 << 24) | (c & 0x00FFFFFF);
      final w = math.max(s.width * size.width, 0.5);
      final paint = Paint()
        ..color = Color(c)
        ..style = PaintingStyle.stroke
        ..strokeWidth = w
        ..strokeCap = s.highlighter ? StrokeCap.butt : StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true;
      final pts = [
        for (final p in s.points) Offset(p.dx * size.width, p.dy * size.height)
      ];
      if (pts.isEmpty) continue;
      if (pts.length == 1) {
        paint.style = PaintingStyle.fill;
        canvas.drawCircle(pts[0], w / 2, paint);
        continue;
      }
      final path = Path()..moveTo(pts[0].dx, pts[0].dy);
      for (int i = 1; i < pts.length - 1; i++) {
        final mx = (pts[i].dx + pts[i + 1].dx) / 2;
        final my = (pts[i].dy + pts[i + 1].dy) / 2;
        path.quadraticBezierTo(pts[i].dx, pts[i].dy, mx, my);
      }
      path.lineTo(pts.last.dx, pts.last.dy);
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant InkPainter oldDelegate) => true;
}

/// Sits on top of one PDF page: draws saved strokes and catches pen input.
class PageInk extends StatelessWidget {
  const PageInk({super.key, required this.model, required this.page});
  final InkModel model;
  final int page;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: model,
      builder: (context, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final size = constraints.biggest;
            final canvas = CustomPaint(
              size: size,
              painter: InkPainter(
                List<InkStroke>.of(model.strokesOf(page)),
                model.invertInk,
              ),
            );
            if (!model.isDrawing) return IgnorePointer(child: canvas);
            return Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) {
                if (model.stylusOnly && e.kind == PointerDeviceKind.touch) {
                  return;
                }
                model.down(e.pointer, page, e.localPosition, size);
              },
              onPointerMove: (e) => model.move(e.pointer, e.localPosition, size),
              onPointerUp: (e) => model.up(e.pointer),
              onPointerCancel: (e) => model.up(e.pointer),
              child: canvas,
            );
          },
        );
      },
    );
  }
}
