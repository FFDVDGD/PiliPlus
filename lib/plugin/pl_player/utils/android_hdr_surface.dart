import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:synchronized/synchronized.dart';

enum _RenderMode { none, texture, hdrSurface }

/// Hybrid Android video controller that automatically switches between:
/// - Standard Flutter [Texture] (`SurfaceTexture` via `media_kit_video` +
///   `--vo=gpu`) for SDR streams, mirror flips, Anime4K shaders, or codec
///   fallbacks (identical to stock PiliPlus behavior);
/// - Native Android `SurfaceView` (`PlatformView` Hybrid Composition +
///   `--vo=mediacodec_embed` + `--hwdec=mediacodec`) for zero-copy HDR / HLG /
///   Dolby Vision passthrough.
class AndroidSurfaceVideoController extends PlatformVideoController {
  static const String viewType = 'com.example.piliplus/hdr_video_surface';
  static const _channel = MethodChannel('com.example.piliplus/hdr_video');
  static const _syncChannel = MethodChannel(
    'com.example.piliplus/hdr_video_sync',
  );
  static const _mediaKitVideoChannel = MethodChannel(
    'com.alexmercerind/media_kit_video',
  );

  static final _controllers = HashMap<int, AndroidSurfaceVideoController>();
  static bool _channelInitialized = false;

  /// Reactive switch indicating whether the widget should mount the native HDR
  /// `SurfaceView` (`true`) or the standard Flutter `Texture` (`false`).
  final ValueNotifier<bool> useHdrSurface = ValueNotifier<bool>(false);

  final _lock = Lock();
  final String _fallbackHwdec;

  _RenderMode _activeMode = _RenderMode.none;

  // Native SurfaceView state (HDR passthrough mode)
  int? _activeViewId;
  int? _surfaceWid;
  int _surfaceW = 0;
  int _surfaceH = 0;

  // SurfaceTexture state (standard SDR / fallback mode)
  bool _textureOutputCreated = false;
  int? _textureWid;
  int _textureSizedW = 0;
  int _textureSizedH = 0;

  // Media / fallback state
  bool _mediaLoaded = false;
  bool _hintIsHdr = false;
  bool _isHdrContent = false;
  bool _shaderGpuFallback = false;
  bool _flipGpuFallback = false;
  bool _autoFallbackForCurrentMedia = false;
  bool _disposed = false;
  int _videoW = 0;
  int _videoH = 0;

  StreamSubscription<VideoParams>? _videoParamsSub;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<PlayerLog>? _logSub;

  bool get _shouldUseHdrSurface =>
      !_disposed &&
      _isHdrContent &&
      !_shaderGpuFallback &&
      !_flipGpuFallback &&
      !_autoFallbackForCurrentMedia;

  /// True when video is actively presented via the native HDR `SurfaceView`
  /// (so screenshots must use `PixelCopy` instead of `mpv`'s `screenshot`).
  bool get isUsingHdrSurface =>
      _activeMode == _RenderMode.hdrSurface || useHdrSurface.value;

  AndroidSurfaceVideoController._(super.player, super.configuration)
    : _fallbackHwdec =
          configuration.hwdec ??
          (configuration.enableHardwareAcceleration ? 'auto-safe' : 'no') {
    player.onLoadHooks.add(() {
      return _lock.synchronized(() async {
        if (_disposed) return;
        _mediaLoaded = true;
        _autoFallbackForCurrentMedia = false;
        _isHdrContent = _hintIsHdr;
        _videoW = 0;
        _videoH = 0;
        _textureSizedW = 0;
        _textureSizedH = 0;
        await _syncRenderModeLocked(forceNewTextureSurface: true);
      });
    });

    player.onUnloadHooks.add(() {
      return _lock.synchronizedSync(() {
        _mediaLoaded = false;
        _autoFallbackForCurrentMedia = false;
        _activeMode = _RenderMode.none;
        _videoW = 0;
        _videoH = 0;
        _textureSizedW = 0;
        _textureSizedH = 0;
        if (_disposed) return;
        _detachVoLocked();
      });
    });

    _videoParamsSub = player.stream.videoParams.listen(
      (event) => _lock.synchronized(() async {
        if (_disposed) return;
        if (const [0, null].contains(event.dw) ||
            const [0, null].contains(event.dh)) {
          return;
        }
        final int width;
        final int height;
        if (event.rotate == 0 || event.rotate == 180) {
          width = event.dw ?? 0;
          height = event.dh ?? 0;
        } else {
          width = event.dh ?? 0;
          height = event.dw ?? 0;
        }
        if (width <= 0 || height <= 0) return;

        _videoW = width;
        _videoH = height;

        // Auto-upgrade to HDR SurfaceView if mpv reports HDR transfer/peak
        // even when no pre-load quality hint was provided (e.g. local files,
        // live HDR streams, or unlabeled HDR streams).
        if (!_isHdrContent && _isHdrVideoParams(event)) {
          _isHdrContent = true;
          if (_shouldUseHdrSurface && _mediaLoaded) {
            await _syncRenderModeLocked();
          }
        }

        if (_activeMode == _RenderMode.texture &&
            _textureWid != null &&
            (_textureSizedW != width || _textureSizedH != height)) {
          await _applyTextureSizeLocked(width, height);
        }

        rect.value = Rect.fromLTRB(
          0.0,
          0.0,
          width.toDouble(),
          height.toDouble(),
        );
        if (!waitUntilFirstFrameRenderedCompleter.isCompleted) {
          waitUntilFirstFrameRenderedCompleter.complete();
        }
      }),
    );

    _errorSub = player.stream.error.listen(_maybeTriggerGpuFallback);
    _logSub = player.stream.log.listen((log) {
      if (log.level == 'error' || log.level == 'fatal') {
        _maybeTriggerGpuFallback(log.text);
      }
    });
  }

  static bool _isHdrVideoParams(VideoParams params) {
    final gamma = params.gamma?.toLowerCase();
    if (gamma == 'pq' || gamma == 'hlg') {
      return true;
    }
    final sigPeak = params.sigPeak;
    if (sigPeak != null && sigPeak > 1.05) {
      return true;
    }
    return false;
  }

  static void _ensureChannelInitialized() {
    if (_channelInitialized) return;
    _channelInitialized = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      final args = call.arguments;
      if (args is! Map) return;
      final int? handle = (args['handle'] as num?)?.toInt();
      final int? viewId = (args['viewId'] as num?)?.toInt();
      if (handle == null || viewId == null) return;

      final ctr = _controllers[handle];
      switch (call.method) {
        case 'onSurfaceCreated':
          final int? wid = (args['wid'] as num?)?.toInt();
          final int width = (args['width'] as num?)?.toInt() ?? 0;
          final int height = (args['height'] as num?)?.toInt() ?? 0;
          if (wid != null && wid != 0) {
            await ctr?._onSurfaceCreated(viewId, wid, width, height);
          }
        case 'onSurfaceChanged':
          final int width = (args['width'] as num?)?.toInt() ?? 0;
          final int height = (args['height'] as num?)?.toInt() ?? 0;
          await ctr?._onSurfaceChanged(viewId, width, height);
        case 'onSurfaceDestroyed':
          ctr?._onSurfaceDestroyed(viewId);
          // Dispatch confirmDetached synchronously (before any await) so that
          // on Flutter's merged Platform/UI thread the background TaskQueue
          // immediately releases native surfaceDestroyed's CountDownLatch.
          unawaited(
            _syncChannel
                .invokeMethod<void>('confirmDetached', {'viewId': viewId})
                .catchError((_) {}),
          );
      }
    });
  }

  static Future<AndroidSurfaceVideoController> create(
    Player player, {
    VideoControllerConfiguration configuration =
        const VideoControllerConfiguration(),
  }) async {
    _ensureChannelInitialized();
    final handle = player.handle;
    if (_controllers[handle] case final existing?) {
      return existing;
    }

    final controller = AndroidSurfaceVideoController._(player, configuration);
    player.release.add(controller._dispose);
    _controllers[handle] = controller;

    final values = {
      'vo': 'null',
      'hwdec': controller._fallbackHwdec,
      'vid': 'auto',
      'opengl-es': 'yes',
      'force-window': 'no',
      'gpu-context': 'android',
      'sub-use-margins': 'no',
      'sub-font-provider': 'none',
      'sub-scale-with-window': 'yes',
      'hwdec-codecs': 'h264,hevc,mpeg4,mpeg2video,vp8,vp9,av1',
    };

    for (final entry in values.entries) {
      player.setOption(entry.key, entry.value);
    }

    return controller;
  }

  /// Pre-load hint from the selected stream quality (e.g. HDR / Dolby Vision /
  /// HDR Vivid) so the right surface is mounted before `player.open` begins.
  Future<void> setHdrHint(bool isHdr) {
    return _lock.synchronized(() {
      if (_disposed) return;
      _hintIsHdr = isHdr;
      _isHdrContent = isHdr;
      _autoFallbackForCurrentMedia = false;
      final wantHdr = _shouldUseHdrSurface;
      if (!wantHdr && _activeMode == _RenderMode.hdrSurface) {
        _detachVoLocked();
      } else if (wantHdr && _activeMode == _RenderMode.texture) {
        _detachVoLocked();
      }
      if (useHdrSurface.value != wantHdr) {
        useHdrSurface.value = wantHdr;
      }
    });
  }

  Future<void> setShaderGpuFallback(bool enable) {
    if (_shaderGpuFallback == enable) return Future.value();
    return _lock.synchronized(() async {
      _shaderGpuFallback = enable;
      await _syncRenderModeLocked(forceNewTextureSurface: true);
    });
  }

  Future<void> setFlipGpuFallback(bool enable) {
    if (_flipGpuFallback == enable) return Future.value();
    return _lock.synchronized(() async {
      _flipGpuFallback = enable;
      await _syncRenderModeLocked(forceNewTextureSurface: true);
    });
  }

  void _detachVoLocked() {
    _activeMode = _RenderMode.none;
    try {
      player
        ..setOption('vo', 'null')
        ..setOption('wid', '0');
    } catch (e, s) {
      debugPrint('AndroidSurfaceVideoController._detachVoLocked err: $e\n$s');
    }
  }

  Future<void> _ensureTextureOutputLocked() async {
    if (_textureOutputCreated) return;
    final data = await _mediaKitVideoChannel.invokeMapMethod<String, dynamic>(
      'VideoOutputManager.Create',
      {'handle': player.handle.toString()},
    );
    _textureOutputCreated = true;
    final int? textureId = (data?['id'] as num?)?.toInt();
    if (textureId != null) {
      id.value = textureId;
    }
  }

  Future<void> _applyTextureSizeLocked(int width, int height) async {
    if (_disposed || _textureWid == null || width <= 0 || height <= 0) return;
    try {
      await _mediaKitVideoChannel.invokeMethod(
        'VideoOutputManager.SetSurfaceTextureSize',
        {
          'handle': player.handle.toString(),
          'width': width.toString(),
          'height': height.toString(),
        },
      );
      _textureSizedW = width;
      _textureSizedH = height;
      player
        ..setOption('android-surface-size', '${width}x$height')
        ..setOption('wid', _textureWid.toString())
        ..setOption('vo', 'gpu');
    } catch (e, s) {
      debugPrint(
        'AndroidSurfaceVideoController._applyTextureSizeLocked err: $e\n$s',
      );
    }
  }

  Future<void> _attachTextureLocked({bool forceNewSurface = false}) async {
    if (_disposed || !_mediaLoaded) return;
    try {
      await _ensureTextureOutputLocked();
      if (_disposed || _shouldUseHdrSurface || !_mediaLoaded) return;

      if (forceNewSurface || _textureWid == null) {
        if (_activeMode != _RenderMode.none) {
          _detachVoLocked();
        }
        final data = await _mediaKitVideoChannel
            .invokeMapMethod<String, dynamic>(
              'VideoOutputManager.CreateSurface',
              {'handle': player.handle.toString()},
            );
        _textureWid = (data?['wid'] as num?)?.toInt();
        _textureSizedW = 0;
        _textureSizedH = 0;
      }

      final wid = _textureWid;
      if (_disposed || _shouldUseHdrSurface || !_mediaLoaded || wid == null) {
        return;
      }

      player.setOption('hwdec', _fallbackHwdec);
      if (_videoW > 0 && _videoH > 0) {
        await _mediaKitVideoChannel.invokeMethod(
          'VideoOutputManager.SetSurfaceTextureSize',
          {
            'handle': player.handle.toString(),
            'width': _videoW.toString(),
            'height': _videoH.toString(),
          },
        );
        _textureSizedW = _videoW;
        _textureSizedH = _videoH;
        player.setOption('android-surface-size', '${_videoW}x$_videoH');
      }
      player
        ..setOption('wid', wid.toString())
        ..setOption('vo', 'gpu');
      _activeMode = _RenderMode.texture;
    } catch (e, s) {
      debugPrint(
        'AndroidSurfaceVideoController._attachTextureLocked err: $e\n$s',
      );
    }
  }

  void _attachHdrSurfaceLocked() {
    final wid = _surfaceWid;
    if (_disposed || !_shouldUseHdrSurface || !_mediaLoaded || wid == null) {
      return;
    }
    try {
      player.setOption('hwdec', 'mediacodec');
      if (_surfaceW > 0 && _surfaceH > 0) {
        player.setOption('android-surface-size', '${_surfaceW}x$_surfaceH');
      }
      player
        ..setOption('wid', wid.toString())
        ..setOption('vo', 'mediacodec_embed');
      _activeMode = _RenderMode.hdrSurface;
    } catch (e, s) {
      debugPrint(
        'AndroidSurfaceVideoController._attachHdrSurfaceLocked err: $e\n$s',
      );
    }
  }

  Future<void> _syncRenderModeLocked({
    bool forceNewTextureSurface = false,
  }) async {
    if (_disposed) return;
    final wantHdr = _shouldUseHdrSurface;

    if (wantHdr) {
      if (_activeMode == _RenderMode.texture) {
        _detachVoLocked();
      }
      if (!useHdrSurface.value) {
        useHdrSurface.value = true;
      }
      if (_mediaLoaded &&
          _activeMode != _RenderMode.hdrSurface &&
          _surfaceWid != null) {
        _attachHdrSurfaceLocked();
      }
    } else {
      if (_activeMode == _RenderMode.hdrSurface) {
        _detachVoLocked();
      }
      if (useHdrSurface.value) {
        useHdrSurface.value = false;
      }
      if (_mediaLoaded &&
          (_activeMode != _RenderMode.texture || forceNewTextureSurface)) {
        await _attachTextureLocked(forceNewSurface: forceNewTextureSurface);
      }
    }
  }

  Future<void> _onSurfaceCreated(
    int viewId,
    int wid,
    int width,
    int height,
  ) {
    return _lock.synchronized(() {
      if (_disposed) return;
      if (_activeViewId != null &&
          _activeViewId != viewId &&
          _activeMode == _RenderMode.hdrSurface) {
        _detachVoLocked();
      }
      _activeViewId = viewId;
      _surfaceWid = wid;
      _surfaceW = width;
      _surfaceH = height;
      if (_shouldUseHdrSurface && _mediaLoaded) {
        _attachHdrSurfaceLocked();
      }
    });
  }

  Future<void> _onSurfaceChanged(int viewId, int width, int height) {
    return _lock.synchronized(() {
      if (_disposed || _activeViewId != viewId) return;
      _surfaceW = width;
      _surfaceH = height;
    });
  }

  void _onSurfaceDestroyed(int viewId) {
    if (_activeViewId != viewId) return;
    _surfaceWid = null;
    _activeViewId = null;
    if (_disposed || _activeMode != _RenderMode.hdrSurface) return;
    _detachVoLocked();
  }

  void _maybeTriggerGpuFallback(String message) {
    if (_disposed || !_shouldUseHdrSurface) return;
    if (message.contains('Could not initialize video chain') ||
        message.contains('Cannot find a matching format') ||
        message.contains('Error opening/initializing the selected video_out') ||
        message.contains('Could not open codec')) {
      _autoFallbackForCurrentMedia = true;
      unawaited(
        _lock.synchronized(
          () => _syncRenderModeLocked(forceNewTextureSurface: true),
        ),
      );
    }
  }

  Future<ui.Image?> takeScreenshot() async {
    final viewId = _activeViewId;
    if (_disposed || viewId == null) return null;
    try {
      final state = player.state;
      final bytes = await _channel.invokeMethod<Uint8List>('takeScreenshot', {
        'viewId': viewId,
        'width': state.width,
        'height': state.height,
      });
      if (bytes == null || bytes.isEmpty) return null;
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      codec.dispose();
      return frame.image;
    } catch (e, s) {
      debugPrint('AndroidSurfaceVideoController.takeScreenshot err: $e\n$s');
      return null;
    }
  }

  @override
  Future<void>? setSize({int? width, int? height}) {
    throw UnsupportedError(
      '[AndroidSurfaceVideoController.setSize] is not available on Android',
    );
  }

  Future<void> _dispose() async {
    _disposed = true;
    _controllers.remove(player.handle);
    await _videoParamsSub?.cancel();
    await _errorSub?.cancel();
    await _logSub?.cancel();
    _surfaceWid = null;
    _activeViewId = null;
    _textureWid = null;
    if (_textureOutputCreated) {
      _textureOutputCreated = false;
      try {
        await _mediaKitVideoChannel.invokeMethod('VideoOutputManager.Dispose', {
          'handle': player.handle.toString(),
        });
      } catch (e, s) {
        debugPrint(
          'AndroidSurfaceVideoController._dispose texture err: $e\n$s',
        );
      }
    }
  }
}

class AndroidSurfaceVideo extends StatefulWidget {
  final Color fill;
  final AndroidSurfaceVideoController controller;
  final double? aspectRatio;
  final FilterQuality filterQuality;

  const AndroidSurfaceVideo({
    super.key,
    this.fill = const Color(0xFF000000),
    required this.controller,
    this.aspectRatio,
    this.filterQuality = FilterQuality.low,
  });

  @override
  State<AndroidSurfaceVideo> createState() => _AndroidSurfaceVideoState();
}

class _AndroidSurfaceVideoState extends State<AndroidSurfaceVideo> {
  late double _devicePixelRatio;
  late bool _visible =
      widget.controller.player.state.width > 0 &&
      widget.controller.player.state.height > 0;
  late final StreamSubscription<(int, int)> _sizeSub;

  @override
  void initState() {
    super.initState();
    _sizeSub = widget.controller.player.stream.size.listen((value) {
      final visible = value.$1 > 0 && value.$2 > 0;
      if (_visible != visible && mounted) {
        setState(() {
          _visible = visible;
        });
      }
    });
  }

  @override
  void dispose() {
    _sizeSub.cancel();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
  }

  Widget _buildHdrPlatformView(AndroidSurfaceVideoController ctr) {
    return IgnorePointer(
      child: PlatformViewLink(
        key: ValueKey<int>(ctr.player.handle),
        viewType: AndroidSurfaceVideoController.viewType,
        surfaceFactory: (context, controller) {
          return AndroidViewSurface(
            controller: controller as AndroidViewController,
            gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
            hitTestBehavior: PlatformViewHitTestBehavior.transparent,
          );
        },
        onCreatePlatformView: (params) {
          return PlatformViewsService.initExpensiveAndroidView(
              id: params.id,
              viewType: AndroidSurfaceVideoController.viewType,
              layoutDirection: TextDirection.ltr,
              creationParams: <String, Object>{'handle': ctr.player.handle},
              creationParamsCodec: const StandardMessageCodec(),
              onFocus: () {
                params.onFocusChanged(true);
              },
            )
            ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
            ..create();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctr = widget.controller;
    return ValueListenableBuilder<bool>(
      valueListenable: ctr.useHdrSurface,
      builder: (context, useHdr, _) {
        if (!useHdr) {
          return ListenableBuilder(
            listenable: Listenable.merge([ctr.id, ctr.rect]),
            builder: (context, _) {
              final id = ctr.id.value;
              final rect = ctr.rect.value;
              if (id != null && rect != null && _visible) {
                return SizedBox(
                  width: widget.aspectRatio == null
                      ? rect.width / _devicePixelRatio
                      : rect.height / _devicePixelRatio * widget.aspectRatio!,
                  height: rect.height / _devicePixelRatio,
                  child: Stack(
                    children: [
                      _NonRasterizableTexture(
                        textureId: id,
                        filterQuality: widget.filterQuality,
                      ),
                      if (rect.width <= 1.0 && rect.height <= 1.0)
                        Positioned.fill(child: ColoredBox(color: widget.fill)),
                    ],
                  ),
                );
              }
              return const SizedBox();
            },
          );
        }

        final platformView = _buildHdrPlatformView(ctr);
        return ValueListenableBuilder<Rect?>(
          valueListenable: ctr.rect,
          child: platformView,
          builder: (context, rect, child) {
            final hasRect =
                rect != null && rect.width > 1.0 && rect.height > 1.0;
            final double width;
            final double height;
            if (hasRect) {
              height = rect.height / _devicePixelRatio;
              width = widget.aspectRatio == null
                  ? rect.width / _devicePixelRatio
                  : height * widget.aspectRatio!;
            } else {
              width = 16.0;
              height = 9.0;
            }
            return SizedBox(
              width: width,
              height: height,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  child!,
                  if (!hasRect || !_visible) ColoredBox(color: widget.fill),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// A [Texture] widget whose [TextureLayer] reports `supportsRasterization() ==
/// false` so permissive [SnapshotWidget]s (such as Material's
/// `ZoomPageTransitionsBuilder`) skip synchronous `OffsetLayer.toImageSync()`.
///
/// On Android Skia, mounting a Hybrid Composition `PlatformView` temporarily
/// merges the raster task runner onto the UI thread. Calling `Scene.toImageSync`
/// while merged runs `DlDeferredImageGPUSkia::ImageWrapper::SnapshotDisplayList`
/// inline during `drawFrame()` and invokes `SurfaceTexture.updateTexImage()`
/// before `MakeRenderContextCurrent()`, throwing a Java exception and triggering
/// `Check failed: fml::jni::CheckException(env)` in Flutter's JNI layer.
class _NonRasterizableTexture extends LeafRenderObjectWidget {
  final int textureId;
  final FilterQuality filterQuality;

  const _NonRasterizableTexture({
    required this.textureId,
    this.filterQuality = FilterQuality.low,
  });

  @override
  _NonRasterizableTextureBox createRenderObject(BuildContext context) {
    return _NonRasterizableTextureBox(
      textureId: textureId,
      filterQuality: filterQuality,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _NonRasterizableTextureBox renderObject,
  ) {
    renderObject
      ..textureId = textureId
      ..filterQuality = filterQuality;
  }
}

class _NonRasterizableTextureBox extends TextureBox {
  _NonRasterizableTextureBox({
    required super.textureId,
    super.filterQuality,
  });

  @override
  void paint(PaintingContext context, Offset offset) {
    context.addLayer(
      _NonRasterizableTextureLayer(
        rect: Rect.fromLTWH(offset.dx, offset.dy, size.width, size.height),
        textureId: textureId,
        freeze: freeze,
        filterQuality: filterQuality,
      ),
    );
  }
}

class _NonRasterizableTextureLayer extends TextureLayer {
  _NonRasterizableTextureLayer({
    required super.rect,
    required super.textureId,
    super.freeze,
    super.filterQuality,
  });

  @override
  bool supportsRasterization() => false;
}
