// Copyright (c) 2026 Steven Rosenthal smr@dt3.org
// See LICENSE file in root directory for license terms.

import 'dart:math' as math;

import 'package:cedar_flutter/draw_slew_target.dart';
import 'package:cedar_flutter/draw_util.dart';
import 'package:flutter/material.dart';

/// A re-align icon: the boresight bullseye with the goto target cross centered
/// in it.
class RealignIcon extends StatelessWidget {
  final double size;
  final Color color;

  const RealignIcon({super.key, required this.size, required this.color});

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.square(size),
      painter: _RealignPainter(color),
    );
  }
}

class _RealignPainter extends CustomPainter {
  final Color color;

  _RealignPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.width * 0.45;

    // Boresight bullseye, as drawn on the main display.
    drawBullseye(canvas, color, center, radius, /*rollAngleRad=*/ 0);

    // Goto target cross centered in it, with drawSlewTarget's proportions
    // (arms from 5 to 11 pixels out), kept inside the bullseye's own cross.
    final crossRadius = radius * 0.35;
    final thickness = math.max(1.0, size.width * 0.04);
    drawGapCross(canvas, color, center, crossRadius, crossRadius * 0.4,
        /*angleRad=*/ 0, thickness, thickness);
  }

  @override
  bool shouldRepaint(_RealignPainter old) => old.color != color;
}
