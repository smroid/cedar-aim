// Copyright (c) 2026 Steven Rosenthal smr@dt3.org
// See LICENSE file in root directory for license terms.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:cedar_flutter/cedar.pb.dart';
import 'package:cedar_flutter/cedar_common.pb.dart' as cedar_common;
import 'package:cedar_flutter/cedar_sky.pb.dart';
import 'package:cedar_flutter/connection_recovery_dialog.dart';
import 'package:cedar_flutter/controls_widget.dart';
import 'package:cedar_flutter/draw_slew_target.dart';
import 'package:cedar_flutter/draw_util.dart';
import 'package:cedar_flutter/drawer.dart';
import 'package:cedar_flutter/google/protobuf/duration.pb.dart' as pb_duration;
import 'package:cedar_flutter/google/protobuf/timestamp.pb.dart';
import 'package:cedar_flutter/guidance.dart';
import 'package:cedar_flutter/interstitial_msg.dart';
import 'package:cedar_flutter/perf_gauge.dart';
import 'package:cedar_flutter/realign_icon.dart';
import 'package:cedar_flutter/server_log.dart';
import 'package:cedar_flutter/settings.dart';
import 'package:cedar_flutter/sky_coords_dialog.dart';
import 'package:cedar_flutter/slew_directions.dart';
import 'package:cedar_flutter/themes.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:flutter/widgets.dart' as flutter_widgets;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' as dart_widgets;
import 'package:gal/gal.dart';
import 'package:grpc/grpc.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:pip/pip.dart';
import 'package:provider/provider.dart';
import 'package:sprintf/sprintf.dart';
import 'cedar.pbgrpc.dart' as cedar_rpc;
import 'platform.dart';

// To generate release build:
// flutter build web --no-web-resources-cdn
// flutter build apk --release

typedef DrawCatalogEntriesFunction = void Function(
    BuildContext,
    Canvas,
    Color,
    List<cedar_rpc.FovCatalogEntry>,
    bool,
    int,
    cedar_rpc.FovCatalogEntry?,
    Iterable<String>?);

typedef ShowCatalogBrowserFunction = void Function(
    BuildContext, MyHomePageState,
    {bool startInSearch});

typedef ObjectInfoDialogFunction = void Function(
    MyHomePageState, BuildContext, SelectedCatalogEntry,
    {String? searchText,
    Iterable<String>? preferredCatalogs,
    bool dedupedEntriesMayBeIncomplete});

typedef WifiAccessPointDialogFunction = void Function(
    MyHomePageState, BuildContext);

typedef GotoRaDecDialogFunction = void Function(MyHomePageState, BuildContext);

typedef UpdateServerSoftwareDialogFunction = void
    Function(MyHomePageState, BuildContext, {bool filterUpdateFiles});

typedef RestartCedarServerFunction = Future<void> Function();

/// Bundle of updater-related functionality and data.
class UpdaterInfo {
  final UpdateServerSoftwareDialogFunction updateServerSoftwareDialogFunction;
  final RestartCedarServerFunction restartCedarServerFunction;
  String? updaterVersion;
  // Live re-check of Updater reachability (pings fresh, doesn't rely on a
  // snapshot taken at startup). Optional since not every app wires this up.
  final Future<bool> Function()? checkUpdateServiceAvailable;

  UpdaterInfo({
    required this.updateServerSoftwareDialogFunction,
    required this.restartCedarServerFunction,
    this.updaterVersion,
    this.checkUpdateServiceAvailable,
  });
}

DrawCatalogEntriesFunction? _drawCatalogEntries;
ShowCatalogBrowserFunction? _showCatalogBrowser;
ObjectInfoDialogFunction? _objectInfoDialog;
ObjectLabelingFunctions? _objectLabeling;
WifiAccessPointDialogFunction? _wifiAccessPointDialog;
GotoRaDecDialogFunction? _gotoRaDecDialog;
UpdaterInfo? _updaterInfo;
bool _updateServiceAvailable = false;
AppLogCallbacks? _appLogCallbacks;

/// Check if the update service is available for showing updater-releated drawer
/// menu items.
bool get updateServiceAvailable => _updateServiceAvailable;

UpdaterInfo? getUpdaterInfo() => _updaterInfo;

// Use longer timeout for BT.
const Duration _rpcTimeout = Duration(seconds: 5);
const Duration _rpcTimeoutBt = Duration(seconds: 10);

// A WiFi scan sweeps all channels on the radio, which takes several seconds
// server-side.
const Duration _scanWifiTimeout = Duration(seconds: 20);

const Duration _getFrameRpcTimeout = Duration(seconds: 5);
const Duration _getFrameRpcTimeoutBt = Duration(seconds: 10);

// Number of consecutive BT reconnect failures before we surface the connection
// dialog. With the ~25s reconnect cooldown (see _btReconnectCooldown in
// platform_mobile), each failure represents ~25s of trying, so this is roughly
// a 75s budget: enough to ride out a few self-heal cycles on a transient drop,
// short enough that the connection dialog shows before long.
const int _btReconnectFailureThreshold = 3;

// Timeout for non-frame RPCs, chosen for the active transport (BT is slower).
Duration rpcTimeoutForTransport() =>
    isBluetoothInUse() ? _rpcTimeoutBt : _rpcTimeout;

// Whether the connection dialog should be shown, given how long it's been
// since the last successful response. On WiFi (or no device selected), any
// sustained gap qualifies. On BT, we additionally wait for either the normal
// failure-count budget, or an immediate fast-path if the target device was
// found to be unbonded.
bool _shouldShowConnectionDialog(Duration elapsed) {
  if (elapsed.inSeconds <= 5) {
    return false;
  }
  if (!isBluetoothInUse()) {
    return true;
  }
  return btReconnectFailures() >= _btReconnectFailureThreshold ||
      btTargetUnbonded();
}

/// Get server information by making a single GetFrame() RPC.
/// Throws if unable to connect to server.
Future<cedar_rpc.ServerInformation> getServerInformation() async {
  // getClient() may return a stale cached client (e.g. after a network
  // change); retry once, dropping it via rpcFailed(), before giving up.
  var retried = false;
  while (true) {
    final client = await getClient();

    // Make a simple GetFrame request to get server information.
    final request = cedar_rpc.FrameRequest()
      ..nonBlocking = true;

    try {
      final response = await client
          .getFrame(
            request,
            options: CallOptions(timeout: _getFrameRpcTimeout),
          )
          .timeout(const Duration(seconds: 7), onTimeout: () {
        throw TimeoutException('getServerInformation timed out');
      });
      // Return the server information (which is always populated).
      return response.serverInformation;
    } catch (e) {
      if (retried) {
        rethrow;
      }
      debugPrint('getServerInformation: first attempt failed ($e); '
                 'dropping client and retrying once');
      rpcFailed();
      retried = true;
    }
  }
}

String? _cachedProductName;

/// Get the product name (e.g., 'Hopper'). Defaults to 'Cedar Box' if
/// unavailable. Cached after first call.
Future<String> getProductName() async {
  if (_cachedProductName != null) {
    return _cachedProductName!;
  }
  try {
    final serverInfo = await getServerInformation();
    if (serverInfo.productName.isNotEmpty) {
      _cachedProductName = serverInfo.productName;
      return _cachedProductName!;
    }
  } catch (e) {
    debugPrint('Error getting product name: $e');
  }
  _cachedProductName = 'Cedar Box';
  return _cachedProductName!;
}

/// Clear the observer location on the server (revert to unknown).
Future<void> clearObserverLocation() async {
  try {
    final client = await getClient();
    final request = cedar_rpc.EmptyMessage();
    await client.clearObserverLocation(
      request,
      options: CallOptions(timeout: rpcTimeoutForTransport()),
    );
    debugPrint('Observer location cleared successfully');
  } catch (e) {
    // No notifyRpcFailed(): only called during shutdown, so there's no
    // point recovering the connection.
    debugPrint('Error clearing observer location: $e');
  }
}

void clientMain(
    DrawCatalogEntriesFunction? drawCatalogEntries,
    ShowCatalogBrowserFunction? showCatalogBrowser,
    ObjectInfoDialogFunction? objectInfoDialog,
    WifiAccessPointDialogFunction? wifiAccessPointDialog,
    GotoRaDecDialogFunction? gotoRaDecDialog,
    UpdaterInfo? updaterInfo,
    bool updateServiceAvailable,
    {AppLogCallbacks? appLogCallbacks,
    ObjectLabelingFunctions? objectLabeling}) {
  _drawCatalogEntries = drawCatalogEntries;
  _showCatalogBrowser = showCatalogBrowser;
  _objectInfoDialog = objectInfoDialog;
  _objectLabeling = objectLabeling;
  _wifiAccessPointDialog = wifiAccessPointDialog;
  _gotoRaDecDialog = gotoRaDecDialog;
  _updaterInfo = updaterInfo;
  _updateServiceAvailable = updateServiceAvailable;
  _appLogCallbacks = appLogCallbacks;

  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 0;
  runApp(MultiProvider(
    providers: [
      ChangeNotifierProvider(create: (context) => SettingsModel()),
      ChangeNotifierProvider(create: (context) => ThemeModel()),
    ],
    child: const MyApp(),
  ));
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  // This widget is the root of your application.
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: "Cedar Aim",
      theme: Provider.of<ThemeModel>(context).currentTheme,
      home: const MyHomePage(title: "Cedar Aim"),
      builder: (context, child) => MediaQuery(
        // Ignore the OS font-size setting; text size is controlled solely by
        // our own text-size preference (see textScaleFactor()).
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
        child: Stack(
        fit: StackFit.expand,
        children: [
          child!,
          // On iOS, Flutter turns a status-bar tap into a synthetic tap at
          // (0,0) to drive Scaffold's scroll-to-top. With a drawer or
          // full-screen overlay open, that tap lands on its dismiss barrier
          // and closes it; swallow it here, above everything. (On iPad, taps
          // in roughly the top 50pt count as status-bar taps.)
          const Positioned(
            left: 0,
            top: 0,
            width: 1,
            height: 1,
            child: Listener(behavior: HitTestBehavior.opaque),
          ),
        ],
        ),
      ),
    );
  }
}

class MyHomePage extends StatefulWidget {
  const MyHomePage({super.key, required this.title});
  final String title;
  @override
  State<MyHomePage> createState() => MyHomePageState();
}

double _deg2rad(double deg) {
  return deg / 180.0 * math.pi;
}

class _MainImagePainter extends CustomPainter {
  final MyHomePageState state;
  final BuildContext _context;

  _MainImagePainter(this.state, this._context);

  @override
  void paint(Canvas canvas, Size size) {
    _paint(canvas, size);
  }

  bool _nearInImage(cedar_rpc.ImageCoord p1, cedar_rpc.ImageCoord p2) {
    final distanceSq =
        (p1.x - p2.x) * (p1.x - p2.x) + (p1.y - p2.y) * (p1.y - p2.y);
    return distanceSq < 4;
  }

  List<cedar_rpc.FovCatalogEntry> _createScaledCatalogEntries(
      List<cedar_rpc.FovCatalogEntry> entries, double displayScale) {
    return entries.map((entry) {
      // Create a new catalog entry with scaled image position
      final scaledEntry = cedar_rpc.FovCatalogEntry();
      scaledEntry.entry = entry.entry; // Copy the catalog entry data
      scaledEntry.imagePos = cedar_rpc.ImageCoord(
        x: entry.imagePos.x * displayScale,
        y: entry.imagePos.y * displayScale,
      );
      return scaledEntry;
    }).toList();
  }

  void _paint(Canvas canvas, Size size) {
    const double thin = 1;
    const double thick = 1.5;
    final Color primaryColor = Theme.of(_context).colorScheme.primary;
    final Color color = primaryColor;
    final Color opaqueColor = color.withAlpha(128);

    final displayScale = state._getDisplayScale();

    if (state._setupMode &&
        state._centerPeakRegion != null &&
        state._focusAid &&
        !state._daylightMode) {
      // Draw box around location of the brightest star.
      final scaledRect = Rect.fromLTWH(
        state._centerPeakRegion!.left * displayScale,
        state._centerPeakRegion!.top * displayScale,
        state._centerPeakRegion!.width * displayScale,
        state._centerPeakRegion!.height * displayScale,
      );
      canvas.drawRect(
          scaledRect,
          Paint()
            ..color = primaryColor
            ..strokeWidth = thin
            ..style = PaintingStyle.stroke);
    }

    if (state._setupMode &&
        state._daylightFocusZoomRegion != null &&
        state._focusAid &&
        state._daylightMode) {
      // Draw box around daylight focus zoom region.
      // Adjust coordinates relative to the displayed image region
      final scaledRect = Rect.fromLTWH(
        (state._daylightFocusZoomRegion!.left - state._imageRegion.left) *
            displayScale,
        (state._daylightFocusZoomRegion!.top - state._imageRegion.top) *
            displayScale,
        state._daylightFocusZoomRegion!.width * displayScale,
        state._daylightFocusZoomRegion!.height * displayScale,
      );
      canvas.drawRect(
          scaledRect,
          Paint()
            ..color = primaryColor
            ..strokeWidth = thin
            ..style = PaintingStyle.stroke);
    }

    final portrait =
        MediaQuery.of(_context).orientation == Orientation.portrait;

    var labeledCatalogEntries = List<FovCatalogEntry>.empty(growable: true);
    var dimLabeledCatalogEntries = List<FovCatalogEntry>.empty(growable: true);

    if (state._setupMode &&
        !state._focusAid &&
        !state._daylightMode &&
        state._stars.isNotEmpty) {
      // Draw alignment targets: up to N brightest stars (or planets).
      Paint paint = Paint()
        ..color = color
        ..strokeWidth = thick
        ..style = PaintingStyle.stroke;
      final alignmentStars = state._alignmentTargetStars();
      var targetCoords = alignmentStars.map((s) => s.centroidPosition).toList();
      for (var star in alignmentStars) {
        // Scale the star position and rectangle size
        final scaledCenter = Offset(
          (star.centroidPosition.x / state._binFactor) * displayScale,
          (star.centroidPosition.y / state._binFactor) * displayScale,
        );
        final scaledSize = 16 * displayScale;
        canvas.drawRect(
            Rect.fromCenter(
                center: scaledCenter, width: scaledSize, height: scaledSize),
            paint);
      }
      // Partition state._labeledFovCatalogEntries to labeledCatalogEntries or
      // dimLabeledCatalogEntries.
      for (var catEntry in state._labeledFovCatalogEntries) {
        bool isTarget = false;
        for (var tc in targetCoords) {
          if (_nearInImage(catEntry.imagePos, tc)) {
            isTarget = true;
            break;
          }
        }
        if (isTarget) {
          labeledCatalogEntries.add(catEntry);
        } else {
          dimLabeledCatalogEntries.add(catEntry);
        }
      }
    } else {
      labeledCatalogEntries = state._labeledFovCatalogEntries;
    }

    if (state.showDetectedStars && !state._setupMode && state._stars.isNotEmpty) {
      final Paint starPaint = Paint()
        ..color = Colors.grey
        ..strokeWidth = thin
        ..style = PaintingStyle.stroke;
      for (var star in state._stars) {
        final scaledCenter = Offset(
          (star.centroidPosition.x / state._binFactor) * displayScale,
          (star.centroidPosition.y / state._binFactor) * displayScale,
        );
        canvas.drawCircle(scaledCenter, 4 * displayScale, starPaint);
      }
    }

    if (state._slewRequest != null && !state._setupMode && state._hasSolution) {
      final slew = state._slewRequest;
      Offset? posInImage;
      if (slew!.hasImagePos()) {
        // Scale the slew position.
        posInImage = Offset(
          (slew.imagePos.x / state._binFactor) * displayScale,
          (slew.imagePos.y / state._binFactor) * displayScale,
        );
      }
      // Scale the boresight position and scope FOV.
      final scaledBoresightPosition = Offset(
        state._boresightPosition.dx * displayScale,
        state._boresightPosition.dy * displayScale,
      );
      final scaledScopeFov =
          (state._scopeFov / state._rotationSizeRatio) * displayScale;
      drawSlewTarget(
          _context,
          canvas,
          color,
          scaledBoresightPosition,
          scaledScopeFov,
          /*rollAngleRad=*/ _deg2rad(state._bullseyeDirectionIndicator()),
          posInImage,
          slew.targetAngle,
          portrait,
          Size(state._imageRegion.width * displayScale,
              state._imageRegion.height * displayScale));
    } else if (!state._focusAid &&
        !state._calibrating &&
        !state._transitionToSetup) {
      var rollAngleRad = _deg2rad(state._bullseyeDirectionIndicator());
      final scaledBoresightPosition = Offset(
        state._boresightPosition.dx * displayScale,
        state._boresightPosition.dy * displayScale,
      );
      final scaledScopeFov =
          (state._scopeFov / state._rotationSizeRatio / 2) * displayScale;

      drawBullseye(canvas, primaryColor, scaledBoresightPosition,
          scaledScopeFov, rollAngleRad,
          daylightMode: state._daylightMode);

      if (labeledCatalogEntries.isNotEmpty &&
          state._slewRequest == null &&
          _drawCatalogEntries != null) {
        // Create scaled catalog entries for display
        final scaledLabeledEntries =
            _createScaledCatalogEntries(labeledCatalogEntries, displayScale);
        final scaledDimEntries =
            _createScaledCatalogEntries(dimLabeledCatalogEntries, displayScale);
        final scaledUnlabeledEntries = _createScaledCatalogEntries(
            state._unlabeledFovCatalogEntries, displayScale);

        final boldEntry = state.boresightCatalogEntryInFov && !state._setupMode
            ? state.boresightCatalogEntry
            : null;

        _drawCatalogEntries!(_context, canvas, color, scaledLabeledEntries,
            /*drawLabel=*/ true, state._binFactor, boldEntry,
            state.preferredCatalogs);
        _drawCatalogEntries!(_context, canvas, color, scaledUnlabeledEntries,
            /*drawLabel=*/ false, state._binFactor, boldEntry,
            state.preferredCatalogs);
        if (dimLabeledCatalogEntries.isNotEmpty) {
          _drawCatalogEntries!(_context, canvas, opaqueColor, scaledDimEntries,
              /*drawLabel=*/ true, state._binFactor, null,
              state.preferredCatalogs);
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return true;
  }
}

class _OverlayImagePainter extends CustomPainter {
  final MyHomePageState _state;
  final BuildContext _context;
  final double _scale;
  final int _binFactor;

  _OverlayImagePainter(
      this._state, this._context, this._scale, this._binFactor);

  @override
  void paint(Canvas canvas, Size size) {
    final Color color = Theme.of(_context).colorScheme.primary;
    Offset overlayCenter = Offset(size.width / 2, size.height / 2);

    var slew = _state._slewRequest;
    if (slew == null) return;

    // Note that slew.imagePos is in full resolution units.
    Offset? posInImage;
    if (slew.hasImagePos()) {
      final correctedScale = _scale *
          _state._rotationSizeRatio /
          _state._boresightRotationSizeRatio;
      posInImage = Offset(
          overlayCenter.dx +
              correctedScale *
                  (slew.imagePos.x - _state._fullResBoresightPosition.dx),
          overlayCenter.dy +
              correctedScale *
                  (slew.imagePos.y - _state._fullResBoresightPosition.dy));
    }
    // How many display pixels is the telescope FOV?
    final scopeFov = _scale * _binFactor * _state._scopeFov;
    final portrait =
        MediaQuery.of(_context).orientation == Orientation.portrait;
    drawSlewTarget(
        _context,
        canvas,
        color,
        overlayCenter,
        scopeFov / _state._boresightRotationSizeRatio,
        /*rollAngleRad=*/ _deg2rad(_state._bullseyeDirectionIndicator()),
        posInImage,
        slew.targetAngle,
        portrait,
        size);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return true;
  }
}

class MyHomePageState extends State<MyHomePage> {
  // Computed properties
  bool get healthy => _serverConnected && (_hasCamera || _demoMode);
  late final SlewDirectionsWidgets _slewDirections;

  MyHomePageState() {
    _slewDirections = SlewDirectionsWidgets(
      northernHemisphere: _northernHemisphere,
      objectLabeling: _objectLabeling,
    );
    _initLocation();
    _refreshStateFromServer();
  }

  bool _showWelcome = false;
  bool _showedWelcome = false;
  bool _showFocusIntro = false;
  bool _showAlignIntro = false;
  bool _suppressAlignIntro = false;
  bool _showTooFewStars = false;
  bool _showBrightSky = false;
  bool _showSolverFailed = false;
  bool _showSetupFinished = false;

  bool _dontShowWelcome = false;
  bool _dontShowFocusIntro = false;
  bool _dontShowAlignIntro = false;
  bool _dontShowSetupFinished = false;

  // Whether we should offer a menu item to set the observer location via a map.
  bool _offerMap = false;

  // Geolocation from map.
  LatLng? _mapPosition;
  bool _northernHemisphere = true;

  Duration _tzOffset = const Duration();
  bool _hasCamera = false;
  int _cameraWidth = 0;
  bool isDIY = false;
  bool isBasic = false;
  bool isPlus = false;
  // True from when a new frame result arrives until build() runs, preventing
  // the poll loop from fetching the next frame before the UI has caught up.
  // Cleared at the top of build() rather than in the painter, so interstitial
  // dialogs (which don't invoke the image painter) don't block the loop.
  bool _paintPending = false;
  bool _inhibitRefresh = false;

  DateTime _startTime = DateTime.now();
  bool _serverConnected = false;

  // Leave this disabled for now, doesn't work well with Bluetooth.
  // bool _serverSupportsStreaming = true;
  bool _serverSupportsStreaming = false;

  bool everConnected = false;
  bool _connectionDialogShowing = false;

  // While the WiFi-mode transition guidance is up, suppress the
  // connection-recovery dialog (the connection is expected to drop, and the
  // guidance must own the screen).
  bool wifiTransitionInProgress = false;

  DateTime _lastServerResponseTime = DateTime.now();
  String? _lastConnectionError;

  // State for align mode.
  bool _alignTargetTapped = false;
  // Image position of the tap that selected the alignment target, for the
  // setup-mode Re-align button to re-find the target.
  Offset? _designatedTapPosition;
  bool _wantAlignFeedback = false;

  // Information from most recent FrameResult.

  // Image data, binned by server.
  Uint8List _imageBytes = Uint8List(1);
  late Rect _imageRegion; // Scaled by _binFactor.
  int _binFactor = 1;
  double _rotationSizeRatio = 1.0; // Always >= 1.0.
  double _boresightRotationSizeRatio = 1.0; // Always >= 1.0.

  cedar_rpc.ServerInformation? serverInformation;
  var fixedSettings = cedar_rpc.FixedSettings();
  var operationSettings = cedar_rpc.OperationSettings();

  // The catalog(s) the FOV is currently filtered to, if catalog_label
  // matching is active and non-empty -- an object found under that filter
  // should be labeled with a designation from one of these catalogs, in
  // preference to the general recognizability ranking. See
  // ObjectLabelingFunctions.bestDesignation().
  Iterable<String>? get preferredCatalogs {
    final catalogEntryMatch = operationSettings.catalogEntryMatch;
    return catalogEntryMatch.matchCatalogLabel &&
            catalogEntryMatch.catalogLabel.isNotEmpty
        ? catalogEntryMatch.catalogLabel
        : null;
  }
  bool _setupMode = false;
  bool _focusAid = false;
  bool _daylightMode = false;
  bool _skipFocusActive = false;
  bool _demoMode = false;
  bool _demoImageChangePending = false;
  List<String> _demoFiles = [];
  String _demoFile = "";
  bool advanced = false;
  bool expert = false;
  bool showDetectedStars = false;
  bool _systemMenuExpanded = false;
  bool _connectionMenuExpanded = false;
  bool _rightHanded = true;
  String _productName = 'Cedar Box';
  bool _canAlign = false;
  bool _updateInProgress = false;
  bool get updateInProgress => _updateInProgress;
  set updateInProgress(bool value) {
    if (_updateInProgress && !value) {
      // Update completed - Cedar may have restarted, so force reconnection
      // logic to re-send time and location.
      _serverConnected = false;
    }
    _updateInProgress = value;
  }
  bool shutdownInProgress = false;

  // Telescope eyepiece field of view (diameter), in scaled image pixels.
  double _scopeFov = 0.0;

  Offset _boresightPosition =
      const Offset(0, 0); // Scaled by main image's binning.
  Offset _fullResBoresightPosition = const Offset(0, 0);

  Rect? _centerPeakRegion; // Scaled by binning.
  Rect? _daylightFocusZoomRegion; // Scaled by binning.

  int _centerPeakWidth = 0;
  int _centerPeakHeight = 0;
  Uint8List? _centerPeakImageBytes;

  int _boresightImageHeight = 0; // Full resolution units.
  Uint8List? _boresightImageBytes;

  Uint8List? _daylightFocusZoomImageBytes;

  int? _prevFrameId;
  int? _prevSolutionId;
  late List<cedar_rpc.StarCentroid> _stars;
  int numStars = 0;
  int? hotPixelCount;
  var exposureTimeMs = 0.0;

  // Set to true when there is a solution. This can either be because of a plate
  // solution or an IMU estimate.
  bool _hasSolution = false;

  // Set to true when there is a plate solution.
  bool _hasPlateSolution = false;

  double noiseEstimate = 0.0;

  // Degrees.
  double solutionRA = 0.0;
  double solutionDec = 0.0;
  double _solutionRollAngle = 0.0; // Degrees.
  double get solutionRollAngle => _solutionRollAngle;
  double _solutionFOV = 0.0; // Degrees.

  // Arcsec.
  double solutionRMSE = 0.0;

  cedar_rpc.LocationBasedInfo? locationBasedInfo;
  Constellation? boresightConstellation;
  cedar_rpc.FovCatalogEntry? boresightCatalogEntry;
  double? boresightCatalogEntryDistance;

  bool get boresightCatalogEntryInFov =>
      boresightCatalogEntry != null && (boresightCatalogEntryDistance ?? 2.0) <= 1.0;

  cedar_rpc.CalibrationData? calibrationData;
  cedar_rpc.ProcessingStats? processingStats;
  cedar_rpc.SlewRequest? _slewRequest;
  cedar_rpc.Preferences? preferences;
  List<cedar_rpc.FovCatalogEntry> _labeledFovCatalogEntries = List.empty();
  List<cedar_rpc.FovCatalogEntry> _unlabeledFovCatalogEntries = List.empty();

  // Calibration happens when _setupMode transitions to false.
  bool _calibrating = false;
  double _calibrationProgress = 0.0;

  // Transition from Operate mode back to Setup mode can take a second or
  // so if the update rate setting is e.g. 1 Hz. We put up a pacifier for this;
  // define a flag so we can know when it is done.
  bool _transitionToSetup = false;

  final Pip pip = Pip();
  bool _isPipMode = false;
  bool _isFullScreen = false;

  bool _systemUiOverlaysVisible = false;

  @override
  void initState() {
    super.initState();
    _isFullScreen = isFullScreen();
    setSystemUiChangeListener((visible) {
      if (mounted) {
        setState(() {
          _systemUiOverlaysVisible = visible;
        });
      }
    });
    _initPipConfiguration();
    preloadDeviceSelection();
  }

  @override
  void dispose() {
    setSystemUiChangeListener(null);
    pip.unregisterStateChangedObserver();
    pip.dispose();
    cleanup();
    super.dispose();
  }

  Future<void> _initPipConfiguration() async {
    if (!isAndroid()) {
      // For now only enable PIP on Android
      return;
    }
    final options = PipOptions(
      autoEnterEnabled: true,
      aspectRatioX: 16,
      aspectRatioY: 9,
      sourceRectHintLeft: 0,
      sourceRectHintTop: 0,
      sourceRectHintRight: 0,
      sourceRectHintBottom: 0,
      seamlessResizeEnabled: true,
      useExternalStateMonitor: true,
      externalStateMonitorInterval: 100,
    );

    await pip.setup(options);

    pip.registerStateChangedObserver(
      PipStateChangedObserver(
        onPipStateChanged: (state, error) {
          final enteringPipMode = (state == PipState.pipStateStarted);
          setState(() {
            _isPipMode = enteringPipMode;
            // Go back to the main page when starting or stopping PIP.
            Navigator.popUntil(context, ModalRoute.withName('/'));
          });
          if (enteringPipMode) {
            // Close drawer when entering PIP mode.
            closeDrawer();
          }
          if (state == PipState.pipStateFailed) {
            debugPrint('PiP Failed: $error');
          }
        },
      ),
    );
  }

  Future<void> _initLocation() async {
    _offerMap = isWeb() || !await canGetLocation();
    _tzOffset = DateTime.now().timeZoneOffset; // Get platform timezone.
    if (await canGetLocation()) {
      // Try to get location from the platform. If we are a web app, served
      // over http (not https), we won't be able to get location here.
      final platformPosition = await getLocation();
      if (platformPosition != null) {
        mapPosition =
            LatLng(platformPosition.latitude, platformPosition.longitude);
      }
    }
  }

  LatLng? get mapPosition => _mapPosition;
  set mapPosition(LatLng? newPos) {
    setState(() {
      _mapPosition = newPos;
      if (newPos != null) {
        _setObserverLocation(newPos);
      }
    });
  }

  Duration get tzOffset => _tzOffset;

  void setStateFromFrameResult(cedar_rpc.FrameResult response) {
    if (_dontShowWelcome) {
      _showedWelcome = true;
    }
    _showWelcome = !_showedWelcome;
    _prevFrameId = response.frameId;
    _prevSolutionId = response.solutionId != 0 ? response.solutionId : null;
    _stars = response.starCandidates;
    numStars = response.starCountMovingAverage.round();
    hotPixelCount =
        response.hasHotPixelCount() ? response.hotPixelCount : null;
    if (response.fixedSettings.hasObserverLocation()) {
      _mapPosition = LatLng(response.fixedSettings.observerLocation.latitude,
          response.fixedSettings.observerLocation.longitude);
      _northernHemisphere = _mapPosition!.latitude > 0.0;
    }
    _hasSolution = false;
    _hasPlateSolution = false;
    bool prevCalibrating = _calibrating;
    _calibrating = response.calibrating;
    if (response.calibrating) {
      _calibrationProgress = response.calibrationProgress;
    }
    if (response.preferences.nightVisionTheme) {
      Provider.of<ThemeModel>(context, listen: false).setNightVisionTheme();
    } else {
      Provider.of<ThemeModel>(context, listen: false).setNormalTheme();
    }
    serverInformation = response.serverInformation;
    _productName = serverInformation!.productName.isNotEmpty
        ? serverInformation!.productName
        : 'Cedar Box';
    _hasCamera = serverInformation!.hasCamera();
    if (_hasCamera) {
      _cameraWidth = serverInformation!.camera.imageWidth;
    }
    isDIY = serverInformation!.featureLevel == cedar_rpc.FeatureLevel.DIY;
    isBasic = serverInformation!.featureLevel == cedar_rpc.FeatureLevel.BASIC;
    isPlus = serverInformation!.featureLevel == cedar_rpc.FeatureLevel.PLUS;
    _demoFiles = serverInformation!.demoImageNames;

    fixedSettings = response.fixedSettings;
    operationSettings = response.operationSettings;
    bool prevFocusMode = _setupMode && _focusAid;
    bool prevAlignMode = _setupMode && !_focusAid;
    bool prevSetupMode = _setupMode;
    _setupMode =
        operationSettings.operatingMode == cedar_rpc.OperatingMode.SETUP;
    _focusAid = operationSettings.focusAssistMode;
    bool newFocusMode = _setupMode && _focusAid;
    bool newAlignMode = _setupMode && !_focusAid;
    if (newAlignMode && !prevAlignMode) {
      // (Re-)entering the align flow, for any reason: forget the previous
      // alignment target and the Re-align state.
      _alignTargetTapped = false;
      _designatedTapPosition = null;
    }
    final prevDaylightMode = _daylightMode;
    _daylightMode = operationSettings.daylightMode;
    if (_daylightMode != prevDaylightMode) {
      // A target tapped in one mode doesn't carry over to the other.
      _alignTargetTapped = false;
      _designatedTapPosition = null;
    }
    _skipFocusActive = response.skipFocusActive;
    if (_setupMode) {
      _transitionToSetup = false;
    }
    if (!_demoImageChangePending) {
      _demoFile = operationSettings.demoImageFilename;
      _demoMode = _demoFile.isNotEmpty;
      if (_demoFile.isEmpty) {
        _demoFile = _demoFiles[0];
      }
    }

    _canAlign = _setupMode;
    if (preferences == null) {
      // First time seeing the preferences from the server.
      if (response.preferences.hideAppBar) {
        goFullScreen();
      } else {
        cancelFullScreen();
      }
      if (response.preferences.screenAlwaysOn) {
        setWakeLock(true);
      } else {
        setWakeLock(false);
      }
    }
    preferences = response.preferences;
    _labeledFovCatalogEntries = response.labeledCatalogEntries;
    _unlabeledFovCatalogEntries = response.unlabeledCatalogEntries;
    var settingsModel = Provider.of<SettingsModel>(context, listen: false);
    settingsModel.preferencesProto = preferences!.deepCopy();
    if (_pendingTextSizeIndex != null) {
      settingsModel.preferencesProto.textSizeIndex = _pendingTextSizeIndex!;
    }
    settingsModel.opSettingsProto = operationSettings.deepCopy();
    settingsModel.isDIY = isDIY;
    settingsModel.isBasic = isBasic;
    settingsModel.isPlus = isPlus;
    advanced = preferences!.advanced;
    _rightHanded = preferences!.rightHanded;
    calibrationData =
        response.hasCalibrationData() ? response.calibrationData : null;
    bool tooFewStars = false;
    bool brightSky = false;
    bool solverFail = false;
    if (calibrationData != null) {
      tooFewStars = calibrationData!.calibrationFailureReason ==
          CalibrationFailureReason.TOO_FEW_STARS;
      brightSky = calibrationData!.calibrationFailureReason ==
          CalibrationFailureReason.BRIGHT_SKY;
      solverFail = calibrationData!.calibrationFailureReason ==
          CalibrationFailureReason.SOLVER_FAILED;
    }
    if (prevCalibrating && !_calibrating) {
      if (tooFewStars) {
        _showTooFewStars = true;
        _suppressAlignIntro = true;
      }
      if (brightSky) {
        _showBrightSky = true;
        _suppressAlignIntro = true;
      }
      if (solverFail) {
        _showSolverFailed = true;
        _suppressAlignIntro = true;
      }
    }

    processingStats =
        response.hasProcessingStats() ? response.processingStats : null;
    _slewRequest = response.hasSlewRequest() ? response.slewRequest : null;
    if (_slewRequest != null) {
      _canAlign = true;
    }
    if (response.hasImage()) {
      _imageBytes = Uint8List.fromList(response.image.imageData);
      _binFactor = response.image.binningFactor;
      _rotationSizeRatio = response.image.rotationSizeRatio;
      _imageRegion = Rect.fromLTWH(
          response.image.rectangle.originX.toDouble() / _binFactor,
          response.image.rectangle.originY.toDouble() / _binFactor,
          response.image.rectangle.width.toDouble() / _binFactor,
          response.image.rectangle.height.toDouble() / _binFactor);
    }
    if (response.hasPlateSolution()) {
      PlateSolution plateSolution = response.plateSolution;
      _hasSolution = true;
      _hasPlateSolution = !plateSolution.solutionFromImu;
      if (plateSolution.targetSkyCoord.isNotEmpty) {
        solutionRA = plateSolution.targetSkyCoord.first.ra;
        solutionDec = plateSolution.targetSkyCoord.first.dec;
      } else {
        solutionRA = plateSolution.imageSkyCoord.ra;
        solutionDec = plateSolution.imageSkyCoord.dec;
      }
      _solutionRollAngle = plateSolution.roll;
      solutionRMSE = plateSolution.rmse;
      _solutionFOV = plateSolution.fov;
      if (response.hasLocationBasedInfo()) {
        locationBasedInfo = response.locationBasedInfo;
      }
      boresightConstellation = response.hasBoresightConstellation()
          ? response.boresightConstellation
          : null;
      boresightCatalogEntry = response.hasBoresightCatalogEntry()
          ? response.boresightCatalogEntry
          : null;
      boresightCatalogEntryDistance = response.hasBoresightCatalogEntryDistance()
          ? response.boresightCatalogEntryDistance
          : null;
      _scopeFov =
          preferences!.eyepieceFov * (_cameraWidth / _binFactor) / _solutionFOV;
    } else if (_scopeFov == 0) {
      // No plate solution yet, so we don't know the image scale. For now,
      // assume the eyepiece FOV is 1/10 the image height.
      _scopeFov = _imageRegion.height / 10;
    }
    noiseEstimate = response.noiseEstimate;
    _boresightPosition = Offset(response.boresightPosition.x / _binFactor,
        response.boresightPosition.y / _binFactor);
    var prevFullResBoresightPosition = _fullResBoresightPosition;
    _fullResBoresightPosition =
        Offset(response.boresightPosition.x, response.boresightPosition.y);
    if (prevFullResBoresightPosition.dx.toInt() !=
            _fullResBoresightPosition.dx.toInt() ||
        prevFullResBoresightPosition.dy.toInt() !=
            _fullResBoresightPosition.dy.toInt()) {
      if (_wantAlignFeedback) {
        HapticFeedback.mediumImpact();
        _wantAlignFeedback = false;
      }
    }
    if (response.hasExposureTime()) {
      exposureTimeMs = durationToMs(response.exposureTime).toDouble();
    }
    _centerPeakImageBytes = null;
    if (response.hasCenterPeakImage()) {
      _centerPeakImageBytes =
          Uint8List.fromList(response.centerPeakImage.imageData);
      _centerPeakWidth = response.centerPeakImage.rectangle.width;
      _centerPeakHeight = response.centerPeakImage.rectangle.height;
    }
    _boresightImageBytes = null;
    if (response.hasBoresightImage()) {
      _boresightImageBytes =
          Uint8List.fromList(response.boresightImage.imageData);
      _boresightImageHeight = response.boresightImage.rectangle.height;
      _boresightRotationSizeRatio = response.boresightImage.rotationSizeRatio;
    }
    _daylightFocusZoomImageBytes = null;
    _daylightFocusZoomRegion = null;
    if (response.hasDaylightFocusZoomImage()) {
      _daylightFocusZoomImageBytes =
          Uint8List.fromList(response.daylightFocusZoomImage.imageData);

      // The rectangle gives us the region in full resolution coordinates.
      _daylightFocusZoomRegion = Rect.fromLTWH(
          response.daylightFocusZoomImage.rectangle.originX.toDouble() /
              _binFactor,
          response.daylightFocusZoomImage.rectangle.originY.toDouble() /
              _binFactor,
          response.daylightFocusZoomImage.rectangle.width.toDouble() /
              _binFactor,
          response.daylightFocusZoomImage.rectangle.height.toDouble() /
              _binFactor);
    }
    if (response.hasCenterPeakPosition()) {
      var cp = response.centerPeakPosition;
      _centerPeakRegion = Rect.fromCenter(
          center: Offset(cp.x / _binFactor, cp.y / _binFactor),
          width: _centerPeakWidth.toDouble() / _binFactor,
          height: _centerPeakHeight.toDouble() / _binFactor);
    }
    if (preferences != null) {
      final dontShowItems = preferences!.dontShowItems;
      final prevDontShowWelcome = _dontShowWelcome;
      final prevDontShowFocusIntro = _dontShowFocusIntro;
      final prevDontShowAlignIntro = _dontShowAlignIntro;
      _dontShowWelcome = dontShowItems.contains('welcome');
      _dontShowFocusIntro = dontShowItems.contains('focus_intro');
      _dontShowAlignIntro = dontShowItems.contains('align_intro');
      _dontShowSetupFinished = dontShowItems.contains('setup_finished');
      // If a dontShow flag was cleared, reset the corresponding show flag so
      // the dialog can appear again.
      if (prevDontShowWelcome && !_dontShowWelcome) {
        _showedWelcome = false;
      }
      if (prevDontShowFocusIntro && !_dontShowFocusIntro) {
        _showFocusIntro = true;
      }
      if (prevDontShowAlignIntro && !_dontShowAlignIntro) {
        _showAlignIntro = true;
      }
    }
    if (newFocusMode && !prevFocusMode) {
      _showFocusIntro =
          !_dontShowFocusIntro && !(preferences?.skipFocus ?? false);
    }
    if (newAlignMode && !prevAlignMode) {
      final bool calibrationFailedThisResponse =
          _showTooFewStars || _showBrightSky || _showSolverFailed;
      if (!calibrationFailedThisResponse) _suppressAlignIntro = false;
      _showAlignIntro = !_dontShowAlignIntro &&
          !(preferences?.skipAlignment ?? false) &&
          !_suppressAlignIntro;
    }
    if (!_setupMode && prevSetupMode) {
      // Only show setup finished if we're not currently in skip-focus active mode
      _showSetupFinished = !_skipFocusActive && !_dontShowSetupFinished;
      _suppressAlignIntro = false;
    }
  }

  double _bullseyeDirectionIndicator() {
    if (preferences?.mountType == cedar_rpc.MountType.ALT_AZ &&
        locationBasedInfo != null) {
      return locationBasedInfo!.zenithRollAngle;
    } else {
      return _solutionRollAngle; // Direction towards north.
    }
  }

  Future<void> _updateFixedSettings(cedar_rpc.FixedSettings request) async {
    try {
      final c = await getClient();
      await c.updateFixedSettings(request,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
    } catch (e) {
      notifyRpcFailed('updateFixedSettings error', e);
    }
  }

  // Call on any non-frame RPC failure to update UI state. Does not tear down
  // the channel — channel teardown is the frame loop's responsibility, since
  // it is the authoritative connection health monitor. This just updates
  // _serverConnected so the connection dialog appears if the server has been
  // unresponsive long enough.
  void notifyRpcFailed(String context, Object e) {
    // A BT reconnect in progress is an expected quiet state, not an error;
    // don't log it per-poll. Still evaluate the dialog gate below.
    if (e is! BluetoothReconnectingException) {
      debugPrint('$context: $e');
    }
    _lastConnectionError = e.toString();
    setState(() {
      Duration elapsed = DateTime.now().difference(_lastServerResponseTime);
      if (_shouldShowConnectionDialog(elapsed)) {
        debugPrint('serverConnected=false ($context): elapsed=${elapsed.inSeconds}s '
            'btInUse=${isBluetoothInUse()} btFailures=${btReconnectFailures()} '
            'btTargetUnbonded=${btTargetUnbonded()}');
        _serverConnected = false;
      }
    });
  }

  Future<void> updateOperationSettings(
      cedar_rpc.OperationSettings request) async {
    try {
      final c = await getClient();
      await c.updateOperationSettings(request,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
    } catch (e) {
      notifyRpcFailed('updateOperationSettings error', e);
    }
  }

  // Use request/response style of RPC.
  Future<void> _getFrameFromServer() async {
    final request = cedar_rpc.FrameRequest(
      nonBlocking: true,
      prevSolutionId: _prevSolutionId,
      prevFrameId: _prevSolutionId == null ? _prevFrameId : null,
    );
    try {
      final c = await getClient();
      final timeout = isBluetoothInUse() ? _getFrameRpcTimeoutBt : _getFrameRpcTimeout;
      final response = await c
          .getFrame(
            request,
            options: CallOptions(timeout: timeout),
          )
          .timeout(timeout + const Duration(seconds: 2), onTimeout: () {
        throw TimeoutException('getFrame timed out');
      });
      rpcSucceeded();
      if (!_serverConnected) {
        // Connecting for first time, or reconnecting. Send our time and
        // location.
        _setServerTime(DateTime.now());
        if (_mapPosition != null) {
          _setObserverLocation(_mapPosition!);
        }
      }
      _serverConnected = true;
      everConnected = true;
      _lastServerResponseTime = DateTime.now();
      if (response.hasResult) {
        if (_inhibitRefresh) {
          _prevFrameId = response.frameId;
          _prevSolutionId = response.solutionId != 0 ? response.solutionId : null;
          // Keep information live for the Connections dialog.
          serverInformation = response.serverInformation;
        } else {
          _paintPending = true;
          setState(() {
            setStateFromFrameResult(response);
          });
        }
      }
    } on BluetoothReconnectingException catch (e) {
      // Expected quiet state while BT reconnects (attempt running or in the
      // cooldown between attempts). Don't log per-poll, don't recycle the
      // channel (there isn't one). Still evaluate the dialog gate, then back
      // off so we're not spinning at the poll cadence during the cooldown.
      _lastConnectionError = e.toString();
      setState(() {
        Duration elapsed = DateTime.now().difference(_lastServerResponseTime);
        if (_shouldShowConnectionDialog(elapsed)) {
          debugPrint('serverConnected=false (reconnecting): '
              'elapsed=${elapsed.inSeconds}s btFailures=${btReconnectFailures()} '
              'btTargetUnbonded=${btTargetUnbonded()}');
          _serverConnected = false;
        }
      });
      await Future.delayed(const Duration(seconds: 1));
    } catch (e) {
      debugPrint("getFrame RPC error: $e");
      _lastConnectionError = e.toString();
      if (e is GrpcError && e.code == StatusCode.deadlineExceeded &&
          isBluetoothInUse()) {
        btTeardown(); // Force full BT reconnect on timeout to clear stale data.
      } else {
        rpcFailed(); // Make a new channel.
      }
      setState(() {
        Duration elapsed = DateTime.now().difference(_lastServerResponseTime);
        if (_shouldShowConnectionDialog(elapsed)) {
          debugPrint('serverConnected=false: elapsed=${elapsed.inSeconds}s '
              'btInUse=${isBluetoothInUse()} btFailures=${btReconnectFailures()} '
              'btTargetUnbonded=${btTargetUnbonded()}');
          _serverConnected = false;
        }
      });
    }
  }

  void _handleFrameResult(cedar_rpc.FrameResult response) {
    rpcSucceeded();
    if (!_serverConnected) {
      _setServerTime(DateTime.now());
      if (_mapPosition != null) {
        _setObserverLocation(_mapPosition!);
      }
    }
    _serverConnected = true;
    everConnected = true;
    _lastServerResponseTime = DateTime.now();
    if (_inhibitRefresh) {
      _prevFrameId = response.frameId;
      _prevSolutionId = response.solutionId != 0 ? response.solutionId : null;
      // Keep information live for the Connections dialog.
      serverInformation = response.serverInformation;
    } else {
      _paintPending = true;
      setState(() {
        setStateFromFrameResult(response);
      });
    }
  }

  // Issue a streaming GetFrames RPC, processing results until cancelled or
  // error. Returns true if the stream ran (even if it errored), false if the
  // server does not support streaming (UNIMPLEMENTED).
  Future<bool> _streamFramesFromServer() async {
    final request = cedar_rpc.FrameRequest(
      prevSolutionId: _prevSolutionId,
      prevFrameId: _prevSolutionId == null ? _prevFrameId : null,
    );
    try {
      final c = await getClient();
      final stream = c.getFrames(request);
      // Watchdog: cancel the stream if no frame arrives within this window.
      // Catches silently dead connections that produce no gRPC error.
      const watchdogDuration = Duration(seconds: 10);
      var watchdog = Timer(watchdogDuration, () {
        debugPrint('getFrames watchdog: no frame for >10s, cancelling stream');
        // Must handle errors: cancel() can race an in-flight frame and throw,
        // which would otherwise become an unhandled error killing the loop.
        stream.cancel().catchError((e) {
          debugPrint('stream.cancel() (watchdog) error: $e');
        });
      });
      await for (final response in stream) {
        watchdog.cancel();
        if (shutdownInProgress || _isPipMode ||
            _updateInProgress || _connectionDialogShowing) {
          break;
        }
        _handleFrameResult(response);
        // Wait for the UI to consume the frame before processing the next.
        while (_paintPending) {
          await Future.delayed(const Duration(milliseconds: 20));
        }
        watchdog = Timer(watchdogDuration, () {
          debugPrint('getFrames watchdog: no frame for >10s, cancelling stream');
          stream.cancel().catchError((e) {
            debugPrint('stream.cancel() (watchdog) error: $e');
          });
        });
      }
      watchdog.cancel();
      try {
        await stream.cancel();
      } catch (e) {
        debugPrint('stream.cancel() (final) error: $e');
      }
    } on BluetoothReconnectingException catch (e) {
      // Expected quiet state while BT reconnects. Don't log per-poll or recycle
      // the channel. Evaluate the dialog gate, then back off.
      _lastConnectionError = e.toString();
      setState(() {
        Duration elapsed = DateTime.now().difference(_lastServerResponseTime);
        if (_shouldShowConnectionDialog(elapsed)) {
          debugPrint('serverConnected=false (getFrames reconnecting): '
              'elapsed=${elapsed.inSeconds}s btFailures=${btReconnectFailures()} '
              'btTargetUnbonded=${btTargetUnbonded()}');
          _serverConnected = false;
        }
      });
      await Future.delayed(const Duration(seconds: 1));
    } catch (e) {
      if (e is GrpcError && e.code == StatusCode.unimplemented) {
        return false;
      }
      debugPrint("getFrames RPC error: $e");
      _lastConnectionError = e.toString();
      rpcFailed();
      setState(() {
        Duration elapsed = DateTime.now().difference(_lastServerResponseTime);
        if (_shouldShowConnectionDialog(elapsed)) {
          debugPrint('serverConnected=false (getFrames): elapsed=${elapsed.inSeconds}s '
              'btInUse=${isBluetoothInUse()} btFailures=${btReconnectFailures()} '
              'btTargetUnbonded=${btTargetUnbonded()}');
          _serverConnected = false;
        }
      });
    }
    return true;
  }

  // Main frame-fetch loop. Uses streaming GetFrames if the server supports it,
  // falling back to the legacy poll loop otherwise.
  Future<void> _refreshStateFromServer() async {
    // Try streaming first; if unsupported, fall through to poll loop.
    while (_serverSupportsStreaming && !shutdownInProgress) {
      while (_isPipMode || _updateInProgress || _connectionDialogShowing) {
        if (shutdownInProgress) {
          break;
        }
        await Future.delayed(const Duration(milliseconds: 200));
      }
      if (shutdownInProgress) {
        break;
      }
      bool supported;
      try {
        supported = await _streamFramesFromServer();
      } catch (e) {
        // Defense in depth: don't let an unexpected error kill this loop and
        // strand the UI on "Connecting..." forever.
        debugPrint('_streamFramesFromServer threw unexpectedly: $e');
        rpcFailed();
        await Future.delayed(const Duration(seconds: 1));
        continue;
      }
      if (!supported) {
        _serverSupportsStreaming = false;
        break;
      }
    }

    // Legacy poll loop (server doesn't support GetFrames).
    if (!_serverSupportsStreaming) {
      while (!shutdownInProgress) {
        await Future.delayed(const Duration(milliseconds: 100));
        if (!_paintPending &&
            !_updateInProgress &&
            !_connectionDialogShowing &&
            !_isPipMode) {
          await _getFrameFromServer();
        }
      }
    }
  }

  // Returns true if the error is a server-side semantic rejection (the channel
  // is healthy and should not be recycled).
  bool _isSemanticGrpcError(dynamic e) {
    if (e is! GrpcError) return false;
    switch (e.code) {
      case StatusCode.failedPrecondition:
      case StatusCode.invalidArgument:
      case StatusCode.notFound:
      case StatusCode.alreadyExists:
      case StatusCode.permissionDenied:
      case StatusCode.outOfRange:
      case StatusCode.unimplemented:
        return true;
      default:
        return false;
    }
  }

  Future<String?> initiateAction(cedar_rpc.ActionRequest request) async {
    try {
      final c = await getClient();
      await c.initiateAction(request,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
      return null;
    } catch (e) {
      if (!_isSemanticGrpcError(e)) {
        notifyRpcFailed('initiateAction error', e);
      } else {
        debugPrint('initiateAction error: $e');
      }
      if (e is GrpcError && e.message != null) {
        return e.message;
      }
      return e.toString();
    }
  }

  Future<void> setServerTime(DateTime now) async {
    return _setServerTime(now);
  }

  Future<void> _setServerTime(DateTime now) async {
    final ts = Timestamp(
        seconds: Int64(now.millisecondsSinceEpoch ~/ 1000.0),
        nanos: (now.millisecondsSinceEpoch % 1000) * 1000000);
    var request = cedar_rpc.FixedSettings();
    request.currentTime = ts;
    await _updateFixedSettings(request);
  }

  Future<void> _setObserverLocation(LatLng pos) async {
    final posProto =
        cedar_rpc.LatLong(latitude: pos.latitude, longitude: pos.longitude);
    var request = cedar_rpc.FixedSettings();
    request.observerLocation = posProto;
    await _updateFixedSettings(request);
  }

  Future<void> _captureBoresight() async {
    final request = cedar_rpc.ActionRequest(captureBoresight: true);
    await initiateAction(request);
  }

  Future<void> _designateBoresight(Offset pos) async {
    final coord = cedar_rpc.ImageCoord(x: pos.dx, y: pos.dy);
    final request = cedar_rpc.ActionRequest(designateBoresight: coord);
    await initiateAction(request);
  }

  Future<void> _designateDaylightFocusRegion(Offset pos) async {
    final coord = cedar_rpc.ImageCoord(x: pos.dx, y: pos.dy);
    final request =
        cedar_rpc.ActionRequest(designateDaylightFocusRegion: coord);
    await initiateAction(request);
  }

  Future<void> _stopSlew() async {
    final request = cedar_rpc.ActionRequest(stopSlew: true);
    await initiateAction(request);
  }

  Future<void> _setOperatingMode(bool setupMode, bool focusAid) async {
    var request = cedar_rpc.OperationSettings();
    request.operatingMode = setupMode
        ? cedar_rpc.OperatingMode.SETUP
        : cedar_rpc.OperatingMode.OPERATE;
    request.focusAssistMode = focusAid;
    await updateOperationSettings(request);
  }

  Future<void> _setDaylightMode(bool value) async {
    final request = cedar_rpc.OperationSettings(daylightMode: value);
    await updateOperationSettings(request);
  }

  // Pass empty string to terminate demo mode.
  Future<void> _setDemoImage(String imageFile) async {
    _demoImageChangePending = true;
    final request = cedar_rpc.OperationSettings(demoImageFilename: imageFile);
    await updateOperationSettings(request);
    _demoImageChangePending = false;
  }

  Future<String> _getServerLogs() async {
    final request = cedar_rpc.ServerLogRequest(logRequest: 20000);
    try {
      final c = await getClient();
      final infoResult = await c.getServerLog(request,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
      return infoResult.logContent;
    } catch (e) {
      notifyRpcFailed('getServerLogs error', e);
      return "";
    }
  }

  Future<String> getCpuUsageReport() async {
    final request = cedar_rpc.EmptyMessage();
    try {
      final c = await getClient();
      final result = await c.getCpuUsageReport(request,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
      return result.report;
    } catch (e) {
      notifyRpcFailed('getCpuUsageReport error', e);
      return "";
    }
  }

  Text _scaledText(String str) {
    return Text(str, textScaler: textScaler(context));
  }

  // Converts a celestial (RA/Dec) coordinate to horizon (Alt/Az) using the
  // server's current observer location and time. Returns null on error, or
  // if the observer location or time is not known.
  Future<cedar_common.HorizonCoord?> convertToHorizon(
      cedar_common.CelestialCoord coord) async {
    try {
      final c = await getClient();
      return await c.convertToHorizon(coord,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
    } catch (e) {
      notifyRpcFailed('convertToHorizon error', e);
      return null;
    }
  }

  // Converts a horizon (Alt/Az) coordinate to celestial (RA/Dec) using the
  // server's current observer location and time. Returns null on error, or
  // if the observer location or time is not known.
  Future<cedar_common.CelestialCoord?> convertToCelestial(
      cedar_common.HorizonCoord coord) async {
    try {
      final c = await getClient();
      return await c.convertToCelestial(coord,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
    } catch (e) {
      notifyRpcFailed('convertToCelestial error', e);
      return null;
    }
  }

  Future<void> shutdown() async {
    shutdownInProgress = true;
    final request = cedar_rpc.ActionRequest(shutdownServer: true);
    await initiateAction(request);
  }

  Future<void> restart() async {
    shutdownInProgress = true;
    final request = cedar_rpc.ActionRequest(restartServer: true);
    await initiateAction(request);
  }

  Future<void> _crashServer() async {
    final request = cedar_rpc.ActionRequest(crashServer: true);
    await initiateAction(request);
  }

  Future<void> _restartCedarServer() async {
    if (_updaterInfo != null) {
      await _updaterInfo!.restartCedarServerFunction();
    } else {
      throw Exception('Restart Cedar Server functionality not available');
    }
  }

  // Fetches the current camera image via GetImage() and saves it to the
  // device's photo gallery. Returns the saved image's filename on success, or
  // null on error.
  Future<String?> _saveImage() async {
    final request = cedar_rpc.ImageRequest(
        format: cedar_rpc.ImageFormat.JPEG, quality: 95);
    try {
      if (!await Gal.requestAccess()) {
        notifyRpcFailed('getImage error', 'Photo library access denied');
        return null;
      }
      final c = await getClient();
      final stream = c.getImage(request,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
      final bytes = BytesBuilder(copy: false);
      DateTime? acquireTime;
      double? exposureMs;
      await for (final response in stream) {
        // Only the first ImageResult has the metadata fields populated.
        if (acquireTime == null && response.hasAcquireTime()) {
          acquireTime = response.acquireTime.toDateTime().toLocal();
        }
        if (exposureMs == null && response.hasExposureTime()) {
          final e = response.exposureTime;
          exposureMs = e.seconds.toInt() * 1000 + e.nanos / 1000000;
        }
        bytes.add(response.imageChunk);
      }
      final timestamp =
          DateFormat('yyyy-MM-dd_HH-mm-ss').format(acquireTime ?? DateTime.now());
      final exposureSuffix = exposureMs != null
          ? '_${exposureMs < 1 ? exposureMs.toStringAsFixed(2) : exposureMs.round()}ms'
          : '';
      final name = 'cedar_img_$timestamp$exposureSuffix';
      await Gal.putImageBytes(bytes.takeBytes(), name: name);
      return name;
    } catch (e) {
      notifyRpcFailed('getImage error', e);
      return null;
    }
  }

  Future<String?> updateWifi(String ssid, String psk, int channel) async {
    final updateWifi = WiFiAccessPoint(ssid: ssid, psk: psk, channel: channel);
    final request = cedar_rpc.ActionRequest(updateWifiAccessPoint: updateWifi);
    return initiateAction(request);
  }

  // Scans for nearby WiFi networks the device could join in client mode.
  // Returns the networks (strongest signal first), or null on error.
  Future<List<cedar_rpc.WifiNetwork>?> scanWifi() async {
    try {
      final c = await getClient();
      final response = await c.scanWifi(cedar_rpc.EmptyMessage(),
          options: CallOptions(timeout: _scanWifiTimeout));
      return response.networks;
    } catch (e) {
      notifyRpcFailed('scanWifi error', e);
      return null;
    }
  }

  // Resumes whatever WiFi mode the device was last put in (access point or
  // client), used when the user asks to (re)connect over WiFi. Prefers the
  // device's own live-reported mode (from the current connection, over
  // whichever transport) since it reflects reality even if a previous
  // setWifiMode() call failed to persist (e.g. dropped mid-handoff between
  // transports); falls back to the locally-persisted mode if the device
  // hasn't reported in yet this session. Defaults to access point if neither
  // is available.
  Future<String?> resumeLastWifiMode() async {
    final reportedMode = serverInformation?.wifiMode;
    if (reportedMode == cedar_common.WifiMode.WIFI_MODE_CLIENT) {
      return setWifiMode(cedar_common.WifiMode.WIFI_MODE_CLIENT,
          ssid: serverInformation!.wifiClient.ssid);
    }
    if (reportedMode == cedar_common.WifiMode.WIFI_MODE_ACCESS_POINT) {
      return setWifiMode(cedar_common.WifiMode.WIFI_MODE_ACCESS_POINT);
    }
    final last = await readServerWifiMode();
    if (last.isClient && last.clientSsid != null) {
      return setWifiMode(cedar_common.WifiMode.WIFI_MODE_CLIENT,
          ssid: last.clientSsid);
    }
    return setWifiMode(cedar_common.WifiMode.WIFI_MODE_ACCESS_POINT);
  }

  // Switches the device's WiFi mode via the SetWifiMode RPC, and persists the
  // chosen mode (and client SSID) so the connection-recovery dialog can later
  // resume it. Returns null on success, or an error string. The RPC returns as
  // soon as the switch is initiated.
  Future<String?> setWifiMode(
    cedar_common.WifiMode mode, {
    String? ssid,
    String? psk,
    Duration? joinTimeout,
  }) async {
    final request = cedar_rpc.SetWifiModeRequest(mode: mode);
    if (ssid != null) {
      request.clientSsid = ssid;
    }
    if (psk != null && psk.isNotEmpty) {
      request.clientPsk = psk;
    }
    if (joinTimeout != null) {
      request.clientJoinTimeout = pb_duration.Duration(
        seconds: Int64(joinTimeout.inSeconds),
        nanos: (joinTimeout.inMicroseconds % 1000000) * 1000,
      );
    }
    try {
      final c = await getClient();
      await c.setWifiMode(request,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
    } catch (e) {
      notifyRpcFailed('setWifiMode error', e);
      return e.toString();
    }
    // Persist only after the switch was accepted.
    final isClient = mode == cedar_common.WifiMode.WIFI_MODE_CLIENT;
    await persistServerWifiMode(isClient: isClient, clientSsid: ssid);
    return null;
  }

  Future<void> _cancelCalibration() async {
    final request = cedar_rpc.ActionRequest(cancelCalibration: true);
    await initiateAction(request);
  }

  Future<void> updatePreferences(cedar_rpc.Preferences changedPrefs) async {
    try {
      final c = await getClient();
      final newPrefs = await c.updatePreferences(changedPrefs,
          options: CallOptions(timeout: rpcTimeoutForTransport()));
      setState(() {
        preferences = newPrefs;
        if (newPrefs.nightVisionTheme) {
          Provider.of<ThemeModel>(context, listen: false).setNightVisionTheme();
        } else {
          Provider.of<ThemeModel>(context, listen: false).setNormalTheme();
        }
        var settingsModel = Provider.of<SettingsModel>(context, listen: false);
        settingsModel.preferencesProto = preferences!.deepCopy();
      });
    } catch (e) {
      notifyRpcFailed('updatePreferences error', e);
    }
  }

  Widget _rowOrColumn(bool row, List<Widget> children) {
    return row ? Row(children: children) : Column(children: children);
  }

  Widget focusDoneButton({double? fontSize = 14.0}) {
    return OutlinedButton(
        style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 0)),
        child: Text(
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: fontSize),
          "Done",
          textScaler: textScaler(context),
        ),
        onPressed: () {
          setState(() {
            // Transition to align mode.
            _alignTargetTapped = false;
            if (!_setupMode) {
              _transitionToSetup = true;
            }
          });
          _setOperatingMode(/*setupMode=*/ true, /*focusAid=*/ false);
        });
  }

  Widget setupAlignSkipOrDoneButton({double? fontSize = 14.0}) {
    return OutlinedButton(
        style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 0)),
        child: Text(
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: fontSize),
          textScaler: textScaler(context),
          "Done",
        ),
        onPressed: () {
          // Transition to aim mode.
          _setOperatingMode(/*setupMode=*/ false, _focusAid);
        });
  }

  // Re-align icon with a small "Re-align" legend underneath.
  Widget _reAlignControl(double? fontSize, VoidCallback onTap) {
    final color = Theme.of(context).colorScheme.primary;
    final size = fontSize ?? 14.0;
    return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            RealignIcon(
                size: size * 2.0 * textScaleFactor(context), color: color),
            Text(
              "Re-align",
              style: TextStyle(fontSize: size * 0.7, color: color, height: 1.0),
              textScaler: textScaler(context),
            ),
          ],
        ));
  }

  // In setup align mode: re-find the originally tapped alignment target near
  // the tap position, and align on its current centroid. (capture_boresight
  // is not valid in setup mode on the server.)
  Widget setupReAlignButton({double? fontSize = 14.0}) {
    return _reAlignControl(fontSize, () {
      final tapPos = _designatedTapPosition;
      if (tapPos == null) {
        return;
      }
      final star = _findStarHit(tapPos, hitTolerance);
      String message;
      if (star == null) {
        message = 'Alignment target not found';
      } else {
        _wantAlignFeedback = true;
        _designateBoresight(
            Offset(star.centroidPosition.x, star.centroidPosition.y));
        // The re-found star may be a different one than originally tapped, if
        // the field has shifted, so look up its name afresh.
        final name = _getCatalogEntryNameForStar(star.centroidPosition);
        message = name != null && name.isNotEmpty
            ? 'Re-aligned on $name'
            : 'Re-aligned on alignment target';
      }
      // Replace any snackbar still showing so this one appears immediately.
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    });
  }

  Widget slewReAlignButton({double? fontSize = 14.0}) {
    return _reAlignControl(fontSize, () {
          _wantAlignFeedback = true;
          _captureBoresight(); // Re-align.
          final catalogEntry = _slewRequest?.targetCatalogEntry;
          final targetName = catalogEntry != null &&
                  catalogEntry.catalogLabel.isNotEmpty &&
                  _objectLabeling != null
              ? _objectLabeling!.labelForEntry(catalogEntry)
              : null;
          final message = targetName != null && targetName.isNotEmpty
              ? 'Re-aligning on $targetName'
              : 'Re-aligning';
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(message),
            ),
          );
    });
  }

  Widget catalogButton(double size) {
    final color = Theme.of(context).colorScheme.primary;
    return GestureDetector(
      onTap: () {
        if (_slewRequest != null) {
          _stopSlew();
        }
        _showCatalogBrowser!(context, this);
      },
      onLongPress: () {
        if (_slewRequest != null) {
          _stopSlew();
        }
        _showCatalogBrowser!(context, this, startInSearch: true);
      },
      child: ColorFiltered(
        colorFilter: ColorFilter.mode(color, BlendMode.srcIn),
        child: flutter_widgets.Image.asset(
          'assets/galaxy_white.png',
          width: size,
          height: size,
          fit: BoxFit.contain,
        ),
      ),
    );
  }

  // Hidden in PWA/standalone mode where browser bars are already removed,
  // and on mobile, where the app is always fullscreen. Exception: on
  // Android, if the system status/navigation bars get swiped back into
  // view while we're nominally fullscreen, show the button as a visible
  // way back to fullscreen (rather than relying on the non-discoverable
  // long-press on the main display).
  Widget _fullscreenButton() {
    if (isStandalone() && !_systemUiOverlaysVisible) {
      return const SizedBox.shrink();
    }
    // While the Android system bars are swiped into view, the button always
    // means "go back to fullscreen", regardless of our nominal _isFullScreen
    // state (which hasn't changed).
    if (_systemUiOverlaysVisible) {
      return IconButton(
        icon: const Icon(Icons.fullscreen),
        tooltip: "Fullscreen",
        onPressed: () {
          goFullScreen();
          setState(() {
            _isFullScreen = isFullScreen();
          });
        },
      );
    }
    return IconButton(
      icon: Icon(_isFullScreen ? Icons.fullscreen_exit : Icons.fullscreen),
      tooltip: _isFullScreen ? "Exit Fullscreen" : "Fullscreen",
      onPressed: _handleFullscreenTap,
    );
  }

  // iOS WebKit blocks requestFullscreen(); guide users to Add to Home Screen instead.
  void _handleFullscreenTap() {
    if (isWeb() && isIOS()) {
      _showIosFullscreenGuidance();
    } else {
      toggleFullScreen();
      setState(() {
        _isFullScreen = isFullScreen();
      });
    }
  }

  void _showIosFullscreenGuidance() {
    showDialog(
      context: context,
      barrierDismissible: true,
      barrierColor: Colors.black54,
      builder: (BuildContext dialogContext) {
        final color = Theme.of(dialogContext).colorScheme.primary;
        final textStyle = TextStyle(
          color: color,
          fontSize: 13.0,
          height: 1.35,
          fontFamilyFallback: const ['Roboto'],
        );

        return Dialog(
          backgroundColor: Colors.black,
          shape: RoundedRectangleBorder(
            side: BorderSide(color: color),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
            constraints: const BoxConstraints(maxWidth: 360),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Text(
                    "Run Full Screen",
                    style: TextStyle(
                      color: color,
                      fontSize: 16.0,
                      fontWeight: FontWeight.bold,
                      fontFamilyFallback: const ['Roboto'],
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  "To run completely full screen without browser bars:",
                  style: textStyle,
                ),
                const SizedBox(height: 12),
                Text(
                  "1. Tap the Share button (⎋) in your browser toolbar (or open in Safari).",
                  style: textStyle,
                ),
                const SizedBox(height: 6),
                Text(
                  "2. Scroll down and select Add to Home Screen (⊞).",
                  style: textStyle,
                ),
                const SizedBox(height: 6),
                Text(
                  "3. Open Cedar from your home screen for the full-screen experience.",
                  style: textStyle,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget endGotoButton({double? fontSize = 14.0}) {
    final color = Theme.of(context).colorScheme.primary;
    final size = fontSize ?? 14.0;
    // Raised-hand stop icon with a small "End goto" legend underneath.
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        _stopSlew();
      },
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Symbols.back_hand,
              size: size * 2.0 * textScaleFactor(context),
              weight: 240,
              color: color),
          Text(
            "End goto",
            style: TextStyle(fontSize: size * 0.7, color: color, height: 1.0),
            textScaler: textScaler(context),
          ),
        ],
      ),
    );
  }

  Widget _buildControlsWidget([Size? containerSize]) {
    final textScale = textScaleFactor(context);
    return ControlsWidget(
      layoutCalculations: _getLayoutCalculations(textScale, containerSize),
      focusAid: _focusAid,
      daylightMode: _daylightMode,
      canAlign: _canAlign,
      alignTargetTapped: _alignTargetTapped,
      setupMode: _setupMode,
      slewRequest: _slewRequest,
      boresightImageBytes: _boresightImageBytes,
      preferences: preferences,
      operationSettings: operationSettings,
      showCatalogBrowser: _showCatalogBrowser != null,
      skipFocus: preferences?.skipFocus ?? false,
      skipAlignment: preferences?.skipAlignment ?? false,
      skipFocusActive: _skipFocusActive,
      onSetDaylightMode: (enabled) => setState(() {
        _setDaylightMode(enabled);
      }),
      onSkipFocusUpdate: (value) async {
        final prefs = cedar_rpc.Preferences()..skipFocus = value;
        await updatePreferences(prefs);
        // If enabling skip focus, also transition to align mode like the done button
        if (value) {
          setState(() {
            _alignTargetTapped = false;
            if (!_setupMode) {
              _transitionToSetup = true;
            }
            _setOperatingMode(/*setupMode=*/ true, /*focusAid=*/ false);
          });
        }
      },
      onSkipAlignmentUpdate: (value) async {
        final prefs = cedar_rpc.Preferences()..skipAlignment = value;
        await updatePreferences(prefs);
        // If enabling skip alignment, also transition to aim mode like the done button
        if (value) {
          setState(() {
            _setOperatingMode(/*setupMode=*/ false, _focusAid);
          });
        }
      },
      focusDoneButton: ({double? fontSize}) =>
          focusDoneButton(fontSize: fontSize),
      setupAlignSkipOrDoneButton: ({double? fontSize}) =>
          setupAlignSkipOrDoneButton(fontSize: fontSize),
      slewReAlignButton: ({double? fontSize}) =>
          slewReAlignButton(fontSize: fontSize),
      setupReAlignButton: ({double? fontSize}) =>
          setupReAlignButton(fontSize: fontSize),
      catalogButton: (double size) => catalogButton(size),
      endGotoButton: ({double? fontSize}) => endGotoButton(fontSize: fontSize),
      perfGauge: (double size, double scaleFactor) => PerfGauge(
        state: this,
        size: size,
        textFactor: scaleFactor,
        thicknessFactor: scaleFactor,
      ),
      scaledText: (String text) => _scaledText(text),
      rowOrColumn: (bool portrait, List<Widget> children) =>
          _rowOrColumn(portrait, children),
    );
  }

  // ra: 0..360.
  String formatRightAscension(double ra, {bool short = false}) {
    if (preferences?.celestialCoordFormat ==
        cedar_rpc.CelestialCoordFormat.DECIMAL) {
      return sprintf("%.3f°", [ra]);
    }
    if (short) {
      // Round up to nearest minute.
      const thirtySecs = 30.0 * 360 / 86400.0;
      ra += thirtySecs;
      if (ra > 360) {
        ra -= 360;
      }
    }
    int hours = (ra / 15.0).floor();
    double fracHours = ra / 15.0 - hours;
    int minutes = (fracHours * 60.0).floor();
    double fracMinutes = fracHours * 60.0 - minutes;
    int seconds = (fracMinutes * 60).floor();
    return short
        ? sprintf("%02dh%02dm", [hours, minutes])
        : sprintf("%02dh%02dm%02ds", [hours, minutes, seconds]);
  }

  // ha: -180..180.
  String formatHourAngle(double ha, {bool short = false}) {
    if (preferences?.celestialCoordFormat ==
        cedar_rpc.CelestialCoordFormat.DECIMAL) {
      return sprintf("%.3f°", [ha]);
    }
    if (short) {
      // Round up or down to nearest minute.
      const thirtySecs = 30.0 * 360 / 86400.0;
      if (ha > 0) {
        ha += thirtySecs;
        if (ha > 180) {
          ha -= 360;
        }
      } else {
        ha -= thirtySecs;
        if (ha < -180) {
          ha += 360;
        }
      }
    }
    String sign = ha < 0 ? "-" : "+";
    if (ha < 0) {
      ha = -ha;
    }
    int hours = (ha / 15.0).floor();
    double fracHours = ha / 15.0 - hours;
    int minutes = (fracHours * 60.0).floor();
    double fracMinutes = fracHours * 60.0 - minutes;
    int seconds = (fracMinutes * 60).floor();
    return short
        ? sprintf("%s%02dh%02dm", [sign, hours, minutes])
        : sprintf("%s%02dh%02dm%02ds", [sign, hours, minutes, seconds]);
  }

  // dec: -90..90.
  String formatDeclination(double dec, {bool short = false}) {
    if (preferences?.celestialCoordFormat ==
        cedar_rpc.CelestialCoordFormat.DECIMAL) {
      return sprintf("%.3f°", [dec]);
    }
    if (short) {
      // Round up or down to nearest minute.
      const thirtySecs = 30.0 / 3600.0;
      if (dec > 0) {
        dec += thirtySecs;
      } else {
        dec -= thirtySecs;
      }
    }
    String sign = dec < 0 ? "-" : "+";
    if (dec < 0) {
      dec = -dec;
    }
    int degrees = dec.floor();
    double fracDegrees = dec - degrees;
    int minutes = (fracDegrees * 60.0).floor();
    double fracMinutes = fracDegrees * 60.0 - minutes;
    int seconds = (fracMinutes * 60).floor();
    return short
        ? sprintf("%s%02d°%02d'", [sign, degrees, minutes])
        : sprintf("%s%02d°%02d'%02d''", [sign, degrees, minutes, seconds]);
  }

  String formatAltitude(double alt, {bool short = false}) {
    return short ? sprintf("%.1f°", [alt]) : sprintf("%.2f°", [alt]);
  }

  // 16-point compass direction for a given azimuth in degrees.
  String compassDirection(double az) {
    const points = [
      "N", "NNE", "NE", "ENE",
      "E", "ESE", "SE", "SSE",
      "S", "SSW", "SW", "WSW",
      "W", "WNW", "NW", "NNW",
    ];
    final normed = az % 360.0;
    final index = ((normed + 11.25) / 22.5).floor() % 16;
    return points[index];
  }

  String formatAzimuth(double az, {bool short = false}) {
    final dir = compassDirection(az);
    return short
        ? sprintf("%s %.1f°", [dir, az])
        : sprintf("%s %.2f°", [dir, az]);
  }

  bool get hasSolution => _hasSolution;
  bool get hasPlateSolution => _hasPlateSolution;
  bool get offerMap => _offerMap;
  bool get calibrating => _calibrating;
  double get calibrationProgress => _calibrationProgress;

  Color _solveColor() {
    return _hasPlateSolution
        ? Theme.of(context).colorScheme.primary
        : const Color(0xff606060);
  }

  Text solveText(String val, {double? size = 14, bool underline = false}) {
    final color = _solveColor();
    return Text(
      val,
      style: TextStyle(
          color: color,
          fontSize: size,
          decoration: underline ? TextDecoration.underline : null,
          decorationColor: underline ? color : null),
      textScaler: textScaler(context),
    );
  }

  List<Widget> _raDec(double panelScaleFactor) {
    final size = 11.0 * panelScaleFactor;
    return [
      Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [solveText("RA/Dec", size: size, underline: true)]),
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        solveText(formatRightAscension(solutionRA, short: true), size: size)
      ]),
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        solveText(formatDeclination(solutionDec, short: true), size: size)
      ]),
    ];
  }

  List<Widget> _azAlt(double panelScaleFactor) {
    final size = 10.0 * panelScaleFactor;
    return [
      Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [solveText("Az/Alt/HA", size: size, underline: true)]),
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        solveText(formatAzimuth(locationBasedInfo!.azimuth), size: size)
      ]),
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        solveText(formatAltitude(locationBasedInfo!.altitude), size: size)
      ]),
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        solveText(formatHourAngle(locationBasedInfo!.hourAngle, short: true),
            size: size)
      ]),
    ];
  }

  List<Widget> _coordInfo(double panelScaleFactor) {
    if (preferences?.celestialCoordChoice == "RA_DEC" ||
        preferences?.celestialCoordChoice == null ||
        locationBasedInfo == null) {
      return _raDec(panelScaleFactor);
    } else {
      return _azAlt(panelScaleFactor);
    }
  }

  List<Widget> _dataItems(BuildContext context, [Size? containerSize]) {
    final portrait = MediaQuery.of(context).orientation == Orientation.portrait;
    final textScale = textScaleFactor(context);
    final calculations = _getLayoutCalculations(textScale, containerSize);

    // Note that widgets are sized according to two factors. The first is
    // `textScale`, which is the user-chosen text size (small/medium/large). The
    // second scaling factor is `panelScaleFactor`, which adapts the widgets to
    // available space in the panel above (or to the left of) the main image.
    final panelScaleFactor = calculations['panelScaleFactor']!;
    final infoSize = kInfoTextSize * textScale;
    final bestBoresightDesignation =
        boresightCatalogEntry == null || _objectLabeling == null
            ? null
            : _objectLabeling!.bestDesignation(boresightCatalogEntry!.entry,
                boresightCatalogEntry!.dedupedEntries);

    // When goto is active, show movement instructions.
    if (_slewRequest != null) {
      final slew = _slewRequest!;
      final isAltAz = preferences?.mountType == cedar_rpc.MountType.ALT_AZ;

      return <Widget>[
        // Rotation axis guidance.
        RotatedBox(
            quarterTurns: portrait ? 3 : 0,
            child: _slewDirections.buildAxisGuidance(
              context,
              isAltAz ? "Az" : "RA",
              slew.offsetRotationAxis,
              isAltAz,
              true, // isRotationAxis
              panelScaleFactor,
              infoSize * panelScaleFactor,
            )),
        // Object label.
        RotatedBox(
            quarterTurns: portrait ? 3 : 0,
            child: _slewDirections.buildObjectLabel(
              context,
              slew.hasTarget() ? slew.target : null,
              slew.hasTargetAltAz() ? slew.targetAltAz : null,
              slew.targetCatalogEntry,
              panelScaleFactor,
              infoSize * panelScaleFactor,
              formatRightAscension,
              formatDeclination,
              formatAltitude,
              formatAzimuth,
            )),
        // Tilt axis guidance.
        RotatedBox(
            quarterTurns: portrait ? 3 : 0,
            child: _slewDirections.buildAxisGuidance(
              context,
              isAltAz ? "Alt" : "Dec",
              slew.offsetTiltAxis,
              isAltAz,
              false, // isRotationAxis
              panelScaleFactor,
              infoSize * panelScaleFactor,
            )),
      ];
    }

    return <Widget>[
      if (_drawCatalogEntries != null && !_setupMode) ...[
      RotatedBox(
          quarterTurns: portrait ? 3 : 0,
          child: SizedBox(
              width: infoSize * panelScaleFactor,
              height: infoSize * panelScaleFactor,
              child: Center(
                      child: boresightCatalogEntryInFov &&
                              bestBoresightDesignation != null
                          ? GestureDetector(
                              onTap: _objectInfoDialog == null ? null : () {
                                _objectInfoDialog!(this, context,
                                    SelectedCatalogEntry(
                                      entry: boresightCatalogEntry!.entry,
                                      dedupedEntries: boresightCatalogEntry!.dedupedEntries,
                                      altitude: boresightCatalogEntry!.hasAltitude() ? boresightCatalogEntry!.altitude : null,
                                      azimuth: boresightCatalogEntry!.hasAzimuth() ? boresightCatalogEntry!.azimuth : null,
                                    ),
                                    preferredCatalogs: preferredCatalogs);
                              },
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    solveText(
                                        _objectLabeling!
                                            .labelForEntry(bestBoresightDesignation),
                                        size: 11 * panelScaleFactor),
                                    if (_objectLabeling!
                                        .commonNameForEntry(bestBoresightDesignation)
                                        .isNotEmpty)
                                    SizedBox(
                                        width: infoSize * panelScaleFactor,
                                        child: Text(
                                            _objectLabeling!.commonNameForEntry(
                                                bestBoresightDesignation),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                                color: _solveColor(),
                                                fontSize: 10 * panelScaleFactor),
                                            textScaler: textScaler(context))),
                                    solveText(boresightCatalogEntry!.entry.objectType.label,
                                              size: 10 * panelScaleFactor),
                                    if (boresightCatalogEntry!.entry.hasMagnitude())
                                      solveText(
                                          sprintf("mag %.2f", [boresightCatalogEntry!.entry.magnitude]),
                                          size: 10 * panelScaleFactor),
                                    if (boresightCatalogEntry!.entry.angularSize.isNotEmpty)
                                      solveText(
                                          "${boresightCatalogEntry!.entry.angularSize}′",
                                          size: 10 * panelScaleFactor),
                                  ],
                                ),
                              ),
                            )
                          : (boresightConstellation != null
                              ? FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: solveText(boresightConstellation!.name,
                                      size: 11 * panelScaleFactor),
                                )
                              : null),
                    ))),
      ],
      if (!_setupMode) ...[
        RotatedBox(
            quarterTurns: portrait ? 3 : 0,
            child: SizedBox(
                width: infoSize * panelScaleFactor,
                height: infoSize * panelScaleFactor,
                child: GestureDetector(
                  onTap: () {
                    skyCoordsDialog(this, context);
                  },
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    // RA/Dec, Alt/Az, etc.
                    children: _coordInfo(panelScaleFactor),
                  ),
                ))),
      ],
    ];
  }

  Widget _loadImage() {
    return dart_widgets.Image.memory(_imageBytes, gaplessPlayback: true);
  }

  // Use a generous hit tolerance, otherwise it is difficult to tap on a sky
  // object. There can be multiple objects within this tolerance; we take care
  // to return the closest one.
  static const int hitTolerance = 50;

  Widget _mainImage() {
    return ClipRect(
        child: CustomPaint(
            foregroundPainter: _MainImagePainter(this, context),
            child: GestureDetector(
              child: _loadImage(),
              onTapDown: (TapDownDetails details) {
                final displayScale = _getDisplayScale();
                Offset localPosition = Offset(
                    details.localPosition.dx * _binFactor / displayScale,
                    details.localPosition.dy * _binFactor / displayScale);

                if (_setupMode) {
                  if (_focusAid && _daylightMode) {
                    // Daylight focus mode - designate focus region.
                    _designateDaylightFocusRegion(localPosition);
                  } else if (!_focusAid) {
                    // Align mode.
                    if (_daylightMode) {
                      _designateBoresight(localPosition);
                      _alignTargetTapped = true;
                      _wantAlignFeedback = true;
                    } else {
                      var star = _findStarHit(localPosition, hitTolerance);
                      if (star != null) {
                        _designatedTapPosition = localPosition;
                        _designateBoresight(Offset(
                          star.centroidPosition.x,
                          star.centroidPosition.y,
                        ));
                        _alignTargetTapped = true;
                        _wantAlignFeedback = true;

                        // Show snackbar with object name if available.
                        final objectName = _getCatalogEntryNameForStar(
                            star.centroidPosition);
                        final message =
                            objectName != null && objectName.isNotEmpty
                                ? 'Alignment target: $objectName'
                                : 'Alignment target selected';
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(message),
                          ),
                        );
                      }
                    }
                  }
                } else {
                  // Aim mode.
                  if (_objectInfoDialog != null && _slewRequest == null) {
                    var hit = _findObjectHit(localPosition, hitTolerance);
                    if (hit != null) {
                      final (object, isUnlabeled) = hit;
                      var selEntry = SelectedCatalogEntry(
                        entry: object.entry,
                        dedupedEntries: object.dedupedEntries,
                        altitude: object.hasAltitude() ? object.altitude : null,
                        azimuth: object.hasAzimuth() ? object.azimuth : null,
                      );
                      _objectInfoDialog!(this, context, selEntry,
                          preferredCatalogs: preferredCatalogs,
                          dedupedEntriesMayBeIncomplete: isUnlabeled);
                    }
                  }
                }
              },
            )));
  }

  // Returns the eligible alignment target stars: up to numTargets brightest,
  // none fainter than a number of magnitudes below the brightest, but always
  // including stars brighter than brightMagnitudeThreshold.
  List<StarCentroid> _alignmentTargetStars() {
    if (_stars.isEmpty) {
       return [];
    }
    const numTargets = 3;
    const maxAlignBrightnessRatio = 2.5 * 2.5; // Two magnitudes.
    const brightMagnitudeThreshold = 2.0;
    final brightest = _stars[0].brightness;
    final faintLimit = brightest / maxAlignBrightnessRatio;

    final result = <StarCentroid>[];
    for (var star in _stars) {
      final withinRatio = star.brightness >= faintLimit;
      final catalogBright =
          star.hasMagnitude() && star.magnitude <= brightMagnitudeThreshold;
      if (!withinRatio && !catalogBright) {
        break;
      }
      result.add(star);
      if (result.length >= numTargets) {
        break;
      }
    }
    return result;
  }

  StarCentroid? _findStarHit(Offset tapPosition, int tolerance) {
    StarCentroid? closest;
    double closestDistance = 0;
    for (var star in _alignmentTargetStars()) {
      Offset imagePos =
          Offset(star.centroidPosition.x, star.centroidPosition.y);
      var distance = (imagePos - tapPosition).distance;
      if (closest == null || distance < closestDistance) {
        closest = star;
        closestDistance = distance;
      }
    }
    if (closest != null && closestDistance < tolerance * _binFactor) {
      return closest;
    }
    return null;
  }

  String? _getCatalogEntryNameForStar(cedar_rpc.ImageCoord starPos) {
    for (var catEntry in _labeledFovCatalogEntries) {
      // Check if catalog entry is near the star position
      final distanceSq = (catEntry.imagePos.x - starPos.x) *
              (catEntry.imagePos.x - starPos.x) +
          (catEntry.imagePos.y - starPos.y) * (catEntry.imagePos.y - starPos.y);
      if (distanceSq < 4 && _objectLabeling != null) {
        // Within ~2 pixels
        return _objectLabeling!.labelForEntry(_objectLabeling!
            .bestDesignation(catEntry.entry, catEntry.dedupedEntries));
      }
    }
    return null;
  }

  // Returns the tapped entry, if any, together with whether it came from
  // the unlabeled/decrowded list -- such an entry's dedupedEntries is
  // always empty server-side (a decrowded object is represented as a bare
  // CatalogEntry, which has no field to carry alternate designations), so
  // callers may need to re-query for the full designation set.
  (cedar_rpc.FovCatalogEntry, bool isUnlabeled)? _findObjectHit(
      Offset tapPosition, int tolerance) {
    cedar_rpc.FovCatalogEntry? closest;
    bool closestIsUnlabeled = false;
    double closestDistance = 0;

    for (var entry in _labeledFovCatalogEntries) {
      Offset imagePos = Offset(entry.imagePos.x, entry.imagePos.y);
      var distance = (imagePos - tapPosition).distance;
      if (closest == null || distance < closestDistance) {
        closest = entry;
        closestIsUnlabeled = false;
        closestDistance = distance;
      }
    }
    for (var entry in _unlabeledFovCatalogEntries) {
      Offset imagePos = Offset(entry.imagePos.x, entry.imagePos.y);
      var distance = (imagePos - tapPosition).distance;
      if (closest == null || distance < closestDistance) {
        closest = entry;
        closestIsUnlabeled = true;
        closestDistance = distance;
      }
    }
    if (closest != null && closestDistance < tolerance * _binFactor) {
      return (closest, closestIsUnlabeled);
    }
    return null;
  }

  Widget _pacifier(BuildContext context, bool calibrating) {
    return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          if (calibrating) ...[
            Text("Calibrating",
                textScaler: textScaler(context),
                style: TextStyle(
                    fontSize: 20,
                    backgroundColor: Colors.black,
                    color: Theme.of(context).colorScheme.primary)),
          ],
          const SizedBox(height: 15),
          CircularProgressIndicator(
              value: calibrating ? _calibrationProgress : null,
              color: Theme.of(context).colorScheme.primary),
          const SizedBox(height: 15),
          if (calibrating) ...[
            TextButton(
              onPressed: () {
                _cancelCalibration();
              },
              style: TextButton.styleFrom(
                  backgroundColor: Colors.black,
                  foregroundColor: Theme.of(context).colorScheme.primary),
              child: _scaledText("Cancel"),
            ),
          ],
        ]);
  }

  Widget _imageStack(BuildContext context) {
    Widget? overlayWidget;
    // Scale the overlay size with the display scale
    final displayScale = _getDisplayScale();

    if (_setupMode &&
        _focusAid &&
        _daylightMode &&
        _daylightFocusZoomImageBytes != null) {
      final overlaySize = (_imageRegion.height / 4) * displayScale;
      overlayWidget = dart_widgets.Image.memory(_daylightFocusZoomImageBytes!,
          height: overlaySize,
          width: overlaySize,
          fit: BoxFit.fill,
          gaplessPlayback: true);
    } else if (_setupMode && _focusAid && _centerPeakImageBytes != null) {
      final overlaySize = (_imageRegion.height / 4) * displayScale;
      overlayWidget = dart_widgets.Image.memory(_centerPeakImageBytes!,
          height: overlaySize,
          width: overlaySize,
          fit: BoxFit.fill,
          gaplessPlayback: true);
    } else if (!_setupMode && _boresightImageBytes != null) {
      final overlaySize = (_imageRegion.height / 3) * displayScale;
      var overlayImage = dart_widgets.Image.memory(_boresightImageBytes!,
          width: overlaySize,
          height: overlaySize,
          fit: BoxFit.fill,
          gaplessPlayback: true);
      overlayWidget = ClipRect(
          child: CustomPaint(
              foregroundPainter: _OverlayImagePainter(this, context,
                  overlaySize / _boresightImageHeight, _binFactor),
              child: overlayImage));
    }
    final portrait =
        MediaQuery.of(context).orientation == Orientation.portrait;
    final cx = _imageRegion.width / 2;
    final cy = _imageRegion.height / 2;
    final boresightInRight = _boresightPosition.dx > cx;
    final boresightInTop = _boresightPosition.dy < cy;
    Alignment boresightAlignment;
    if (portrait) {
      // Default: topRight. Move to topLeft if boresight is in top-right quadrant.
      boresightAlignment = (boresightInRight && boresightInTop)
          ? Alignment.topLeft
          : Alignment.topRight;
    } else {
      // Default: topLeft. Move to bottomLeft if boresight is in top-left quadrant.
      boresightAlignment = (!boresightInRight && boresightInTop)
          ? Alignment.bottomLeft
          : Alignment.topLeft;
    }
    return Stack(alignment: Alignment.bottomRight, children: <Widget>[
      _prevFrameId != null
          ? _mainImage()
          : const SizedBox(width: 500, height: 500),
      if (_prevFrameId != null && overlayWidget != null) ...[
        Align(
          alignment: !_setupMode && _boresightImageBytes != null
              ? boresightAlignment
              : Alignment.bottomRight,
          child: Container(
              decoration: BoxDecoration(
                  border: Border.all(
                      width: 0.5, color: Theme.of(context).colorScheme.primary)),
              child: overlayWidget),
        ),
      ],
      if (_calibrating || _transitionToSetup) ...[
        Positioned.fill(
            child: Align(
                alignment: Alignment.center,
                child: _pacifier(context, _calibrating))),
      ],
    ]);
  }

  int _getCurrentTextSizeIndex() {
    if (preferences == null) {
      return 0;
    }
    return _pendingTextSizeIndex ?? preferences!.textSizeIndex;
  }

  void _setTextSizeIndex(int textSizeIndex) {
    textSizeIndex = math.min(textSizeIndex, 1);
    textSizeIndex = math.max(textSizeIndex, -1);
    if (preferences == null || _getCurrentTextSizeIndex() == textSizeIndex) {
      return;
    }
    // Apply locally right away so the pinch gives immediate feedback; the
    // pending value keeps incoming frame responses from reverting it until the
    // server has accepted the change.
    _pendingTextSizeIndex = textSizeIndex;
    Provider.of<SettingsModel>(context, listen: false)
        .updateTextSize(textSizeIndex);
    setState(() {});
    // Debounce: pinch gestures fire onScaleUpdate continuously, so wait until
    // the gesture settles before sending the RPC.
    _textSizeDebounceTimer?.cancel();
    _textSizeDebounceTimer = Timer(const Duration(milliseconds: 300), () async {
      var prefs = cedar_rpc.Preferences();
      prefs.textSizeIndex = textSizeIndex;
      await updatePreferences(prefs);
      if (_pendingTextSizeIndex == textSizeIndex) {
        _pendingTextSizeIndex = null;
      }
    });
  }

  int _initialTextSizeIndex = 0;
  int? _pendingTextSizeIndex;
  Timer? _textSizeDebounceTimer;

  // Helper method to calculate display scale and image size
  Map<String, double> _getLayoutCalculations(double textScale,
      [Size? containerSize]) {
    final constraints = containerSize ?? MediaQuery.of(context).size;
    final portrait = MediaQuery.of(context).orientation == Orientation.portrait;

    // Calculate layout dimensions
    const minPanelWidth = 120.0;
    final longDimension = portrait ? constraints.height : constraints.width;
    final shortDimension = portrait ? constraints.width : constraints.height;
    const spacingWidth = 0.0;

    // Determine the natural/preferred image size using actual image dimensions
    final actualImageHeight = _imageRegion.height;
    final naturalImageSize = math.min(shortDimension, actualImageHeight);

    // Calculate what we'd need for natural size + minimum panels
    final naturalLayoutWidth =
        naturalImageSize + 2 * minPanelWidth + spacingWidth;

    final double actualImageSize;
    final double panelWidth;

    if (longDimension >= naturalLayoutWidth) {
      // We have plenty of space - use natural image size and let panels expand
      actualImageSize = naturalImageSize;
      // Calculate how much extra space we have and distribute it to panels
      final extraSpace = longDimension - naturalLayoutWidth;
      panelWidth = minPanelWidth + (extraSpace / 2);
    } else {
      // Space is constrained - calculate based on available space
      final remainingWidth = longDimension - naturalImageSize - spacingWidth;
      const minPanelsWidth = 2 * minPanelWidth;
      if (remainingWidth >= minPanelsWidth) {
        // We can fit minimum panels with natural image size
        actualImageSize = naturalImageSize;
        panelWidth = remainingWidth / 2;
      } else {
        // Must shrink image to fit minimum panels
        actualImageSize =
            math.max(50.0, longDimension - minPanelsWidth - spacingWidth);
        panelWidth = minPanelWidth;
      }
    }

    final displayScale = actualImageSize / _imageRegion.width;

    final infoSize = kInfoTextSize * textScale;
    // Sized for the goto layout (RA + object label + Dec), which is the largest.
    final mainDimensionBasedScale = shortDimension / (3.0 * infoSize);
    final crossDimensionBasedScale = panelWidth / infoSize;
    final panelScaleFactor = math
        .min(mainDimensionBasedScale, crossDimensionBasedScale)
        .clamp(0.5, 1.2);

    return {
      'actualImageSize': actualImageSize,
      'panelWidth': panelWidth,
      'displayScale': displayScale,
      'panelScaleFactor': panelScaleFactor,
    };
  }

  double _getDisplayScale([Size? containerSize]) {
    return _getLayoutCalculations(textScaleFactor(context), containerSize)['displayScale']!;
  }

  Widget _orientationLayout(BuildContext context, [Size? containerSize]) {
    final portrait = MediaQuery.of(context).orientation == Orientation.portrait;

    // Watch SettingsModel for preference/operation-settings changes and
    // propagate diffs to the server. Doing this here (rather than inside
    // ControlsWidget) keeps the layout column free of Consumer overhead.
    final settingsModel = Provider.of<SettingsModel>(context);
    final newPrefs = settingsModel.preferencesProto;
    final prefsDiff = newPrefs.deepCopy();
    if (preferences != null && diffPreferences(preferences!, prefsDiff)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        updatePreferences(prefsDiff);
      });
      if (prefsDiff.hasHideAppBar()) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          prefsDiff.hideAppBar ? goFullScreen() : cancelFullScreen();
        });
      }
      if (prefsDiff.hasScreenAlwaysOn()) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          setWakeLock(prefsDiff.screenAlwaysOn);
        });
      }
    }
    final newOpSettings = settingsModel.opSettingsProto;
    final opSettingsDiff = newOpSettings.deepCopy();
    if (diffOperationSettings(operationSettings, opSettingsDiff)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        updateOperationSettings(opSettingsDiff);
      });
    }

    final controls = _buildControlsWidget(containerSize);

    final String product = _productName;
    final bool isHopper = product == "Hopper";

    final isFocusMode = _setupMode && _focusAid && !_skipFocusActive;
    final isAutoCalibrating = _setupMode && _focusAid && _skipFocusActive;

    final isAlignMode = _setupMode && !_focusAid;

    final data = isAutoCalibrating
        ? RotatedBox(
            quarterTurns: portrait ? 3 : 0,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  "Auto-calibrating $product",
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  textScaler: textScaler(context),
                ),
                const SizedBox(height: 12),
                Text(
                  "Tap Exit to stop and\nadjust focus manually",
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  textScaler: textScaler(context),
                ),
              ],
            ),
          )
        : isFocusMode
            ? GestureDetector(
                onTap: () {
                  setState(() {
                    // Transition to align mode (same as Done button in focus
                    // screen).
                    _alignTargetTapped = false;
                    if (!_setupMode) {
                      _transitionToSetup = true;
                    }
                  });
                  _setOperatingMode(/*setupMode=*/ true, /*focusAid=*/ false);
                },
                child: RotatedBox(
                  quarterTurns: portrait ? 3 : 0,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        isHopper
                            ? "Hopper is pre-focused"
                            : "Focus your $product",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 14,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                        textScaler: textScaler(context),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        "You can tap Done to\nproceed to alignment",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                        textScaler: textScaler(context),
                      ),
                    ],
                  ),
                ),
              )
            : isAlignMode
                ? RotatedBox(
                    quarterTurns: portrait ? 3 : 0,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          "Set $product alignment",
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          textScaler: textScaler(context),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _daylightMode
                              ? "1. Point your scope at a distant object"
                              : "1. Point your scope at a bright star\n2. Center in eyepiece",
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 11,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          textScaler: textScaler(context),
                        ),
                      ],
                    ),
                  )
                : Column(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: _dataItems(context, containerSize));

    return GestureDetector(
        // On Android, sometimes the system and navigation bars become visible.
        // Kludge long-press to re-assert our desired screen mode.
        onLongPress: () {
          bool hideAppBar = Provider.of<SettingsModel>(context, listen: false)
              .preferencesProto
              .hideAppBar;
          if (hideAppBar) {
            goFullScreen();
          } else {
            cancelFullScreen();
          }
        },
        onScaleStart: (details) {
          _initialTextSizeIndex = _getCurrentTextSizeIndex();
        },
        onScaleUpdate: (details) {
          final scale = details.scale;
          // Sizes are clamped to three levels, so two steps are only reachable
          // (and only needed) when starting from an end of the range.
          if (scale > 1.5) {
            _setTextSizeIndex(_initialTextSizeIndex + 2);
          } else if (scale > 1.15) {
            _setTextSizeIndex(_initialTextSizeIndex + 1);
          } else if (scale < 0.66) {
            _setTextSizeIndex(_initialTextSizeIndex - 2);
          } else if (scale < 0.87) {
            _setTextSizeIndex(_initialTextSizeIndex - 1);
          } else {
            _setTextSizeIndex(_initialTextSizeIndex);
          }
        },
        child: RotatedBox(
          quarterTurns: portrait ? 1 : 0,
          child: Builder(
            builder: (context) {
              // Get layout calculations
              final calculations = _getLayoutCalculations(textScaleFactor(context), containerSize);
              final actualImageSize = calculations['actualImageSize']!;
              final panelWidth = calculations['panelWidth']!;

              // Account for camera cutout in landscape by adding safe area
              // inset to the affected panel's padding.
              final safePadding = MediaQuery.of(context).padding;
              final leftPadding = portrait ? 5.0 : 5.0 + safePadding.left;
              final rightPadding = portrait ? 5.0 : 5.0 + safePadding.right;

              return Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: <Widget>[
                    // Left panel
                    SizedBox(
                      width: panelWidth,
                      child: Container(
                        padding: EdgeInsets.only(left: leftPadding, right: 5),
                        child: Center(
                          child: (portrait || _rightHanded) ? data : controls,
                        ),
                      ),
                    ),
                    // Center image
                    Transform.rotate(
                      angle: portrait ? -math.pi / 2 : 0,
                      child: SizedBox(
                        width: actualImageSize,
                        height: actualImageSize,
                        child: _imageStack(context),
                      ),
                    ),
                    // Right panel
                    SizedBox(
                      width: panelWidth,
                      child: Container(
                        padding: EdgeInsets.only(left: 5, right: rightPadding),
                        child: Center(
                          child: (portrait || _rightHanded) ? controls : data,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ));
  }

  final _scaffoldKey = GlobalKey<ScaffoldState>();

  void closeDrawer() {
    _scaffoldKey.currentState?.closeDrawer();
    _scaffoldKey.currentState?.closeEndDrawer();
  }

  void openDrawer() {
    if (_rightHanded) {
      _scaffoldKey.currentState?.openEndDrawer();
    } else {
      _scaffoldKey.currentState?.openDrawer();
    }
  }

  Widget _drawer() {
    return CedarDrawer(
      controller: CedarDrawerController(
        setupMode: _setupMode,
        focusAid: _focusAid,
        offerMap: _offerMap,
        mapPosition: _mapPosition,
        advanced: advanced,
        expert: expert,
        demoMode: _demoMode,
        demoFiles: _demoFiles,
        systemMenuExpanded: _systemMenuExpanded,
        connectionMenuExpanded: _connectionMenuExpanded,
        demoFile: _demoFile,
        isDIY: isDIY,
        badServerState: !healthy,
        updaterInfo: _updaterInfo,
        updateServiceAvailable: updateServiceAvailable,
        wifiAccessPointDialog: _wifiAccessPointDialog,
        skipFocus: preferences?.skipFocus ?? false,
        skipAlignment: preferences?.skipAlignment ?? false,
        productName: _productName,
        setOperatingMode: (setupMode, focusAid) {
          if (!_setupMode && setupMode) {
            setState(() {
              _transitionToSetup = true;
            });
          }
          if (setupMode && focusAid) {
            // Focus mode specific setup
            setState(() {
              _alignTargetTapped = false;
            });
          } else if (setupMode && !focusAid) {
            // Align mode specific setup
            setState(() {
              _alignTargetTapped = false;
            });
          }
          _setOperatingMode(setupMode, focusAid);
        },
        setDemoImage: (imageFile) {
          setState(() {
            _demoFile = imageFile;
            _demoMode = imageFile.isNotEmpty;
          });
          _setDemoImage(imageFile);
        },
        saveImage: _saveImage,
        getServerLogs: _getServerLogs,
        appLogCallbacks: _appLogCallbacks,
        crashServer: _crashServer,
        restartCedarServer: _restartCedarServer,
        initiateAction: initiateAction,
        resumeLastWifiMode: resumeLastWifiMode,
        updatePreferences: updatePreferences,
        setAdvanced: (value) {
          setState(() {
            advanced = value;
          });
          var settingsModel =
              Provider.of<SettingsModel>(context, listen: false);
          settingsModel.preferencesProto.advanced = value;
          var prefs = cedar_rpc.Preferences();
          prefs.advanced = value;
          updatePreferences(prefs);
        },
        setExpert: (value) {
          setState(() {
            expert = value;
          });
        },
        setDemoMode: (value) {
          setState(() {
            _demoMode = value;
            if (value && _demoFile.isNotEmpty) {
              // Turn on demo mode with current file
              _setDemoImage(_demoFile);
            } else {
              // Turn off demo mode
              _setDemoImage("");
            }
          });
        },
        setSystemMenuExpanded: (value) {
          setState(() {
            _systemMenuExpanded = value;
          });
        },
        setConnectionMenuExpanded: (value) {
          setState(() {
            _connectionMenuExpanded = value;
          });
        },
        onStateChanged: () => setState(() {}),
        closeDrawer: closeDrawer,
        context: context,
        homePageState: this,
        onGotoRaDec: _gotoRaDecDialog == null ? null : () {
          _gotoRaDecDialog!(this, context);
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_isPipMode) {
      return GuidanceDisplay();
    }

    // This method is rerun every time setState() is called.
    // Clear paintPending here so that if we return an interstitial dialog
    // (which doesn't render _MainImagePainter), the poll loop isn't blocked.
    _paintPending = false;
    bool hideAppBar = Provider.of<SettingsModel>(context, listen: false)
        .preferencesProto
        .hideAppBar;
    final String product = _productName;

    final bool calibrationFailurePending =
        _showTooFewStars || _showBrightSky || _showSolverFailed;

    if (_showTooFewStars) {
      _showTooFewStars = false;
      String action = product == "Hopper"
          ? " and verify the lens cap is open"
          : ", verify the lens cap is open, and check focus";
      SchedulerBinding.instance.addPostFrameCallback((_) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 10),
            content: Text(
              "Calibration of $product failed because too few stars are visible.\n"
              "Please point $product at stars$action.",
            ),
          ),
        );
      });
    }
    if (_showBrightSky) {
      _showBrightSky = false;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              "Calibration of $product failed because the sky is too bright.",
            ),
          ),
        );
      });
    }
    if (_showSolverFailed) {
      _showSolverFailed = false;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              "Calibration of $product failed because the star field is not recognized.",
            ),
          ),
        );
      });
    }

    if (!calibrationFailurePending && _showWelcome && !_dontShowWelcome) {
      return interstitialDialog(
        "Welcome to Cedar Aim!\nThe next few screens will walk you through "
        "setting up your $product.",
        context,
        onConfirm: () {
          setState(() {
            _showedWelcome = true;
            _showWelcome = false;
          });
        },
        onDontShowAgainChanged: (value) async {
          var prefs = cedar_rpc.Preferences();
          if (value) {
            prefs.dontShowItems.add('welcome');
          }
          await updatePreferences(prefs);
        },
      );
    }
    if (!calibrationFailurePending && _showFocusIntro && _focusAid && _setupMode) {
      return interstitialDialog(
        product == "Hopper"
            ? "We will verify the focus of your $product, which was set "
                "at the factory and should not need adjustment.\n"
                "Please point your scope "
                "towards some stars. At the next screen, one of the stars "
                "will be magnified; it should be round and compact.\n"
                "You can select 'Day' to check focus using a daylight scene."
            : "We will check and adjust the focusing of your $product.\nPlease point "
                "your scope towards some stars. "
                "At the next screen, adjust the $product lens to make "
                "the highlighted star image as compact as possible.\n"
                "You can select 'Day' to adjust focus using a daylight scene.",
        context,
        onConfirm: () {
          setState(() {
            _showFocusIntro = false;
          });
        },
        onDontShowAgainChanged: (value) async {
          var prefs = cedar_rpc.Preferences();
          if (value) {
            prefs.dontShowItems.add('focus_intro');
          }
          await updatePreferences(prefs);
        },
      );
    }
    if (!calibrationFailurePending && _showAlignIntro && !_focusAid && _setupMode) {
      return interstitialDialog(
        "We will set the alignment of your $product "
        "relative to your telescope.\nStart by pointing your scope at "
        "any bright star or planet, preferably one that is the brightest in "
        "its area of the sky. Then, follow the prompt on the next screen.\n"
        "You can select 'Day' to set alignment using a daylight scene.",
        context,
        onConfirm: () {
          setState(() {
            _showAlignIntro = false;
          });
        },
        onDontShowAgainChanged: (value) async {
          var prefs = cedar_rpc.Preferences();
          if (value) {
            prefs.dontShowItems.add('align_intro');
          }
          await updatePreferences(prefs);
        },
      );
    }
    if (_showSetupFinished) {
      String useCatalog = product == "Hopper"
          ? "\nUse the 'Catalog' button to access the Cedar Sky database"
              " of celestial objects."
          : "";
      return interstitialDialog(
        "All set!\nYour $product is ready to help you explore the night sky "
        "with your telescope.$useCatalog",
        context,
        onConfirm: () {
          setState(() {
            _showSetupFinished = false;
          });
        },
        onDontShowAgainChanged: (value) async {
          var prefs = cedar_rpc.Preferences();
          if (value) {
            prefs.dontShowItems.add('setup_finished');
          }
          await updatePreferences(prefs);
        },
      );
    }

    return Scaffold(
      key: _scaffoldKey,
      appBar: hideAppBar
          ? null
          : AppBar(
              title: Text(widget.title),
              foregroundColor: Theme.of(context).colorScheme.primary,
              actions: [_fullscreenButton()],
            ),
      onDrawerChanged: _handleDrawerChanged,
      onEndDrawerChanged: _handleDrawerChanged,
      body: DefaultTextStyle.merge(
          style: const TextStyle(fontFamilyFallback: ["Roboto"]),
          child: hideAppBar
              ? LayoutBuilder(
                  builder: (context, constraints) {
                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        healthy
                            ? _orientationLayout(
                                context,
                                Size(constraints.maxWidth,
                                    constraints.maxHeight))
                            : _badServerState(),
                        // Menu icon positioned at top when in fullscreen mode.
                        Positioned(
                          left: _rightHanded ? null : 0,
                          right: _rightHanded ? 0 : null,
                          top: 0,
                          child: SafeArea(
                            right: _rightHanded,
                            left: !_rightHanded,
                            top: true,
                            bottom: false,
                            child: IconButton(
                              icon: const Icon(Icons.menu),
                              onPressed: openDrawer,
                            ),
                          ),
                        ),
                        // Fullscreen button positioned opposite the menu icon.
                        Positioned(
                          left: _rightHanded ? 0 : null,
                          right: _rightHanded ? null : 0,
                          top: 0,
                          child: SafeArea(
                            left: _rightHanded,
                            right: !_rightHanded,
                            top: true,
                            bottom: false,
                            child: _fullscreenButton(),
                          ),
                        ),
                      ],
                    );
                  },
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    return healthy
                        ? _orientationLayout(context,
                            Size(constraints.maxWidth, constraints.maxHeight))
                        : _badServerState();
                  },
                )),
      drawer: _drawer(),
      endDrawer: _drawer(),
      drawerEdgeDragWidth: 100,
    );
  }

  void _handleDrawerChanged(bool isOpened) {
    // Prevent jank in demo mode image file selector.
    _inhibitRefresh = isOpened;
  }

  Widget _badServerState() {
    // If server is connected but camera is not detected.
    if (_serverConnected) {
      Color color = Theme.of(context).colorScheme.primary;
      return Material(
        color: Colors.black54,
        child: Center(
          child: Container(
            margin: const EdgeInsets.all(40),
            padding: const EdgeInsets.fromLTRB(10, 5, 10, 10),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: color),
                bottom: BorderSide(color: color),
                left: BorderSide(color: color),
                right: BorderSide(color: color),
              ),
              color: Colors.black,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(
                  maxLines: 10,
                  style: TextStyle(
                    fontSize: 20,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  "Cedar could not detect a camera. "
                  "Please check the camera connection."),
            ]),
          ),
        ),
      );
    }

    // Server not connected - give some time for an initial connection to
    // succeed.
    final elapsed = DateTime.now().difference(_startTime);
    if (elapsed.inMilliseconds < 5000) {
      return const Center(child: CircularProgressIndicator());
    }

    // Show unified connection recovery dialog.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _showConnectionRecoveryDialog();
    });
    return Center(
      child: Text(
        'Reconnecting to $_productName...',
        textScaler: textScaler(context),
        style: TextStyle(color: Theme.of(context).colorScheme.primary),
      ),
    );
  }

  /// Reset the connection retry timer. Called when a new device is selected.
  void resetConnectionTimer() {
    setState(() {
      _startTime = DateTime.now();
    });
  }

  Future<void> _selectDevice(CedarDevice device) async {
    resetConnectionTimer();
  }


  Future<void> _showConnectionRecoveryDialog() async {
    // Prevent showing multiple dialogs.
    if (_connectionDialogShowing) {
      return;
    }
    // Suppress while a WiFi-mode transition's guidance owns the screen. This
    // is re-driven on every rebuild while disconnected, so it reappears once
    // the guidance is dismissed (if the connection is still down).
    if (wifiTransitionInProgress) {
      return;
    }
    _connectionDialogShowing = true;

    try {
      List<CedarDevice>? deviceList;
      if (isAndroid()) {
        deviceList = await getBluetoothDevices();
      }

      final title = everConnected
          ? "Connection to $_productName lost"
          : "Connect to $_productName";

      if (!mounted) {
        return;
      }

      // Re-check reachability fresh rather than trusting the snapshot taken
      // at app startup, which can easily be stale by the time this dialog
      // shows (e.g. the Updater wasn't reachable yet at startup but is now).
      final updateServiceAvailable = _updaterInfo?.checkUpdateServiceAvailable != null
          ? await _updaterInfo!.checkUpdateServiceAvailable!()
          : _updateServiceAvailable;

      if (!mounted) {
        return;
      }

      await showConnectionRecoveryDialog(
        context: context,
        config: ConnectionRecoveryConfig(
          productName: _productName,
          title: title,
          everConnected: everConnected,
          devices: deviceList,
          onDeviceSelected: (device) {
            _selectDevice(device);
          },
          refreshDevices: isAndroid() ? () => getBluetoothDevices() : null,
          errorMessage: _lastConnectionError,
          onWifiRequested: () async {
            // "Use WiFi" resumes the device's last WiFi mode (AP or client).
            await resumeLastWifiMode();
          },
          extraActionLabel: _updaterInfo != null && updateServiceAvailable
              ? 'Update $_productName'
              : null,
          extraActionIcon: _updaterInfo != null && updateServiceAvailable
              ? Icons.system_update
              : null,
          onExtraAction: _updaterInfo != null && updateServiceAvailable
              ? () async {
                  if (mounted) {
                    _updaterInfo!.updateServerSoftwareDialogFunction(
                        this, context);
                  }
                }
              : null,
        ),
      );
    } finally {
      _connectionDialogShowing = false;
    }
  }
} // MyHomePageState
