import 'package:flutter_test/flutter_test.dart';
import 'package:iduanju_desktop/core/models.dart';

void main() {
  test('changedFieldsSince 只包含改动过的字段', () {
    const before = AppSettings(homeSourceOrder: ['a', 'b'], enableTvbox: true);
    const after = AppSettings(homeSourceOrder: ['b', 'a'], enableTvbox: true);

    final patch = after.changedFieldsSince(before);

    expect(patch.keys, ['homeSourceOrder']);
    expect(patch['homeSourceOrder'], ['b', 'a']);
  });

  test('没有改动时补丁为空，不会把旧值整份写回', () {
    const settings = AppSettings(showAdult: true, webdav: {'url': 'https://dav.example.com'});
    expect(settings.changedFieldsSince(settings), isEmpty);
  });

  test('autoCheckUpdate 默认开启且仅产出单字段 patch；AppReleaseInfo 正常解析', () {
    const defaults = AppSettings();
    expect(defaults.autoCheckUpdate, isTrue);
    expect(defaults.updateMirrorPrefix, isEmpty);

    final disabled = defaults.copyWith(autoCheckUpdate: false);
    final patch = disabled.changedFieldsSince(defaults);
    expect(patch, {'autoCheckUpdate': false});
    expect(AppSettings.fromJson({'autoCheckUpdate': false}).autoCheckUpdate, isFalse);
    expect(AppSettings.fromJson(const {}).autoCheckUpdate, isTrue);

    final rel = AppReleaseInfo.fromJson({
      'tag': 'v1.0.19',
      'version': '1.0.19',
      'name': 'i短剧 1.0.19',
      'notes': '支持全端更新检测',
      'assetUrl': 'https://github.com/my-name-is-alan/iDuanJu/releases/download/v1.0.19/app.dmg',
      'downloadUrl': 'https://gh-proxy.com/https://github.com/my-name-is-alan/iDuanJu/releases/download/v1.0.19/app.dmg',
      'assetName': 'iDuanJu-1.0.19-macos-arm64.dmg',
      'assetSize': 45000000,
      'sha256': 'aabb',
      'htmlUrl': 'https://github.com/my-name-is-alan/iDuanJu/releases/tag/v1.0.19',
    });
    expect(rel.version, '1.0.19');
    expect(rel.downloadUrl, contains('gh-proxy.com'));
    expect(rel.sha256, 'aabb');
  });
}
