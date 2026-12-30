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
  const akamaiUrl =
      'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/01/02/12345.m4s?hdnts=exp=999';

  setUp(() {
    CdnAutoSelector.resetForTest();
    VideoUtils.cdnService = CDNService.backupUrl;
    VideoUtils.disableAudioCDN = false;
  });

  tearDown(CdnAutoSelector.resetForTest);

  test('buildCandidates expands multi-cloud mirrors and deduplicates hosts', () {
    final list = CdnAutoSelector.buildCandidates([mcdnUrl, aliUrl, cosUrl]);

    expect(list.first, aliUrl);
    expect(list[1], cosUrl);
    // 多云池应自动补齐 hw / 08c 等不同云节点
    expect(
      list.any((u) => u.contains('upos-sz-mirrorhw.bilivideo.com')),
      isTrue,
    );
    expect(
      list.any((u) => u.contains('upos-sz-mirror08c.bilivideo.com')),
      isTrue,
    );
    // host 不重复
    final hosts = list.map((u) => Uri.parse(u).host).toList();
    expect(hosts.toSet().length, hosts.length);
  });

  test('penalizeUrl pushes bad host to tail until cooldown expires', () {
    var now = DateTime(2026, 1, 1, 12, 0, 0);
    CdnAutoSelector.clock = () => now;

    CdnAutoSelector.penalizeUrl(aliUrl);
    expect(CdnAutoSelector.isHostPenalized('upos-sz-mirrorali.bilivideo.com'), isTrue);

    final afterPenalty = CdnAutoSelector.buildCandidates([aliUrl, cosUrl]);
    expect(afterPenalty.first, cosUrl);
    expect(afterPenalty.last, aliUrl);

    // 11 分钟后冷却过期，恢复正常顺序
    now = now.add(const Duration(minutes: 11));
    expect(CdnAutoSelector.isHostPenalized('upos-sz-mirrorali.bilivideo.com'), isFalse);
    final afterExpire = CdnAutoSelector.buildCandidates([aliUrl, cosUrl]);
    expect(afterExpire.first, aliUrl);
  });

  test('resolveVideoCandidates skips probing on cellular (non-Wi-Fi)', () async {
    var probeCalls = 0;
    CdnAutoSelector.isWiFiChecker = () async => false;
    CdnAutoSelector.customProbeRunner = (url) async {
      probeCalls++;
      return 5000.0;
    };

    final list = await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);
    expect(probeCalls, 0);
    expect(list.first, aliUrl);
  });

  test('resolveVideoCandidates probes on Wi-Fi and ranks fastest host first', () async {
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
    expect(Uri.parse(firstRun[1]).host, 'upos-sz-mirrorcos.bilivideo.com');
    expect(
      CdnAutoSelector.formatActiveRoute(
        firstRun.first,
        index: 0,
        total: firstRun.length,
      ),
      'hw (1/${firstRun.length}, 4.1MB/s)',
    );

    // 缓存期内第二次调用应直接命中缓存（不再发测速请求）
    final callsAfterFirst = probeCalls;
    final secondRun = await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);
    expect(probeCalls, callsAfterFirst);
    expect(Uri.parse(secondRun.first).host, 'upos-sz-mirrorhw.bilivideo.com');

    // 网络切换后清空缓存并重新测速
    CdnAutoSelector.onNetworkChanged();
    await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);
    expect(probeCalls, greaterThan(callsAfterFirst));
  });

  test('manual CDN selection overrides probe until penalized', () async {
    CdnAutoSelector.isWiFiChecker = () async => true;
    CdnAutoSelector.customProbeRunner = (url) async {
      final host = Uri.parse(url).host;
      return host == 'upos-sz-mirrorhw.bilivideo.com' ? 5000.0 : 500.0;
    };

    await CdnAutoSelector.resolveVideoCandidates([aliUrl, cosUrl]);

    // 用户手动切到 ali，即使之前测速 hw 更快，也应立刻尊重用户手动选择
    VideoUtils.cdnService = CDNService.ali;
    CdnAutoSelector.onManualCdnSelected(CDNService.ali);
    final manualList = CdnAutoSelector.buildCandidates([aliUrl, cosUrl]);
    expect(Uri.parse(manualList.first).host, 'upos-sz-mirrorali.bilivideo.com');

    // 如果手动选的 ali 后面挂了，冷却后应立刻切回最快的 hw
    CdnAutoSelector.penalizeUrl(aliUrl);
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
