import 'dart:async';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint, visibleForTesting;

/// 自动 CDN 候选队列构建、失败/卡顿节点冷却降权，以及仅限 Wi-Fi 的轻量 Range 测速优选。
abstract final class CdnAutoSelector {
  /// 多云多样化备选池（跨阿里/腾讯/华为云，避免连续命中同一拥堵云厂商）
  static const List<CDNService> _fallbackMirrorPool = [
    CDNService.ali,
    CDNService.cos,
    CDNService.hw,
    CDNService.hw_08c,
    CDNService.cosb,
    CDNService.alib,
    CDNService.tf_tx,
    CDNService.tf_hw,
  ];

  static const Duration _probeCacheTtl = Duration(minutes: 30);
  static const Duration _probeSoftRefreshTtl = Duration(minutes: 15);
  static const Duration _defaultCooldown = Duration(minutes: 10);
  static const Duration _probeErrorCooldown = Duration(minutes: 3);
  static const int _probeRangeBytes = 65536; // 64 KB
  static const int _maxProbeHosts = 5;

  static final RegExp _mirrorRegex = RegExp(
    r'^https?://(?:upos-\w+-(?!302)\w+|(?:upos|proxy)-tf-[^/]+)\.(?:bilivideo|akamaized)\.(?:com|net)/upgcxcode',
  );

  static final RegExp _mCdnTfRegex = RegExp(
    r'^https?://(?:(?:(?:\d{1,3}\.){3}\d{1,3}|[^/]+\.mcdn\.bilivideo\.(?:com|cn|net))(?:\:\d{1,5})?/v\d/resource)',
  );

  static const _proxyTf = 'proxy-tf-all-ws.bilivideo.com';

  /// host -> 最近一次 Wi-Fi 测速吞吐（KB/s）
  static final Map<String, double> _hostSpeedKBps = <String, double>{};

  /// host -> 冷却截止时间（触发报错或卡顿后临时降权）
  static final Map<String, DateTime> _hostCooldownUntil = <String, DateTime>{};

  /// 用户通过 CDN 菜单手动选中的 host（本次会话内优先，直到该 host 报错或卡顿）
  static String? _manualPinnedHost;

  static DateTime? _lastProbeTime;
  static Future<void>? _inflightProbe;
  // ignore: cancel_subscriptions
  static StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  static String? _lastConnectivitySignature;

  static final Map<String, String> _hostToShortName = {
    for (final c in CDNService.values)
      if (c.host != null) c.host!: c.name,
  };

  /// 可在测试中注入自定义 Wi-Fi 检测或探测函数
  @visibleForTesting
  static Future<bool> Function() isWiFiChecker = () => ConnectivityUtils.isWiFi;

  @visibleForTesting
  static Future<double?> Function(String url)? customProbeRunner;

  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  /// 确保已监听网络变化（切 Wi-Fi / 蜂窝时立刻清空旧测速与冷却）
  static void ensureConnectivityListener() {
    if (_connectivitySub != null) return;
    try {
      _connectivitySub = Connectivity().onConnectivityChanged.listen(
        (results) {
          final sig = results.map((e) => e.name).toList()..sort();
          final joined = sig.join(',');
          if (_lastConnectivitySignature != null &&
              _lastConnectivitySignature != joined) {
            onNetworkChanged();
          }
          _lastConnectivitySignature = joined;
        },
        onError: (_) {},
      );
    } catch (_) {
      // 单元测试或不支持 connectivity_plus stream 的平台忽略
    }
  }

  /// 网络切换时清空测速缓存和节点冷却
  static void onNetworkChanged() {
    if (kDebugMode) {
      debugPrint('[CdnAutoSelector] network changed, clearing probe cache & cooldowns');
    }
    _hostSpeedKBps.clear();
    _hostCooldownUntil.clear();
    _lastProbeTime = null;
    _manualPinnedHost = null;
  }

  /// 用户在 UI 中手动选择 CDN 时调用：清除其冷却并优先使用
  static void onManualCdnSelected(CDNService service) {
    final host = service.host;
    if (host != null) {
      _hostCooldownUntil.remove(host);
      _manualPinnedHost = host;
    } else {
      // 切回 backupUrl / baseUrl 时解除手动锁定，交回自动优选
      _manualPinnedHost = null;
    }
  }

  /// 对报错或卡顿的 URL 对应 host 进行临时冷却降权
  static void penalizeUrl(
    String url, {
    Duration duration = _defaultCooldown,
  }) {
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return;
    _hostCooldownUntil[host] = clock().add(duration);
    if (_manualPinnedHost == host) {
      _manualPinnedHost = null;
    }
    if (kDebugMode) {
      debugPrint(
        '[CdnAutoSelector] penalized $host (${shortHostLabel(url)}) for ${duration.inMinutes}m',
      );
    }
  }

  /// 判断 host 当前是否处于冷却期
  static bool isHostPenalized(String host) {
    final until = _hostCooldownUntil[host];
    if (until == null) return false;
    if (!clock().isBefore(until)) {
      _hostCooldownUntil.remove(host);
      return false;
    }
    return true;
  }

  /// 根据当前缓存的测速分数、冷却状态和用户偏好，生成有序且去重的候选 URL 列表。
  static List<String> buildCandidates(
    Iterable<String> rawUrls, {
    CDNService? defaultCDNService,
    bool isAudio = false,
  }) {
    final urls = rawUrls.where((u) => u.isNotEmpty).toList(growable: false);
    if (urls.isEmpty) return const [];

    defaultCDNService ??= VideoUtils.cdnService;

    // 1) 收集：
    //    - primaryUrl: PiliPlus 既有规则选出的主 URL
    //    - nativeMirrorUrls: API 返回的原生非 mcdn mirror URL（保留原 host 与签名）
    //    - rewriteTemplateUri: 可安全替换国内 upos mirror host 的模板（非 akamai）
    //    - remainingUrls: 其余原生 URL（含 mcdn / proxy-tf 兜底）
    final primaryUrl = VideoUtils.getCdnUrl(
      urls,
      defaultCDNService: defaultCDNService,
      isAudio: isAudio,
    );

    final nativeMirrorUrls = <String>[];
    final remainingUrls = <String>[];
    Uri? rewriteTemplateUri;

    for (final url in urls) {
      final uri = Uri.tryParse(url);
      if (uri == null) continue;

      if (_mirrorRegex.hasMatch(url)) {
        if (uri.queryParameters['os'] == 'mcdn') {
          rewriteTemplateUri ??= uri;
          remainingUrls.add(url);
        } else {
          nativeMirrorUrls.add(url);
          if (rewriteTemplateUri == null &&
              uri.host != CDNService.akamai.host) {
            rewriteTemplateUri = uri;
          }
        }
        continue;
      }

      if (_mCdnTfRegex.hasMatch(url)) {
        remainingUrls
          ..add(
            Uri(
              scheme: 'https',
              host: _proxyTf,
              queryParameters: {'url': url},
            ).toString(),
          )
          ..add(url);
        continue;
      }

      if (url.contains('/upgcxcode/')) {
        rewriteTemplateUri ??= uri;
        remainingUrls.add(url);
        continue;
      }

      remainingUrls.add(url);
    }

    // 2) 组装候选池（按 host 去重，保留最原始/最干净的一条 URL）
    final hostToUrl = <String, String>{};
    final orderedHosts = <String>[];

    void addCandidate(String url) {
      final host = _extractHost(url);
      if (host == null || host.isEmpty) return;
      if (hostToUrl.containsKey(host)) return;
      hostToUrl[host] = url;
      orderedHosts.add(host);
    }

    // 先加主选 URL 与原生 mirror URL
    addCandidate(primaryUrl);
    for (final url in nativeMirrorUrls) {
      addCandidate(url);
    }

    // 若存在可安全改写 host 的模板，且并非仅音频禁用 CDN，则扩展多云备选池
    final canExpandMirrors =
        rewriteTemplateUri != null &&
        !(isAudio && VideoUtils.disableAudioCDN) &&
        defaultCDNService != CDNService.baseUrl;

    if (canExpandMirrors) {
      // 如果测速缓存里已经有高分 host，也优先纳入备选池
      final probedHosts = _hostSpeedKBps.keys.toList()
        ..sort((a, b) => (_hostSpeedKBps[b] ?? 0).compareTo(_hostSpeedKBps[a] ?? 0));
      for (final host in probedHosts) {
        if (host == CDNService.akamai.host) continue;
        if (!hostToUrl.containsKey(host)) {
          addCandidate(
            rewriteTemplateUri
                .replace(scheme: 'https', host: host, port: 443)
                .toString(),
          );
        }
      }

      for (final cdn in _fallbackMirrorPool) {
        final host = cdn.host;
        if (host == null || hostToUrl.containsKey(host)) continue;
        addCandidate(
          rewriteTemplateUri
              .replace(scheme: 'https', host: host, port: 443)
              .toString(),
        );
      }
    }

    // 最后加入剩余原生/代理兜底 URL
    for (final url in remainingUrls) {
      addCandidate(url);
    }

    // 3) 依据：手动锁定 > Wi-Fi 测速分数 > 原始顺序，且将冷却中的 host 沉底
    final primaryHost = _extractHost(primaryUrl);
    final hasFreshProbe = _hasFreshProbeScores();

    final healthy = <String>[];
    final penalized = <String>[];
    for (final host in orderedHosts) {
      if (isHostPenalized(host)) {
        penalized.add(host);
      } else {
        healthy.add(host);
      }
    }

    if (hasFreshProbe && healthy.length > 1) {
      final originalIndex = {
        for (var i = 0; i < healthy.length; i++) healthy[i]: i,
      };
      healthy.sort((a, b) {
        // 手动刚选的 CDN 未冷却时置顶
        if (_manualPinnedHost != null) {
          if (a == _manualPinnedHost) return -1;
          if (b == _manualPinnedHost) return 1;
        }
        // Akamai 单独保留优先（其签名专有，用户显式选 Akamai 时不压过它）
        if (defaultCDNService == CDNService.akamai && primaryHost != null) {
          if (a == primaryHost) return -1;
          if (b == primaryHost) return 1;
        }

        final scoreA = _hostSpeedKBps[a];
        final scoreB = _hostSpeedKBps[b];
        if (scoreA != null && scoreB != null) {
          final cmp = scoreB.compareTo(scoreA);
          if (cmp != 0) return cmp;
        } else if (scoreA != null) {
          return -1;
        } else if (scoreB != null) {
          return 1;
        }
        return originalIndex[a]!.compareTo(originalIndex[b]!);
      });
    } else if (_manualPinnedHost != null && healthy.contains(_manualPinnedHost)) {
      healthy
        ..remove(_manualPinnedHost)
        ..insert(0, _manualPinnedHost!);
    }

    // 冷却中的节点按冷却剩余时间升序排在末尾，作为全部失效时的最后兜底
    penalized.sort((a, b) {
      final ta = _hostCooldownUntil[a] ?? clock();
      final tb = _hostCooldownUntil[b] ?? clock();
      return ta.compareTo(tb);
    });

    return [
      for (final h in healthy) hostToUrl[h]!,
      for (final h in penalized) hostToUrl[h]!,
    ];
  }

  /// 仅在 Wi-Fi 环境下执行轻量并发 64KB Range 测速，随后返回按测速排序的候选 URL 列表。
  /// - 移动网络下直接跳过测速，零额外流量消耗。
  /// - 测速结果在当前 Wi-Fi 下缓存 30 分钟；15~30 分钟区间内 0ms 返回并在后台静默刷新。
  static Future<List<String>> resolveVideoCandidates(
    Iterable<String> rawUrls, {
    CDNService? defaultCDNService,
    bool isAudio = false,
  }) async {
    ensureConnectivityListener();

    final initial = buildCandidates(
      rawUrls,
      defaultCDNService: defaultCDNService,
      isAudio: isAudio,
    );
    if (initial.length <= 1 || isAudio) {
      return initial;
    }

    // 用户显式选 baseUrl 或 akamai 时跳过国内镜像并发测速
    final effectiveCdn = defaultCDNService ?? VideoUtils.cdnService;
    if (effectiveCdn == CDNService.baseUrl ||
        effectiveCdn == CDNService.akamai) {
      return initial;
    }

    final isWiFi = await isWiFiChecker();
    if (!isWiFi) {
      return initial;
    }

    final now = clock();
    final last = _lastProbeTime;
    if (last != null) {
      final age = now.difference(last);
      if (age < _probeSoftRefreshTtl && _hostSpeedKBps.isNotEmpty) {
        return initial;
      }
      if (age < _probeCacheTtl && _hostSpeedKBps.isNotEmpty) {
        // 温缓存：0ms 立即起播，后台静默刷新测速
        unawaited(_triggerProbe(initial));
        return initial;
      }
    }

    // 冷缓存：Wi-Fi 下并发 64KB 探测（总等待上限 1.5s），完成后重排
    try {
      await _triggerProbe(initial).timeout(const Duration(milliseconds: 1500));
    } catch (_) {
      // 超时直接用已测出的部分结果或原列表，绝不卡住起播
    }

    return buildCandidates(
      rawUrls,
      defaultCDNService: defaultCDNService,
      isAudio: isAudio,
    );
  }

  static Future<void> _triggerProbe(List<String> candidates) {
    final existing = _inflightProbe;
    if (existing != null) return existing;

    final targets = <String>[];
    for (final url in candidates) {
      final host = _extractHost(url);
      if (host == null || host.isEmpty) continue;
      if (host == _proxyTf || host.contains('mcdn.bilivideo')) continue;
      if (isHostPenalized(host)) continue;
      targets.add(url);
      if (targets.length >= _maxProbeHosts) break;
    }
    if (targets.isEmpty) {
      return Future.value();
    }

    final future = _runConcurrentProbe(targets);
    _inflightProbe = future;
    future.whenComplete(() {
      if (identical(_inflightProbe, future)) {
        _inflightProbe = null;
      }
    });
    return future;
  }

  static Future<void> _runConcurrentProbe(List<String> targets) async {
    Dio? dio;
    if (customProbeRunner == null) {
      dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(milliseconds: 1200),
          receiveTimeout: const Duration(milliseconds: 1200),
          responseType: ResponseType.bytes,
          validateStatus: (status) => status != null && status < 500,
          headers: {
            'user-agent': BrowserUa.pc,
            'referer': HttpString.baseUrl,
            'range': 'bytes=0-${_probeRangeBytes - 1}',
          },
        ),
      );
    }

    try {
      final results = await Future.wait(
        targets.map((url) async {
          final host = _extractHost(url);
          if (host == null) return null;
          final speed = customProbeRunner != null
              ? await customProbeRunner!(url)
              : await _probeSingleUrl(dio!, url);
          return (host, speed);
        }),
      );

      var anySuccess = false;
      for (final entry in results) {
        if (entry == null) continue;
        final (host, speed) = entry;
        if (speed != null && speed > 0) {
          _hostSpeedKBps[host] = speed;
          anySuccess = true;
        }
      }
      if (anySuccess) {
        _lastProbeTime = clock();
        if (kDebugMode) {
          final sorted = _hostSpeedKBps.entries.toList()
            ..sort((a, b) => b.value.compareTo(a.value));
          debugPrint(
            '[CdnAutoSelector] Wi-Fi probe done: '
            '${sorted.map((e) => '${_hostToShortName[e.key] ?? e.key}=${e.value.toStringAsFixed(0)}KB/s').join(', ')}',
          );
        }
      }
    } finally {
      dio?.close(force: true);
    }
  }

  static Future<double?> _probeSingleUrl(Dio dio, String url) async {
    final sw = Stopwatch()..start();
    final cancelToken = CancelToken();
    var receivedBytes = 0;
    try {
      final res = await dio.get<List<int>>(
        url,
        cancelToken: cancelToken,
        onReceiveProgress: (count, total) {
          receivedBytes = count;
          if (count >= _probeRangeBytes && !cancelToken.isCancelled) {
            cancelToken.cancel('probe_limit_reached');
          }
        },
      );
      sw.stop();
      final status = res.statusCode ?? 0;
      if (status == 200 || status == 206) {
        final bytes = res.data?.length ?? receivedBytes;
        if (bytes > 0) {
          final elapsedMs = sw.elapsedMilliseconds.clamp(1, 60000);
          return bytes / elapsedMs;
        }
      } else if (status == 403 || status == 404 || status >= 500) {
        penalizeUrl(url, duration: _probeErrorCooldown);
      }
    } on DioException catch (e) {
      sw.stop();
      if (CancelToken.isCancel(e) && receivedBytes > 0) {
        final elapsedMs = sw.elapsedMilliseconds.clamp(1, 60000);
        return receivedBytes / elapsedMs;
      }
      final status = e.response?.statusCode;
      if (status != null && (status == 403 || status == 404 || status >= 500)) {
        penalizeUrl(url, duration: _probeErrorCooldown);
      }
    } catch (_) {
      // 超时或网络异常不记分，若全部失败则保持原序
    }
    return null;
  }

  static bool _hasFreshProbeScores() {
    final last = _lastProbeTime;
    if (last == null || _hostSpeedKBps.isEmpty) return false;
    return clock().difference(last) < _probeCacheTtl;
  }

  static String? _extractHost(String url) {
    return Uri.tryParse(url)?.host;
  }

  /// 返回指定 URL 对应 host 在当前 Wi-Fi 测速缓存中的速度（KB/s），无缓存或过期返回 null
  static double? cachedSpeedKBpsForUrl(String url) {
    if (!_hasFreshProbeScores()) return null;
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return null;
    return _hostSpeedKBps[host];
  }

  /// 格式化当前实际播放线路展示文案，例如 `hw (1/9, 4.2MB/s)` 或 `cos (2/9)`
  static String formatActiveRoute(
    String url, {
    int? index,
    int? total,
  }) {
    final label = shortHostLabel(url);
    final speedKBps = cachedSpeedKBpsForUrl(url);
    final parts = <String>[];
    if (index != null && total != null && total > 1) {
      parts.add('${index + 1}/$total');
    }
    if (speedKBps != null && speedKBps > 0) {
      final speedStr = speedKBps >= 1024
          ? '${(speedKBps / 1024).toStringAsFixed(1)}MB/s'
          : '${speedKBps.toStringAsFixed(0)}KB/s';
      parts.add(speedStr);
    }
    return parts.isEmpty ? label : '$label (${parts.join(', ')})';
  }

  /// 用于 Toast 展示的简短线路名（如 ali / cos / hw / 08c）
  static String shortHostLabel(String url) {
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return '备用线路';
    final mapped = _hostToShortName[host];
    if (mapped != null) return mapped;
    final dot = host.indexOf('.');
    return dot > 0 ? host.substring(0, dot) : host;
  }

  @visibleForTesting
  static void resetForTest() {
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _hostSpeedKBps.clear();
    _hostCooldownUntil.clear();
    _manualPinnedHost = null;
    _lastProbeTime = null;
    _inflightProbe = null;
    _lastConnectivitySignature = null;
    isWiFiChecker = () => ConnectivityUtils.isWiFi;
    customProbeRunner = null;
    clock = DateTime.now;
  }
}
