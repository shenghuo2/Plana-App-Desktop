import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:plana_app/core/theme/theme_settings.dart';

void main() {
  test(
    'desktop album drag defaults to smooth and restores all three curves',
    () {
      expect(
        ThemeSettings.fromJson({'galleryDragFeel': 'future'}).galleryDragFeel,
        GalleryDragFeel.smooth,
      );
      for (final feel in GalleryDragFeel.values) {
        final changed = const ThemeSettings().copyWith(galleryDragFeel: feel);
        expect(ThemeSettings.fromJson(changed.toJson()), changed);
      }
    },
  );

  test('法典预览默认开启，关闭后随外观设置持久化', () {
    expect(ThemeSettings.fromJson({}).codexHoverPreview, isTrue);
    final off = const ThemeSettings().copyWith(codexHoverPreview: false);
    expect(off, isNot(const ThemeSettings()));
    expect(
      ThemeSettings.fromJson(
        off.copyWith(textScale: 1.2).toJson(),
      ).codexHoverPreview,
      isFalse,
    );
  });
  test('外观设置 json 回环', () {
    const s = ThemeSettings(
      mode: ThemeMode.dark,
      seedKey: 'teal',
      textScale: 1.2,
    );
    expect(ThemeSettings.fromJson(s.toJson()), s);
  });

  test('脏数据回退默认(未知模式/未知色/类型错)', () {
    expect(
      ThemeSettings.fromJson({'mode': 'neon', 'seed': 'plaid'}),
      const ThemeSettings(),
    );
    expect(
      ThemeSettings.fromJson({'mode': 3, 'seed': 7}),
      const ThemeSettings(),
    );
    expect(ThemeSettings.fromJson({}), const ThemeSettings());
  });

  test('seed 找不到档位时回退默认档(不是列表第一个)', () {
    // 第一个是「金」,回退到那儿等于用户随便点一下就换了个不相干的色。
    expect(const ThemeSettings(seedKey: 'nope').seed.key, kDefaultSeedKey);
  });

  test('下架的档位(旧版深蓝)按脏数据回退', () {
    expect(themeSeeds.any((s) => s.key == 'blue'), isFalse);
    expect(
      ThemeSettings.fromJson({'mode': 'dark', 'seed': 'blue'}).seedKey,
      kDefaultSeedKey,
    );
  });

  test('振动开关:默认开,缺键的老存档也按开', () {
    expect(const ThemeSettings().haptics, isTrue);
    expect(ThemeSettings.fromJson({'mode': 'dark'}).haptics, isTrue);
    const off = ThemeSettings(haptics: false);
    expect(ThemeSettings.fromJson(off.toJson()).haptics, isFalse);
  });

  test('旧外观设置保留默认字号，其他修改不会重置字号', () {
    expect(ThemeSettings.fromJson({'mode': 'dark'}).textScale, 1);
    const settings = ThemeSettings(textScale: 1.2);
    expect(settings.copyWith(seedKey: 'teal').textScale, 1.2);
    expect(settings, isNot(const ThemeSettings()));
  });

  test('字号数据的类型、非有限值与上下限受到保护', () {
    for (final invalid in [null, 'large', true, double.nan, double.infinity]) {
      expect(ThemeSettings.fromJson({'textScale': invalid}).textScale, 1);
    }
    expect(ThemeSettings.fromJson({'textScale': -1}).textScale, .8);
    expect(ThemeSettings.fromJson({'textScale': 9}).textScale, 1.4);
    expect(const ThemeSettings().copyWith(textScale: double.nan).textScale, 1);
  });

  test('工具箱默认在导航栏，关闭和其他修改的偏好可恢复', () {
    expect(const ThemeSettings().showTools, isTrue);
    expect(ThemeSettings.fromJson({'mode': 'dark'}).showTools, isTrue);
    const settings = ThemeSettings(showTools: false, textScale: 1.2);
    final changed = settings.copyWith(seedKey: 'teal');
    expect(changed.showTools, isFalse);
    expect(ThemeSettings.fromJson(changed.toJson()), changed);
    expect(settings, isNot(settings.copyWith(showTools: true)));
  });

  test('桌面顶栏样式默认紧凑，非法与缺省 JSON 回退紧凑，支持标准模式持久化', () {
    expect(const ThemeSettings().topBarStyle, DesktopTopBarStyle.compact);
    expect(ThemeSettings.fromJson({}).topBarStyle, DesktopTopBarStyle.compact);
    expect(
      ThemeSettings.fromJson({'topBarStyle': 'floating'}).topBarStyle,
      DesktopTopBarStyle.compact,
    );
    expect(
      ThemeSettings.fromJson({'topBarStyle': 42}).topBarStyle,
      DesktopTopBarStyle.compact,
    );

    const standard = ThemeSettings(topBarStyle: DesktopTopBarStyle.standard);
    expect(standard, isNot(const ThemeSettings()));
    expect(ThemeSettings.fromJson(standard.toJson()), standard);
    final kept = standard.copyWith(seedKey: 'teal');
    expect(kept.topBarStyle, DesktopTopBarStyle.standard);
    expect(
      kept.copyWith(topBarStyle: DesktopTopBarStyle.compact).topBarStyle,
      DesktopTopBarStyle.compact,
    );
  });
  test('桌面提示词折叠功能默认开启，关闭偏好可以恢复且独立于移动端', () {
    expect(const ThemeSettings().collapsiblePromptCards, isTrue);
    for (final oldSettings in [
      <String, dynamic>{},
      {'compactCharCards': false},
      {'compactCharCards': true},
    ]) {
      expect(
        ThemeSettings.fromJson(oldSettings).collapsiblePromptCards,
        isTrue,
      );
    }
    const off = ThemeSettings(
      collapsiblePromptCards: false,
      compactCharCards: true,
    );
    expect(ThemeSettings.fromJson(off.toJson()), off);
    final changed = off.copyWith(textScale: 1.2);
    expect(changed.collapsiblePromptCards, isFalse);
    expect(changed.compactCharCards, isTrue);
    expect(off.copyWith(collapsiblePromptCards: true), isNot(off));
  });
  test(
    'compact character cards default off and preserve desktop preferences',
    () {
      expect(ThemeSettings.fromJson({}).compactCharCards, isFalse);
      expect(
        ThemeSettings.fromJson({'compactCharCards': 1}).compactCharCards,
        isFalse,
      );
      const settings = ThemeSettings(
        compactCharCards: true,
        textScale: 1.2,
        showTools: false,
      );
      expect(ThemeSettings.fromJson(settings.toJson()), settings);
      final changed = settings.copyWith(seedKey: 'teal');
      expect(changed.compactCharCards, isTrue);
      expect(changed.showTools, isFalse);
      expect(changed.textScale, 1.2);
      expect(settings.copyWith(compactCharCards: false), isNot(settings));
    },
  );
}
