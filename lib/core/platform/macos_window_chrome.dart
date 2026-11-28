import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

const kMacOsWindowChromeChannel = 'plana/macos_window_chrome';

/// Runtime window geometry and fullscreen status for the merged macOS top bar.
@immutable
class MacOsWindowChromeState {
  const MacOsWindowChromeState({
    this.isFullScreen = false,
    this.trafficLightsWidth = 78.0,
  });

  final bool isFullScreen;
  final double trafficLightsWidth;

  double get leadingInset => isFullScreen ? 12.0 : trafficLightsWidth;

  factory MacOsWindowChromeState.fromMap(Map<Object?, Object?> map) {
    final fullScreen = map['isFullScreen'] == true;
    final rawWidth = map['trafficLightsWidth'];
    final width = rawWidth is num && rawWidth.isFinite
        ? rawWidth.toDouble().clamp(68.0, 96.0)
        : 78.0;
    return MacOsWindowChromeState(
      isFullScreen: fullScreen,
      trafficLightsWidth: width,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MacOsWindowChromeState &&
      other.isFullScreen == isFullScreen &&
      other.trafficLightsWidth == trafficLightsWidth;

  @override
  int get hashCode => Object.hash(isFullScreen, trafficLightsWidth);
}

final macOsWindowChromeProvider =
    NotifierProvider<MacOsWindowChromeNotifier, MacOsWindowChromeState>(
      MacOsWindowChromeNotifier.new,
    );

class MacOsWindowChromeNotifier extends Notifier<MacOsWindowChromeState> {
  static const _channel = MethodChannel(kMacOsWindowChromeChannel);
  static int _activeToken = 0;

  @override
  MacOsWindowChromeState build() {
    if (defaultTargetPlatform != TargetPlatform.macOS) {
      return const MacOsWindowChromeState();
    }
    final token = ++_activeToken;
    _channel.setMethodCallHandler((call) async {
      if (!ref.mounted || _activeToken != token) return null;
      if (call.method == 'stateChanged' && call.arguments is Map) {
        state = MacOsWindowChromeState.fromMap(
          call.arguments as Map<Object?, Object?>,
        );
      }
      return null;
    });
    ref.onDispose(() {
      if (_activeToken == token) {
        _channel.setMethodCallHandler(null);
        _activeToken = 0;
      }
    });
    unawaited(_syncInitialState(token));
    return const MacOsWindowChromeState();
  }

  Future<void> _syncInitialState(int token) async {
    try {
      final result = await _channel.invokeMethod<Object?>('getState');
      if (!ref.mounted || _activeToken != token) return;
      if (result is Map<Object?, Object?>) {
        state = MacOsWindowChromeState.fromMap(result);
      }
    } on MissingPluginException {
      // Tests and non-macOS embeds run without the native channel handler.
    } on PlatformException {
      // Keep default chrome spacing if querying native state fails.
    }
  }

  Future<void> startDrag() async {
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    try {
      await _channel.invokeMethod<bool>('startDrag');
    } on MissingPluginException {
      // No-op when running under widget tests without the macOS runner.
    } on PlatformException {
      // Ignore transient drag invocation errors.
    }
  }

  Future<void> doubleClickTitlebar() async {
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    try {
      await _channel.invokeMethod<bool>('doubleClickTitlebar');
    } on MissingPluginException {
      // No-op when running under widget tests without the macOS runner.
    } on PlatformException {
      // Ignore transient zoom/miniaturize errors.
    }
  }
}

/// Interactive drag and double-click region backed by the native macOS window.
class MacOsWindowDragArea extends ConsumerWidget {
  const MacOsWindowDragArea({super.key, this.child});

  final Widget? child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: (_) {
        unawaited(ref.read(macOsWindowChromeProvider.notifier).startDrag());
      },
      onDoubleTap: () {
        unawaited(
          ref.read(macOsWindowChromeProvider.notifier).doubleClickTitlebar(),
        );
      },
      child: child,
    );
  }
}
