// Renders the app icon:
//   flutter test test/icon_test.dart --run-skipped
//   dart run flutter_launcher_icons
@Tags(['shots'])
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

/// "J." in Juno's sage on its green-black ground, a sister of Tether's "T.".
/// (The Rā' emblem it wore before is Cockpit's icon too, and on a phone the
/// two could not be told apart.)
class _Icon extends StatelessWidget {
  const _Icon();

  static const _sage = Color(0xFFB7D3A8);

  @override
  Widget build(BuildContext context) => Container(
    width: 1024,
    height: 1024,
    decoration: const BoxDecoration(
      gradient: RadialGradient(
        center: Alignment(-0.6, -0.8),
        radius: 1.5,
        colors: [Color(0xFF18221C), Color(0xFF0B0D0C)],
      ),
    ),
    child: const CustomPaint(painter: _J()),
  );
}

class _J extends CustomPainter {
  const _J();

  @override
  void paint(Canvas canvas, Size size) {
    // the stem, and the hook that turns up from its foot, as one stroke
    final stroke = Paint()
      ..color = _Icon._sage
      ..style = PaintingStyle.stroke
      ..strokeWidth = 98;
    canvas
      ..drawPath(
        Path()
          ..moveTo(566, 270)
          ..lineTo(566, 556)
          ..arcToPoint(const Offset(306, 556), radius: const Radius.circular(130)),
        stroke,
      )
      ..drawCircle(const Offset(722, 696), 41, Paint()..color = _Icon._sage);
  }

  @override
  bool shouldRepaint(_J old) => false;
}

void main() {
  testWidgets('app icon', (tester) async {
    tester.view.physicalSize = const Size(1024, 1024);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final key = GlobalKey();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: RepaintBoundary(key: key, child: const _Icon()),
      ),
    );
    await tester.runAsync(() async {
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage();
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      Directory('assets/icon').createSync(recursive: true);
      File('assets/icon/icon.png').writeAsBytesSync(png!.buffer.asUint8List());
    });
  });
}
