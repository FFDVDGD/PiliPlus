import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:math' as math;

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart'
    show kDebugMode, debugPrint, visibleForTesting;

class _CdnHostStats {
  double ewmaSpeedKBps;
  double ewmaTtffMs;
  double successScore;
  double failureScore;
  int failureStreak;
  int? cooldownUntilMs;
  int updatedAtMs;

  _CdnHostStats({
    this.ewmaSpeedKBps = 0,
    this.ewmaTtffMs = 0,
    this.successScore = 0,
    this.failureScore = 0,
    this.failureStreak = 0,
    this.cooldownUntilMs,
    required this.updatedAtMs,
  });

  factory _CdnHostStats.fromJson(Map<String, dynamic> json, int fallbackNowMs) {
    return _CdnHostStats(
      ewmaSpeedKBps: (json['s'] as num?)?.toDouble() ?? 0,
      ewmaTtffMs: (json['t'] as num?)?.toDouble() ?? 0,
      successScore: (json['ok'] as num?)?.toDouble() ?? 0,
      failureScore: (json['err'] as num?)?.toDouble() ?? 0,
      failureStreak: (json['st'] as num?)?.toInt() ?? 0,
      cooldownUntilMs: (json['cd'] as num?)?.toInt(),
      updatedAtMs: (json['ts'] as num?)?.toInt() ?? fallbackNowMs,
    );
  }

  Map<String, dynamic> toJson() => {
    if (ewmaSpeedKBps > 0) 's': double.parse(ewmaSpeedKBps.toStringAsFixed(1)),
    if (ewmaTtffMs > 0) 't': double.parse(ewmaTtffMs.toStringAsFixed(0)),
    if (successScore > 0) 'ok': double.parse(successScore.toStringAsFixed(2)),
    if (failureScore > 0) 'err': double.parse(failureScore.toStringAsFixed(2)),
    if (failureStreak > 0) 'st': failureStreak,
    if (cooldownUntilMs != null) 'cd': cooldownUntilMs,
    'ts': updatedAtMs,
  };

  bool get hasEvidence =>
      ewmaSpeedKBps > 0 ||
      ewmaTtffMs > 0 ||
      successScore > 0 ||
      failureScore > 0 ||
      failureStreak > 0;
}

/// 智能 CDN 选线器（借鉴 mihomo smart 轻量在线学习思路）：
/// - 真实播放反馈闭环（起播耗时 TTFF、流畅播放加权、报错/卡顿按连续失败阶梯冷却）
/// - 指数时间衰减（24h 半衰期，自动遗忘陈旧波动）
/// - 分网络桶（Wi-Fi / 移动网络）持久化到 Hive `localCache`，重启不丢失记忆
/// - 仅限 Wi-Fi 环境执行 64KB 轻量 Range 并发测速，移动网络零额外测速流量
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

  static const String _storageKey = 'cdnSmartStatsV1';
  static const String _bucketWifi = 'wifi';
  static const String _bucketCellular = 'cellular';

  static const Duration _probeCacheTtl = Duration(minutes: 30);
  static const Duration _probeSoftRefreshTtl = Duration(minutes: 15);
  static const Duration _probeErrorCooldown = Duration(minutes: 3);
  static const double _decayHalfLifeHours = 24.0;
  static const double _maxEvidenceScore = 20.0;
  static const int _maxStoredHostsPerBucket = 24;
  static const int _probeRangeBytes = 65536; // 64 KB
  static const int _maxProbeHosts = 5;

  /// 阶梯式冷却时长（对应连续失败 1 / 2 / 3 / 4+ 次）
  static const List<Duration> _steppedCooldowns = [
    Duration(minutes: 3),
    Duration(minutes: 10),
    Duration(minutes: 30),
    Duration(minutes: 60),
  ];

  static final RegExp _mirrorRegex = RegExp(
    r'^https?://(?:upos-\w+-(?!302)\w+|(?:upos|proxy)-tf-[^/]+)\.(?:bilivideo|akamaized)\.(?:com|net)/upgcxcode',
  );

  static final RegExp _mCdnTfRegex = RegExp(
    r'^https?://(?:(?:(?:\d{1,3}\.){3}\d{1,3}|[^/]+\.mcdn\.bilivideo\.(?:com|cn|net))(?:\:\d{1,5})?/v\d/resource)',
  );

  static const _proxyTf = 'proxy-tf-all-ws.bilivideo.com';

  /// bucket ('wifi' | 'cellular') -> (host -> _CdnHostStats)
  static final Map<String, Map<String, _CdnHostStats>> _bucketStats = {
    _bucketWifi: <String, _CdnHostStats>{},
    _bucketCellular: <String, _CdnHostStats>{},
  };

  /// 当前活跃 Wi-Fi 会话内最近一次 64KB 探针测速结果（用于展示实测 MB/s）
  static final Map<String, double> _sessionProbeSpeedKBps = <String, double>{};

  static String _currentBucket = _bucketWifi;
  static bool _loadedFromStorage = false;
  static Timer? _persistTimer;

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

  /// 可在测试中注入自定义依赖
  @visibleForTesting
  static Future<bool> Function() isWiFiChecker = () => ConnectivityUtils.isWiFi;

  @visibleForTesting
  static Future<double?> Function(String url)? customProbeRunner;

  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  @visibleForTesting
  static String? Function() storageRead = _defaultStorageRead;

  @visibleForTesting
  static Future<void> Function(String value) storageWrite = _defaultStorageWrite;

  static String? _defaultStorageRead() {
    try {
      final raw = GStorage.localCache.get(_storageKey);
      return raw is String ? raw : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _defaultStorageWrite(String value) async {
    try {
      await GStorage.localCache.put(_storageKey, value);
    } catch (_) {
      // 忽略存储异常，不影响正常播放
    }
  }

  static void _ensureLoaded() {
    if (_loadedFromStorage) return;
    _loadedFromStorage = true;
    try {
      final raw = storageRead();
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final nowMs = clock().millisecondsSinceEpoch;
      for (final bucket in [_bucketWifi, _bucketCellular]) {
        final bMap = decoded[bucket];
        if (bMap is! Map<String, dynamic>) continue;
        final target = _bucketStats[bucket]!;
        for (final entry in bMap.entries) {
          if (entry.value is Map<String, dynamic>) {
            target[entry.key] = _CdnHostStats.fromJson(
              entry.value as Map<String, dynamic>,
              nowMs,
            );
          }
        }
      }
    } catch (e) {
      if (kDebugMode) {
        debugPrint('[CdnAutoSelector] failed to load persisted stats: $e');
      }
    }
  }

  static void _schedulePersist({bool immediate = false}) {
    _persistTimer?.cancel();
    if (immediate) {
      _persistTimer = null;
      unawaited(_persistNow());
      return;
    }
    _persistTimer = Timer(const Duration(seconds: 2), () {
      _persistTimer = null;
      unawaited(_persistNow());
    });
  }

  static Future<void> _persistNow() async {
    try {
      final payload = <String, Map<String, dynamic>>{};
      for (final entry in _bucketStats.entries) {
        final hosts = entry.value.entries.toList()
          ..sort((a, b) => b.value.updatedAtMs.compareTo(a.value.updatedAtMs));
        final trimmed = hosts.take(_maxStoredHostsPerBucket);
        payload[entry.key] = {
          for (final h in trimmed) h.key: h.value.toJson(),
        };
      }
      await storageWrite(jsonEncode(payload));
    } catch (_) {}
  }

  static Map<String, _CdnHostStats> get _activeBucketMap {
    _ensureLoaded();
    return _bucketStats[_currentBucket]!;
  }

  static _CdnHostStats _getOrCreateStats(String host) {
    final map = _activeBucketMap;
    final nowMs = clock().millisecondsSinceEpoch;
    final existing = map[host];
    if (existing != null) {
      _applyDecayInPlace(existing, nowMs);
      return existing;
    }
    final created = _CdnHostStats(updatedAtMs: nowMs);
    map[host] = created;
    return created;
  }

  /// 对统计数据应用指数时间衰减（24h 半衰期；超过 6h 无故障逐步缓解连续失败计数）
  static void _applyDecayInPlace(_CdnHostStats stats, int nowMs) {
    final dtMs = nowMs - stats.updatedAtMs;
    if (dtMs <= 0) return;
    final dtHours = dtMs / 3600000.0;
    final decay = math
        .pow(0.5, dtHours / _decayHalfLifeHours)
        .toDouble()
        .clamp(0.05, 1.0);

    stats
      ..successScore *= decay
      ..failureScore *= decay;

    if (stats.failureStreak > 0 && dtHours >= 6.0) {
      final relieve = (dtHours / 6.0).floor();
      stats.failureStreak = math.max(0, stats.failureStreak - relieve);
    }

    if (stats.cooldownUntilMs != null && nowMs >= stats.cooldownUntilMs!) {
      stats.cooldownUntilMs = null;
    }

    // 极小残值归零，避免长尾噪声
    if (stats.successScore < 0.05) stats.successScore = 0;
    if (stats.failureScore < 0.05) stats.failureScore = 0;
    stats.updatedAtMs = nowMs;
  }

  /// 计算 host 的综合智能权重（0~100）：
  /// 可靠性（贝叶斯平滑成功率 0~40）+ 吞吐（对数缩放 0~35）+ 起播响应（TTFF 0~25）− 连续失败惩罚
  static double _computeWeightForStats(_CdnHostStats stats, int nowMs) {
    final dtHours = math.max(0.0, (nowMs - stats.updatedAtMs) / 3600000.0);
    final decay = math
        .pow(0.5, dtHours / _decayHalfLifeHours)
        .toDouble()
        .clamp(0.05, 1.0);

    final s = stats.successScore * decay;
    final f = stats.failureScore * decay;
    final streak = dtHours >= 6.0
        ? math.max(0, stats.failureStreak - (dtHours / 6.0).floor())
        : stats.failureStreak;

    // 1) 可靠性（0~40），先验 (1.5 / 2.0 = 0.75) => 无样本中性分 30.0
    final successRate = (s + 1.5) / (s + f + 2.0);
    final reliabilityScore = 40.0 * successRate;

    // 2) 吞吐（0~35），对数缩放（10MB/s 趋近满分），无测速样本时给中性分 17.5
    final double speedScore;
    if (stats.ewmaSpeedKBps > 0) {
      final norm =
          (math.log(1.0 + stats.ewmaSpeedKBps / 256.0) /
                  math.log(1.0 + 10240.0 / 256.0))
              .clamp(0.0, 1.0);
      // 吞吐样本随时间向中性值轻度回归，避免陈旧测速长期霸榜
      final speedRecency = math.pow(0.5, dtHours / 12.0).toDouble();
      final blendedNorm = norm * speedRecency + 0.5 * (1.0 - speedRecency);
      speedScore = 35.0 * blendedNorm;
    } else {
      speedScore = 17.5;
    }

    // 3) 真实起播响应 TTFF（0~25），<=300ms 满分，>=4000ms 0分，无样本中性分 12.5
    final double ttffScore;
    if (stats.ewmaTtffMs > 0) {
      final ttffNorm = (1.0 - ((stats.ewmaTtffMs - 300.0) / 3700.0)).clamp(
        0.0,
        1.0,
      );
      ttffScore = 25.0 * ttffNorm;
    } else {
      ttffScore = 12.5;
    }

    // 4) 连续失败阶梯软惩罚（即使冷却过期，恢复初期仍低于稳定节点，直到成功播放证明恢复）
    final streakPenalty = math.min(45.0, streak * 15.0);

    return (reliabilityScore + speedScore + ttffScore - streakPenalty).clamp(
      0.0,
      100.0,
    );
  }

  /// 确保已监听网络变化（切 Wi-Fi / 蜂窝时切换对应统计桶并重置本会话探针状态）
  static void ensureConnectivityListener() {
    _ensureLoaded();
    if (_connectivitySub != null) return;
    try {
      _connectivitySub = Connectivity().onConnectivityChanged.listen(
        (results) {
          final sig = results.map((e) => e.name).toList()..sort();
          final joined = sig.join(',');
          final isWifi = results.contains(ConnectivityResult.wifi);
          if (_lastConnectivitySignature != null &&
              _lastConnectivitySignature != joined) {
            onNetworkChanged(isWiFi: isWifi);
          } else {
            _currentBucket = isWifi ? _bucketWifi : _bucketCellular;
          }
          _lastConnectivitySignature = joined;
        },
        onError: (_) {},
      );
    } catch (_) {
      // 单元测试或不支持 connectivity_plus stream 的平台忽略
    }
  }

  /// 网络切换时：切换到新网络桶，并清空本次会话探针缓存（保留各桶持久化的历史学习权重）
  static void onNetworkChanged({bool? isWiFi}) {
    if (isWiFi != null) {
      _currentBucket = isWiFi ? _bucketWifi : _bucketCellular;
    }
    if (kDebugMode) {
      debugPrint(
        '[CdnAutoSelector] network changed -> bucket=$_currentBucket, clearing session probe cache',
      );
    }
    _sessionProbeSpeedKBps.clear();
    _lastProbeTime = null;
    _manualPinnedHost = null;
  }

  /// 用户在 UI 中手动选择 CDN 时调用：清除其冷却与连续失败计数并优先使用
  static void onManualCdnSelected(CDNService service) {
    _ensureLoaded();
    final host = service.host;
    if (host != null) {
      final stats = _activeBucketMap[host];
      if (stats != null) {
        stats
          ..cooldownUntilMs = null
          ..failureStreak = 0;
        _schedulePersist();
      }
      _manualPinnedHost = host;
    } else {
      // 切回 backupUrl / baseUrl 时解除手动锁定，交回智能排序
      _manualPinnedHost = null;
    }
  }

  /// 真实播放起播成功回调：记录首帧耗时（TTFF）
  static void recordPlaybackStart(String url, {required int ttffMs}) {
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return;
    final clamped = ttffMs.clamp(50, 15000).toDouble();
    final stats = _getOrCreateStats(host);
    stats.ewmaTtffMs = stats.ewmaTtffMs > 0
        ? stats.ewmaTtffMs * 0.65 + clamped * 0.35
        : clamped;
    _schedulePersist();
  }

  /// 真实流畅播放反馈（如连续无卡顿播放 20s）：清除连续失败并加权提分
  static void recordPlaybackSuccess(String url, {double weight = 1.0}) {
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return;
    final stats = _getOrCreateStats(host);
    stats
      ..successScore = math.min(_maxEvidenceScore, stats.successScore + weight)
      ..failureStreak = 0
      ..cooldownUntilMs = null;
    _schedulePersist();
    if (kDebugMode) {
      final score = _computeWeightForStats(
        stats,
        clock().millisecondsSinceEpoch,
      );
      debugPrint(
        '[CdnAutoSelector] smooth playback +$weight on ${shortHostLabel(url)} '
        '($_currentBucket, weight=${score.toStringAsFixed(1)})',
      );
    }
  }

  /// 真实播放报错或卡顿反馈：按连续失败次数做阶梯冷却降权并持久化
  static void recordPlaybackFailure(
    String url, {
    required bool isStall,
  }) {
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return;
    final nowMs = clock().millisecondsSinceEpoch;
    final stats = _getOrCreateStats(host);

    final nextStreak = stats.failureStreak + 1;
    final cooldown =
        _steppedCooldowns[(nextStreak - 1).clamp(
          0,
          _steppedCooldowns.length - 1,
        )];
    final penaltyWeight = isStall ? 1.0 : 1.5;

    stats
      ..failureStreak = nextStreak
      ..failureScore = math.min(
        _maxEvidenceScore,
        stats.failureScore + penaltyWeight,
      )
      ..cooldownUntilMs = nowMs + cooldown.inMilliseconds;

    if (_manualPinnedHost == host) {
      _manualPinnedHost = null;
    }
    _schedulePersist(immediate: true);

    if (kDebugMode) {
      debugPrint(
        '[CdnAutoSelector] ${isStall ? 'stall' : 'error'} on ${shortHostLabel(url)} '
        '($_currentBucket, streak=$nextStreak, cooldown=${cooldown.inMinutes}m)',
      );
    }
  }

  /// 兼容旧调用：对指定 URL 做固定时长冷却降权
  static void penalizeUrl(
    String url, {
    Duration duration = const Duration(minutes: 10),
  }) {
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return;
    final nowMs = clock().millisecondsSinceEpoch;
    final stats = _getOrCreateStats(host);
    stats
      ..failureScore = math.min(_maxEvidenceScore, stats.failureScore + 0.6)
      ..cooldownUntilMs = math.max(
        stats.cooldownUntilMs ?? 0,
        nowMs + duration.inMilliseconds,
      );
    if (_manualPinnedHost == host) {
      _manualPinnedHost = null;
    }
    _schedulePersist();
  }

  /// 判断 host 在当前网络桶是否处于冷却期
  static bool isHostPenalized(String host) {
    final stats = _activeBucketMap[host];
    final until = stats?.cooldownUntilMs;
    if (until == null) return false;
    final nowMs = clock().millisecondsSinceEpoch;
    if (nowMs >= until) {
      stats!.cooldownUntilMs = null;
      return false;
    }
    return true;
  }

  /// 获取指定 URL 在当前网络桶的智能权重（无任何历史样本时返回 null）
  static double? learnedWeightForUrl(String url) {
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return null;
    final stats = _activeBucketMap[host];
    if (stats == null || !stats.hasEvidence) return null;
    return _computeWeightForStats(stats, clock().millisecondsSinceEpoch);
  }

  /// 根据当前网络桶的智能权重、阶梯冷却和用户偏好，生成有序且去重的候选 URL 列表。
  static List<String> buildCandidates(
    Iterable<String> rawUrls, {
    CDNService? defaultCDNService,
    bool isAudio = false,
  }) {
    _ensureLoaded();
    final urls = rawUrls.where((u) => u.isNotEmpty).toList(growable: false);
    if (urls.isEmpty) return const [];

    defaultCDNService ??= VideoUtils.cdnService;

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

    // 组装候选池（按 host 去重）
    final hostToUrl = <String, String>{};
    final orderedHosts = <String>[];

    void addCandidate(String url) {
      final host = _extractHost(url);
      if (host == null || host.isEmpty) return;
      if (hostToUrl.containsKey(host)) return;
      hostToUrl[host] = url;
      orderedHosts.add(host);
    }

    addCandidate(primaryUrl);
    for (final url in nativeMirrorUrls) {
      addCandidate(url);
    }

    final canExpandMirrors =
        rewriteTemplateUri != null &&
        !(isAudio && VideoUtils.disableAudioCDN) &&
        defaultCDNService != CDNService.baseUrl;

    final bucketMap = _activeBucketMap;
    final nowMs = clock().millisecondsSinceEpoch;

    if (canExpandMirrors) {
      // 把历史桶里已学习的高权 host 也纳入候选池
      final knownHosts = bucketMap.entries
          .where((e) => e.value.hasEvidence && e.key != CDNService.akamai.host)
          .toList()
        ..sort(
          (a, b) => _computeWeightForStats(
            b.value,
            nowMs,
          ).compareTo(_computeWeightForStats(a.value, nowMs)),
        );
      for (final entry in knownHosts) {
        if (!hostToUrl.containsKey(entry.key)) {
          addCandidate(
            rewriteTemplateUri
                .replace(scheme: 'https', host: entry.key, port: 443)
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

    for (final url in remainingUrls) {
      addCandidate(url);
    }

    final primaryHost = _extractHost(primaryUrl);

    final healthy = <String>[];
    final penalized = <String>[];
    for (final host in orderedHosts) {
      if (isHostPenalized(host)) {
        penalized.add(host);
      } else {
        healthy.add(host);
      }
    }

    final hasAnyLearnedStats = healthy.any(
      (h) => bucketMap[h]?.hasEvidence == true,
    );

    if (hasAnyLearnedStats && healthy.length > 1) {
      final originalIndex = {
        for (var i = 0; i < healthy.length; i++) healthy[i]: i,
      };
      // 无样本节点的中性基线分 = 60.0（可靠性 30 + 吞吐 17.5 + TTFF 12.5）
      const neutralWeight = 60.0;

      healthy.sort((a, b) {
        // 手动刚选的 CDN 未冷却时置顶
        if (_manualPinnedHost != null) {
          if (a == _manualPinnedHost) return -1;
          if (b == _manualPinnedHost) return 1;
        }
        // 显式选择 Akamai 时保留优先
        if (defaultCDNService == CDNService.akamai && primaryHost != null) {
          if (a == primaryHost) return -1;
          if (b == primaryHost) return 1;
        }

        final statsA = bucketMap[a];
        final statsB = bucketMap[b];
        final weightA = (statsA != null && statsA.hasEvidence)
            ? _computeWeightForStats(statsA, nowMs)
            : neutralWeight;
        final weightB = (statsB != null && statsB.hasEvidence)
            ? _computeWeightForStats(statsB, nowMs)
            : neutralWeight;

        final diff = weightB - weightA;
        if (diff.abs() >= 0.5) {
          return diff > 0 ? 1 : -1;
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
      final ta = bucketMap[a]?.cooldownUntilMs ?? nowMs;
      final tb = bucketMap[b]?.cooldownUntilMs ?? nowMs;
      return ta.compareTo(tb);
    });

    return [
      for (final h in healthy) hostToUrl[h]!,
      for (final h in penalized) hostToUrl[h]!,
    ];
  }

  /// 解析视频候选队列：
  /// - 自动同步当前网络桶（Wi-Fi / 移动网络），读取对应持久化学习权重；
  /// - 移动网络下绝对不发测速请求，直接按 `cellular` 桶真实播放历史权重排序；
  /// - Wi-Fi 下按需执行 64KB Range 并发探针（冷启动阻塞 <=1.5s；已有持久化或温缓存时 0ms 起播并后台静默刷新）。
  static Future<List<String>> resolveVideoCandidates(
    Iterable<String> rawUrls, {
    CDNService? defaultCDNService,
    bool isAudio = false,
  }) async {
    ensureConnectivityListener();

    final isWiFi = await isWiFiChecker();
    final nextBucket = isWiFi ? _bucketWifi : _bucketCellular;
    if (_currentBucket != nextBucket) {
      onNetworkChanged(isWiFi: isWiFi);
    }

    final initial = buildCandidates(
      rawUrls,
      defaultCDNService: defaultCDNService,
      isAudio: isAudio,
    );
    if (initial.length <= 1 || isAudio) {
      return initial;
    }

    final effectiveCdn = defaultCDNService ?? VideoUtils.cdnService;
    if (effectiveCdn == CDNService.baseUrl ||
        effectiveCdn == CDNService.akamai) {
      return initial;
    }

    if (!isWiFi) {
      return initial;
    }

    final now = clock();
    final last = _lastProbeTime;
    if (last != null) {
      final age = now.difference(last);
      if (age < _probeSoftRefreshTtl && _sessionProbeSpeedKBps.isNotEmpty) {
        return initial;
      }
      if (age < _probeCacheTtl && _sessionProbeSpeedKBps.isNotEmpty) {
        unawaited(_triggerProbe(initial));
        return initial;
      }
    }

    // 若持久化 Wi-Fi 桶里已经有较多真实样本（非首次安装冷启动），0ms 立即起播并后台静默刷新探针
    final wifiBucket = _bucketStats[_bucketWifi]!;
    final hasWarmPersistedWifi = wifiBucket.values.any(
      (s) => s.ewmaSpeedKBps > 0 || s.successScore >= 1.0,
    );
    if (hasWarmPersistedWifi && last == null) {
      unawaited(_triggerProbe(initial));
      return initial;
    }

    // 完全冷启动：Wi-Fi 下并发 64KB 探测（总等待上限 1.5s），完成后重排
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
      final prevBucket = _currentBucket;
      _currentBucket = _bucketWifi;
      for (final entry in results) {
        if (entry == null) continue;
        final (host, speed) = entry;
        if (speed != null && speed > 0) {
          _sessionProbeSpeedKBps[host] = speed;
          final stats = _getOrCreateStats(host);
          stats.ewmaSpeedKBps = stats.ewmaSpeedKBps > 0
              ? stats.ewmaSpeedKBps * 0.55 + speed * 0.45
              : speed;
          anySuccess = true;
        }
      }
      _currentBucket = prevBucket;

      if (anySuccess) {
        _lastProbeTime = clock();
        _schedulePersist();
        if (kDebugMode) {
          final sorted = _sessionProbeSpeedKBps.entries.toList()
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
      // 超时或网络异常不记分
    }
    return null;
  }

  static bool _hasFreshSessionProbe() {
    final last = _lastProbeTime;
    if (last == null || _sessionProbeSpeedKBps.isEmpty) return false;
    return clock().difference(last) < _probeCacheTtl;
  }

  static String? _extractHost(String url) {
    return Uri.tryParse(url)?.host;
  }

  /// 返回指定 URL 对应 host 在当前 Wi-Fi 测速缓存中的速度（KB/s），无缓存或过期返回 null
  static double? cachedSpeedKBpsForUrl(String url) {
    if (_currentBucket != _bucketWifi) return null;
    final host = _extractHost(url);
    if (host == null || host.isEmpty) return null;
    if (_hasFreshSessionProbe()) {
      final s = _sessionProbeSpeedKBps[host];
      if (s != null && s > 0) return s;
    }
    final persisted = _activeBucketMap[host]?.ewmaSpeedKBps ?? 0;
    return persisted > 0 ? persisted : null;
  }

  /// 格式化当前实际播放线路展示文案，例如 `hw (1/9, 4.2MB/s, 86分)` 或 `cos (2/9, 74分)`
  static String formatActiveRoute(
    String url, {
    int? index,
    int? total,
  }) {
    final label = shortHostLabel(url);
    final speedKBps = cachedSpeedKBpsForUrl(url);
    final weight = learnedWeightForUrl(url);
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
    if (weight != null) {
      parts.add('${weight.round()}分');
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
  static String get currentBucket => _currentBucket;

  @visibleForTesting
  static Future<void> flushPersistForTest() => _persistNow();

  @visibleForTesting
  static void resetForTest({bool keepStorage = false}) {
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _persistTimer?.cancel();
    _persistTimer = null;
    _bucketStats[_bucketWifi]!.clear();
    _bucketStats[_bucketCellular]!.clear();
    _sessionProbeSpeedKBps.clear();
    _currentBucket = _bucketWifi;
    _loadedFromStorage = false;
    _manualPinnedHost = null;
    _lastProbeTime = null;
    _inflightProbe = null;
    _lastConnectivitySignature = null;
    isWiFiChecker = () => ConnectivityUtils.isWiFi;
    customProbeRunner = null;
    clock = DateTime.now;
    if (!keepStorage) {
      storageRead = _defaultStorageRead;
      storageWrite = _defaultStorageWrite;
    }
  }
}
