// Copyright (c) 2026 Steven Rosenthal smr@dt3.org
// See LICENSE file in root directory for license terms.

import 'dart:math' as math;

import 'package:cedar_flutter/cedar.pb.dart';
import 'package:cedar_flutter/settings.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

// Base size (before textScale) of the info panel boxes (coord info, object
// label, slew guidance). Used to compute panelScaleFactor in
// _getLayoutCalculations.
const double kInfoTextSize = 75.0;

/// Widget that builds the controls interface for the Cedar Aim app. The
/// controls are grouped together in a "pane" that is below the main image or
/// to its left or right in landscape mode.
class ControlsWidget extends StatelessWidget {
  // Layout state.
  final Map<String, double> layoutCalculations;

  // App state.
  final bool focusAid;
  final bool daylightMode;
  final bool canAlign;
  final bool alignTargetTapped;
  final bool setupMode;
  final dynamic slewRequest;
  final dynamic boresightImageBytes;
  final Preferences? preferences;
  final OperationSettings operationSettings;
  final bool showCatalogBrowser;
  final bool skipFocus;
  final bool skipAlignment;
  final bool skipFocusActive;

  // Callbacks.
  final Function(bool) onSetDaylightMode;
  final Function(bool) onSkipFocusUpdate;
  final Function(bool) onSkipAlignmentUpdate;

  // Button factories.
  final Widget Function({double? fontSize}) focusDoneButton;
  final Widget Function({double? fontSize}) setupAlignSkipOrDoneButton;
  final Widget Function({double? fontSize}) slewReAlignButton;
  final Widget Function({double? fontSize}) setupReAlignButton;
  final Widget Function(double size) catalogButton;
  final Widget Function({double? fontSize}) endGotoButton;
  final Widget Function(double size, double scaleFactor) perfGauge;

  // Helper functions.
  final Widget Function(String) scaledText;
  final Widget Function(bool portrait, List<Widget> children) rowOrColumn;

  const ControlsWidget({
    super.key,
    required this.layoutCalculations,
    required this.focusAid,
    required this.daylightMode,
    required this.canAlign,
    required this.alignTargetTapped,
    required this.setupMode,
    required this.slewRequest,
    required this.boresightImageBytes,
    required this.preferences,
    required this.operationSettings,
    required this.showCatalogBrowser,
    required this.skipFocus,
    required this.skipAlignment,
    required this.skipFocusActive,
    required this.onSetDaylightMode,
    required this.onSkipFocusUpdate,
    required this.onSkipAlignmentUpdate,
    required this.focusDoneButton,
    required this.setupAlignSkipOrDoneButton,
    required this.slewReAlignButton,
    required this.setupReAlignButton,
    required this.catalogButton,
    required this.endGotoButton,
    required this.perfGauge,
    required this.scaledText,
    required this.rowOrColumn,
  });

  @override
  Widget build(BuildContext context) {
    var settingsModel = Provider.of<SettingsModel>(context, listen: false);
    final portrait = MediaQuery.of(context).orientation == Orientation.portrait;
    final color = Theme.of(context).colorScheme.primary;

    final textScale = textScaleFactor(context);

    final panelScaleFactor = layoutCalculations['panelScaleFactor']!;

    // Calculate responsive sizes based on panel scale and text scale.
    final textBoxWidth = kInfoTextSize * panelScaleFactor * textScale;
    final textBoxHeight = kInfoTextSize * panelScaleFactor * textScale;
    final buttonWidth = 55 * panelScaleFactor * textScale;
    final buttonHeight = 20 * panelScaleFactor * textScale;
    // Two-line, more square-ish buttons for End goto / Re-align.
    final gotoButtonWidth = 40 * panelScaleFactor * textScale;
    final gotoButtonHeight = 32 * panelScaleFactor * textScale;
    final buttonFont = 11.0 * panelScaleFactor;
    final catalogButtonSize = 40.0 * panelScaleFactor * textScale;

    final rightHanded = settingsModel.preferencesProto.rightHanded;

    // Builds the instruction text widget for focus/align setup modes.
    Widget instructionText() => RotatedBox(
          quarterTurns: portrait ? 3 : 0,
          child: focusAid
              ? SizedBox(
                  width: textBoxWidth,
                  height: textBoxHeight,
                  child: Align(
                      alignment: Alignment.center,
                      child: Text(
                        skipFocusActive
                            ? "Retrying..."
                            : (daylightMode
                                ? "Tap to select focus area"
                                : "Adjust focus"),
                        maxLines: 8,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            color: color, fontSize: 11 * panelScaleFactor),
                        textScaler: textScaler(context),
                      )))
              : daylightMode
                  ? SizedBox(
                      width: textBoxWidth,
                      height: textBoxHeight,
                      child: Align(
                          alignment: Alignment.center,
                          child: Text(
                            "2. Tap image where scope is pointed",
                            maxLines: 8,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: color, fontSize: 12 * panelScaleFactor),
                            textScaler: textScaler(context),
                          )))
                  : rowOrColumn(portrait, [
                      SizedBox(
                          width: textBoxWidth,
                          height: textBoxHeight,
                          child: Align(
                              alignment: Alignment.center,
                              child: alignTargetTapped
                                  // Target chosen; show the Re-align control in
                                  // place of the instruction.
                                  ? setupReAlignButton(fontSize: buttonFont)
                                  : Text(
                                      "3. Tap object scope is pointed at",
                                      maxLines: 8,
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                          color: color,
                                          fontSize: 12 * panelScaleFactor),
                                      textScaler: textScaler(context),
                                    ))),
                    ]),
        );

    // End goto button, occupying the same space as the performance gauge so
    // that the catalog button stays put when entering/leaving goto.
    final gaugeSize = 45 * panelScaleFactor * textScale;
    final gaugeWidth = gaugeSize * 1.3; // PerfGauge is size*1.3 x size.
    final slotWidth = math.max(gotoButtonWidth, gaugeWidth);
    Widget endGotoSlot() {
      return RotatedBox(
          quarterTurns: portrait ? 3 : 0,
          child: SizedBox(
              width: slotWidth,
              height: gaugeSize,
              child: Center(
                  child: SizedBox(
                      width: gotoButtonWidth,
                      height: gotoButtonHeight,
                      child: endGotoButton(fontSize: buttonFont)))));
    }

    // The re-align button floats in the gap between the End goto slot and the
    // catalog button without affecting layout, so nothing else moves. It is
    // positioned relative to the whole panel (not the slot) so that it stays
    // within the hit-test bounds of its parent and remains tappable.
    // [mainExtent] is the panel's extent along its main axis.
    Widget? reAlignOverlay(double mainExtent) {
      final showReAlign = !setupMode &&
          slewRequest != null &&
          canAlign &&
          boresightImageBytes != null &&
          !slewRequest!.hasTargetAltAz();
      if (!showReAlign || !mainExtent.isFinite) {
        return null;
      }
      // Extents along the panel's main axis (vertical in this widget's frame).
      final slotMain = portrait ? slotWidth : gaugeSize;
      final reAlignMain = portrait ? gotoButtonWidth : gotoButtonHeight;
      // Gap between items: two items, evenly spaced (three gaps).
      final gap =
          math.max(0.0, (mainExtent - slotMain - catalogButtonSize) / 3);
      // The End goto slot is first in the list (top), except in right-handed
      // portrait where the list is reversed and it is last (bottom).
      final slotAtBottom = portrait && rightHanded;
      final centerY = slotAtBottom
          ? mainExtent - gap - slotMain - gap * 0.45
          : gap + slotMain + gap * 0.45;
      return Positioned(
          left: 0,
          right: 0,
          top: centerY - reAlignMain / 2,
          child: Center(
              child: RotatedBox(
                  quarterTurns: portrait ? 3 : 0,
                  child: SizedBox(
                      width: gotoButtonWidth,
                      height: gotoButtonHeight,
                      child: slewReAlignButton(fontSize: buttonFont)))));
    }

    return LayoutBuilder(builder: (context, constraints) {
      final mainExtent = constraints.maxHeight;
      final controlWidgets = <Widget>[
        // Instruction text slot A: shown before buttons in landscape and
        // right-handed portrait (buttons end up on the right after reversal).
        if ((focusAid || (canAlign && slewRequest == null)) &&
            (!portrait || rightHanded)) ...[
          instructionText(),
        ],

        // In mission mode, the gauge and catalog button are adjacent. Their
        // order depends on orientation and handedness:
        //   Landscape: gauge above, catalog below (gauge earlier in list).
        //   Portrait right-handed: catalog on right, gauge on left
        //     → catalog earlier in list (list is reversed for portrait).
        //   Portrait left-handed: gauge on right, catalog on left
        //     → gauge earlier in list.
        // So: gauge comes before catalog in list UNLESS portrait + right-handed.
        // We split the main button block and gauge into two ordered slots.

        // Slot A: gauge (mission mode, landscape or right-handed portrait).
        if (!setupMode &&
            slewRequest == null &&
            (!portrait || rightHanded)) ...[
          RotatedBox(
            quarterTurns: portrait ? 3 : 0,
            child:
                perfGauge(45 * panelScaleFactor * textScale, panelScaleFactor),
          ),
        ],
        if (!setupMode &&
            slewRequest != null &&
            (!portrait || rightHanded)) ...[
          endGotoSlot(),
        ],

        // Main control buttons (omitted entirely on DIY mission mode with no
        // visible button, so the gauge centers via spaceEvenly).
        if (focusAid ||
            (canAlign && slewRequest == null) ||
            (!setupMode && showCatalogBrowser)) ...[
          RotatedBox(
            quarterTurns: portrait ? 3 : 0,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Done/Skip button or Exit button.
                if (skipFocusActive && focusAid) ...[
                  SizedBox(
                    width: buttonWidth,
                    height: buttonHeight,
                    child: OutlinedButton(
                      onPressed: () {
                        onSkipFocusUpdate(false);
                      },
                      child: Text(
                        "Exit",
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: buttonFont),
                        textScaler: textScaler(context),
                      ),
                    ),
                  ),
                ] else if (!skipFocus || canAlign || !setupMode) ...[
                  if (!setupMode &&
                      !focusAid &&
                      (slewRequest != null || !canAlign) &&
                      showCatalogBrowser)
                    catalogButton(catalogButtonSize)
                  else
                    SizedBox(
                      width: buttonWidth,
                      height: buttonHeight,
                      child: focusAid
                          ? focusDoneButton(fontSize: buttonFont)
                          : (canAlign
                              ? setupAlignSkipOrDoneButton(fontSize: buttonFont)
                              : Container()),
                    ),
                ],

                // Skip and Day checkboxes (only in setup mode).
                if (setupMode) ...[
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(height: 5 * panelScaleFactor),
                      if (!skipFocus || !focusAid) ...[
                        TextButton.icon(
                            style: TextButton.styleFrom(
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              padding: EdgeInsets.symmetric(
                                  horizontal: 4 * panelScaleFactor),
                              iconSize: 18 * panelScaleFactor,
                            ),
                            label: scaledText("Day"),
                            icon: daylightMode
                                ? const Icon(Icons.check)
                                : const Icon(Icons.check_box_outline_blank),
                            onPressed: () async {
                              onSetDaylightMode(!daylightMode);
                            }),
                      ],
                      if (focusAid && !daylightMode && !skipFocusActive) ...[
                        TextButton.icon(
                            style: TextButton.styleFrom(
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              padding: EdgeInsets.symmetric(
                                  horizontal: 4 * panelScaleFactor),
                              iconSize: 18 * panelScaleFactor,
                            ),
                            label: scaledText("Skip"),
                            icon: skipFocus
                                ? const Icon(Icons.check)
                                : const Icon(Icons.check_box_outline_blank),
                            onPressed: () {
                              onSkipFocusUpdate(!skipFocus);
                            }),
                      ] else if (canAlign &&
                          slewRequest == null &&
                          !daylightMode &&
                          !skipFocusActive) ...[
                        TextButton.icon(
                            style: TextButton.styleFrom(
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              padding: EdgeInsets.symmetric(
                                  horizontal: 4 * panelScaleFactor),
                              iconSize: 18 * panelScaleFactor,
                            ),
                            label: scaledText("Skip"),
                            icon: skipAlignment
                                ? const Icon(Icons.check)
                                : const Icon(Icons.check_box_outline_blank),
                            onPressed: () {
                              onSkipAlignmentUpdate(!skipAlignment);
                            }),
                      ],
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],

        // Instruction text slot B: left-handed portrait only (buttons end up
        // on the left after reversal, instruction text on the right).
        if ((focusAid || (canAlign && slewRequest == null)) &&
            portrait &&
            !rightHanded) ...[
          instructionText(),
        ],

        // Slot B: gauge (mission mode, left-handed portrait only).
        if (!setupMode && slewRequest == null && portrait && !rightHanded) ...[
          RotatedBox(
            quarterTurns: 3,
            child:
                perfGauge(45 * panelScaleFactor * textScale, panelScaleFactor),
          ),
        ],
        if (!setupMode && slewRequest != null && portrait && !rightHanded) ...[
          endGotoSlot(),
        ],
      ];

      final reAlign = reAlignOverlay(mainExtent);
      return Stack(clipBehavior: Clip.none, children: [
        Column(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: portrait ? controlWidgets.reversed.toList() : controlWidgets,
        ),
        if (reAlign != null) reAlign,
      ]);
    });
  }
}
