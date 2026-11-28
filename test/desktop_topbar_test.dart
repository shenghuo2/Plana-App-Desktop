import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/platform/desktop.dart';
import 'package:plana_app/core/platform/macos_window_chrome.dart';
import 'package:plana_app/core/store/app_stores.dart';
import 'package:plana_app/core/theme/theme_settings.dart';
import 'package:plana_app/features/assistant/assistant_settings.dart';
import 'package:plana_app/features/shell/shell_state.dart';
import 'package:plana_app/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppStores stores;
  late ProviderContainer container;
  var disposed = false;

  setUp(() async {
    stores = AppStores.ephemeral();
    disposed = false;
    await stores.prefs.write(
      key: 'editor_settings',
      value: '{"enableCompletion":false}',
    );
    await stores.prefs.write(
      key: 'assistant_settings',
      value: jsonEncode(
        const AssistantSettings(introVersion: kAssistantIntroVersion).toJson(),
      ),
    );
    for (final key in const [
      'hint_grid_longpress',
      'hint_save_longpress',
      'hint_strip_swipe',
    ]) {
      await stores.prefs.write(key: key, value: '1');
    }
    container = ProviderContainer(
      overrides: [
        appStoresProvider.overrideWithValue(stores),
        desktopModeProvider.overrideWithValue(true),
      ],
    );
  });

  tearDown(() {
    if (!disposed) container.dispose();
    stores.flushNow();
  });

  Future<void> mount(
    WidgetTester tester, {
    Size size = const Size(1280, 800),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const PlanaApp()),
    );
    await tester.pumpAndSettle();
  }

  Finder key(String value) => find.byKey(ValueKey(value));

  Future<void> drainApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    stores.flushNow();
    await tester.pumpAndSettle();
    container.dispose();
    disposed = true;
  }

  testWidgets('默认紧凑顶栏高 44 且隐藏品牌区，可在外观设置中切换并持久化为标准顶栏', (tester) async {
    await mount(tester);

    expect(tester.getSize(key('desktop-top-bar')).height, 44);
    expect(key('desktop-top-bar-brand'), findsNothing);
    expect(
      tester.getSize(key('desktop-nav-$kTabCreate')).height,
      greaterThanOrEqualTo(40),
    );

    await tester.tap(key('desktop-nav-$kTabProfile'));
    await tester.pumpAndSettle();
    await tester.tap(key('profile-section-appearance'));
    await tester.pumpAndSettle();

    final toggle = key('appearance-topbar-style');
    await tester.dragUntilVisible(
      toggle,
      find.byType(ListView).last,
      const Offset(0, -320),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: toggle, matching: find.text('标准')));
    await tester.pumpAndSettle();

    expect(
      loadThemeSettings(stores.prefs).topBarStyle,
      DesktopTopBarStyle.standard,
    );
    expect(tester.getSize(key('desktop-top-bar')).height, 50);
    expect(key('desktop-top-bar-brand'), findsOneWidget);
    expect(
      find.descendant(
        of: key('desktop-top-bar-brand'),
        matching: find.text('Plana'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.descendant(of: toggle, matching: find.text('紧凑')));
    await tester.pumpAndSettle();
    expect(
      loadThemeSettings(stores.prefs).topBarStyle,
      DesktopTopBarStyle.compact,
    );
    expect(tester.getSize(key('desktop-top-bar')).height, 44);
    expect(key('desktop-top-bar-brand'), findsNothing);

    await drainApp(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'macOS 一体顶栏预留交通灯间距、响应全屏变化与拖拽双击动作',
    (tester) async {
      final calls = <String>[];
      const channel = MethodChannel(kMacOsWindowChromeChannel);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.method);
        switch (call.method) {
          case 'getState':
            return {'isFullScreen': false, 'trafficLightsWidth': 84.0};
          case 'startDrag':
          case 'doubleClickTitlebar':
            return true;
          default:
            return null;
        }
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await mount(tester);

      expect(calls, contains('getState'));
      expect(
        tester.getTopLeft(key('desktop-nav-$kTabCreate')).dx,
        closeTo(84.0, 0.1),
      );

      // Simulate dragging across the empty middle titlebar space.
      final dragArea = key('macos-window-drag-area');
      expect(dragArea, findsOneWidget);
      final dragPoint = tester.getTopRight(dragArea) - const Offset(24, -20);
      final gesture = await tester.startGesture(
        dragPoint,
        kind: ui.PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(40, 0));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(calls, contains('startDrag'));

      // Simulate double-clicking empty titlebar space.
      await tester.tapAt(dragPoint);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(dragPoint);
      await tester.pumpAndSettle();
      expect(calls, contains('doubleClickTitlebar'));

      // Native fullscreen transition removes traffic light spacing cleanly.
      final payload = const StandardMethodCodec().encodeMethodCall(
        const MethodCall('stateChanged', {
          'isFullScreen': true,
          'trafficLightsWidth': 78.0,
        }),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        kMacOsWindowChromeChannel,
        payload,
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(key('desktop-nav-$kTabCreate')).dx,
        closeTo(12.0, 0.1),
      );

      await drainApp(tester);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'Windows 平台不触发 macOS 窗口通道并保持标准左边距',
    (tester) async {
      final calls = <String>[];
      const channel = MethodChannel(kMacOsWindowChromeChannel);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await mount(tester, size: const Size(1000, 720));

      expect(calls, isEmpty);
      expect(key('macos-window-drag-area'), findsNothing);
      expect(
        tester.getTopLeft(key('desktop-nav-$kTabCreate')).dx,
        closeTo(12.0, 0.1),
      );

      await drainApp(tester);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
