import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/cdn_auto_selector.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mcdnUrl =
      'https://xy123x45x67x89xy.mcdn.bilivideo.cn:4483/upgcxcode/01/02/12345.m4s?os=mcdn&sign=abc';
  const aliUrl =
      'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/01/02/12345.m4s?os=upos&sign=xyz';
  const cosUrl =
      'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/01/02/12345.m4s?os=upos&sign=xyz';
  const hwUrl =
      'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/01/02/12345.m4s?os=upos&sign=xyz';
  const akamaiUrl =
      'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/01/02/12345.m4s?hdnts=exp=999';

  String? fakeStorage;

  setUp(() {
    fakeStorage = null;
    CdnAutoSelector.resetForTest();
    CdnAutoSelector.storageRead = () => fakeStorage;
    CdnAutoSelector.storageWrite = (v) async => fakeStorage = v;
    VideoUtils.cdnService = CDNService.backupUrl;
    VideoUtils.disableAudioCDN = false;
  });

  tearDown(CdnAutoSelector.resetForTest);

  test('buildCandidates expands multi-cloud mirrors and deduplicates hosts', () {
    final list = CdnAutoSelector.buildCandidates([mcdnUrl, aliUrl, cosUrl]);

    expect(list.first, aliUrl);
    expect(list[1], cosUrl);
    expect(
      list.any((u) => u.contains('upos-sz-mirrorhw.bilivideo.com')),
      isTrue,
    );
    expect(
      list.any((u) => u.contains('upos-sz-mirror08c.bilivideo.com')),
      isTrue,
    );
    final hosts = list.map((u) => Uri.parse(u).host).toList();
    expect(hosts.toSet().length, hosts.length);
  });

  test('stepped cooldown escalates on repeated failures and resets on smooth playback', () {
    var now = DateTime(2026, 1, 1, 12, 0, 0);
    CdnAutoSelector.clock = () => now;

    // 第 1 次卡顿：3 分钟冷却
    CdnAutoSelector.recordPlaybackFailure(aliUrl, isStall: true);
    expect(CdnAutoSelector.isHostPenalized('upos-sz-mirrorali.bilivideo.com'), isTrue);
    now = now.add(const Duration(minutes: 4));
    expect(CdnAutoSelector.isHostPenalized('upos-sz-mirrorali.bilivideo.com'), isFalse);

    // 第 2 次失败：10 分钟冷却
    CdnAutoSelector.recordPlaybackFailure(aliUrl, isStall: false);
    now = now.add(const Duration(minutes: 5));
    expect(CdnAutoSelector.isHostPenalized('upos-sz-mirrorali.bilivideo.com'), isTrue);
    now = now.add(const Duration(minutes: 6));
    expect(CdnAutoSelector.isHostPenalized('upos-sz-mirrorali.bilivideo.com'), isFalse);

    // 冷却过期后仍有连续失败软惩罚，排在未失败节点之后
    final afterCooldown = CdnAutoSelector.buildCandidates([aliUrl, cosUrl]);
    expect(afterCooldown.first, cosUrl);

    // 真实流畅播放后恢复权重并清零连续失败
    CdnAutoSelector.recordPlaybackSuccess(aliUrl, weight: 3.0);
    CdnAutoSelector.recordPlaybackStart(aliUrl, ttffMs: 350);
    expect(CdnAutoSelector.learnedWeightForUrl(aliUrl), greaterThan(60.0));
  });

  test('cellular skips probing and learns from real playback feedback with persistence', () async {
    var now = DateTime(2026, 1, 1, 12, 0, 0);
    CdnAutoSelector.clock = () => now;
    CdnAutoSelector.isWiFiChecker = () async => false;

    var probeCalls = 0;
    CdnAutoSelector.customProbeRunner = (_) async {
      probeCalls++;
      return 5000.0;
    };

    final initial = await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);
    expect(probeCalls, 0);
    expect(CdnAutoSelector.currentBucket, 'cellular');
    expect(initial.first, aliUrl);

    // 蜂窝网下 cos 连续流畅播放 + 快起播，ali 出现卡顿
    CdnAutoSelector.recordPlaybackFailure(aliUrl, isStall: true);
    CdnAutoSelector.recordPlaybackStart(cosUrl, ttffMs: 400);
    CdnAutoSelector.recordPlaybackSuccess(cosUrl);
    await CdnAutoSelector.flushPersistForTest();
    expect(fakeStorage, isNotNull);

    // 模拟杀后台重启 App：保留 fakeStorage，重置内存状态
    CdnAutoSelector.resetForTest(keepStorage: true);
    CdnAutoSelector.clock = () => now.add(const Duration(minutes: 30));
    CdnAutoSelector.isWiFiChecker = () async => false;

    final afterRestart = await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);
    expect(afterRestart.first, cosUrl);
  });

  test('Wi-Fi probes on cold start, ranks fastest + reliable, and isolates from cellular bucket', () async {
    var now = DateTime(2026, 1, 1, 12, 0, 0);
    CdnAutoSelector.clock = () => now;
    CdnAutoSelector.isWiFiChecker = () async => true;

    var probeCalls = 0;
    CdnAutoSelector.customProbeRunner = (url) async {
      probeCalls++;
      final host = Uri.parse(url).host;
      return switch (host) {
        'upos-sz-mirrorali.bilivideo.com' => 800.0,
        'upos-sz-mirrorcos.bilivideo.com' => 1500.0,
        'upos-sz-mirrorhw.bilivideo.com' => 4200.0,
        _ => 600.0,
      };
    };

    final firstRun = await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);
    expect(probeCalls, greaterThan(0));
    expect(Uri.parse(firstRun.first).host, 'upos-sz-mirrorhw.bilivideo.com');
    expect(
      CdnAutoSelector.formatActiveRoute(
        firstRun.first,
        index: 0,
        total: firstRun.length,
      ),
      contains('hw (1/${firstRun.length}, 4.1MB/s,'),
    );

    // 真实卡顿（哪怕之前 64KB 探针很快）应立刻拉低 hw 权重，切换到 cos
    CdnAutoSelector.recordPlaybackFailure(hwUrl, isStall: true);
    final afterStall = CdnAutoSelector.buildCandidates([aliUrl, cosUrl]);
    expect(Uri.parse(afterStall.first).host, 'upos-sz-mirrorcos.bilivideo.com');

    // 切到蜂窝桶后，Wi-Fi 的探针和卡顿不会污染蜂窝桶
    CdnAutoSelector.isWiFiChecker = () async => false;
    final cellularRun = await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);
    expect(CdnAutoSelector.currentBucket, 'cellular');
    expect(cellularRun.first, aliUrl);
  });

  test('time decay gradually restores old failures', () {
    var now = DateTime(2026, 1, 1, 12, 0, 0);
    CdnAutoSelector.clock = () => now;

    CdnAutoSelector.recordPlaybackFailure(aliUrl, isStall: false);
    final wImmediately = CdnAutoSelector.learnedWeightForUrl(aliUrl)!;

    // 24 小时后失败记录和连续失败计数应明显衰减回升
    now = now.add(const Duration(hours: 24));
    final wAfterDay = CdnAutoSelector.learnedWeightForUrl(aliUrl)!;
    expect(wAfterDay, greaterThan(wImmediately + 10.0));
  });

  test('manual CDN selection overrides learned ranking until failure', () async {
    CdnAutoSelector.isWiFiChecker = () async => true;
    CdnAutoSelector.customProbeRunner = (url) async {
      final host = Uri.parse(url).host;
      return host == 'upos-sz-mirrorhw.bilivideo.com' ? 5000.0 : 500.0;
    };

    await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);

    VideoUtils.cdnService = CDNService.ali;
    CdnAutoSelector.onManualCdnSelected(CDNService.ali);
    final manualList = CdnAutoSelector.buildCandidates([aliUrl, cosUrl]);
    expect(Uri.parse(manualList.first).host, 'upos-sz-mirrorali.bilivideo.com');

    CdnAutoSelector.recordPlaybackFailure(aliUrl, isStall: true);
    final fallbackList = CdnAutoSelector.buildCandidates([aliUrl, cosUrl]);
    expect(Uri.parse(fallbackList.first).host, 'upos-sz-mirrorhw.bilivideo.com');
  });

  test('preserves Akamai URL signature and skips domestic probing when Akamai selected', () async {
    var probeCalls = 0;
    CdnAutoSelector.isWiFiChecker = () async => true;
    CdnAutoSelector.customProbeRunner = (_) async {
      probeCalls++;
      return 3000.0;
    };

    VideoUtils.cdnService = CDNService.akamai;
    final list = await CdnAutoSelector.resolveVideoCandidates([aliUrl, akamaiUrl]);
    expect(probeCalls, 0);
    expect(list.first, akamaiUrl);
  });
}
