import '../../../core/ui/desktop_text_selection.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/gestures.dart'
    show GestureBinding, computePanSlop, kPrimaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderEditable, RenderEditablePainter, RenderProxyBox;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart' show HardwareKeyboard;

import '../../../core/theme/app_theme.dart';
import '../../../core/theme/editor_theme.dart';
import '../data/suggestions.dart' show transCacheRev;
import '../editor_models.dart';
import '../chrome_scroll.dart';
import 'rich_tag_controller.dart';
import 'editor_body.dart';
import 'immediate_fold_tap.dart';

/// 行距分配策略:注音行高(2.0)默认按**比例**分配行距,会把绝大部分行距塞到
/// 基线**上方**(升部权重远大于降部),基线下方几乎不留白——结果正文连同权重
/// 底色被压到行槽下半部,上方空一截,看着「偏下」。改为 even(均分):正文回到
/// 行槽垂直居中,权重底色随之居中,译文改用基线下方那半行距落位。
/// TextField 与权重底色层 / 注音层三者必须共用同款,否则垂直不同构、底色再度错位。
const TextHeightBehavior _kEvenLeading = TextHeightBehavior(
  leadingDistribution: TextLeadingDistribution.even,
);

/// 表面 · 注音流(光标驱动富文本):
/// 一个真正可编辑的 [TextField](光标点哪改哪、词内可改字、权重原样显示),
/// 下叠 [_FuriganaPainter],按每枚标签**名字范围**把中文当「注音」画在下方。
/// 二者共用同一套文本布局,故翻译与词严格对齐。
/// (排序模式由 SortChipsView 整体替换本视图,这里不再承担排序职责。)
class AnnotatedField extends StatefulWidget {
  const AnnotatedField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.hint,
    this.showTrans = true,
    this.showWeightWash = true,
    this.fontSize = 16,
    this.onCursorDrag,
    this.scrollController,
    this.onFoldTap,
    this.onFoldDoubleTap,
    this.scrollable = true,
    this.minLines,
    this.padding = const EdgeInsets.fromLTRB(16, 2, 16, 24),
  });

  final RichTagController controller;
  final FocusNode focusNode;
  final String hint;
  final bool scrollable;
  final int? minLines;
  final EdgeInsets padding;

  /// 注音翻译开关(编辑器设置):关=摘除注音层,行高收紧不再为译文留白。
  final bool showTrans;

  /// 权重底色开关(编辑器设置):关=整层摘除,正文回到纯文本。
  final bool showWeightWash;

  /// 正文字号(编辑器设置):TextField 与注音测量层必须同字号(布局同构)。
  final double fontSize;

  /// 正在拖水滴手柄挪光标 / 拽选区:true=起拖,false=松手。
  /// 页面据此把吸底的词条栏收起来 —— 拖光标时它正好压在手指下方那一片。
  final ValueChanged<bool>? onCursorDrag;

  final ScrollController? scrollController;

  /// Single click inspects the block at its screen bounds; only a double click unfolds.
  final void Function(String name, Rect anchor)? onFoldTap;
  final ValueChanged<String>? onFoldDoubleTap;

  @override
  State<AnnotatedField> createState() => AnnotatedFieldState();
}

class AnnotatedFieldState extends State<AnnotatedField>
    with SingleTickerProviderStateMixin {
  /// 底色层 / 注音层是按设置条件挂进 Stack 的,开关一动 TextField 的兄弟下标
  /// 就变了 —— 没有这把全局 key,框架会按位置改嫁,把输入框连同焦点和选区
  /// 一起重建。
  final _fieldKey = GlobalKey();
  final _foldTap = ImmediateFoldTap();
  // The editor's outer viewport owns scrolling. A freshly mounted TextField
  // must not restore the sidebar's PageStorage offset, then animate back to
  // zero while the separately painted weights/translations stay in place.
  final _textScroll = ScrollController(keepScrollOffset: false);
  final _editablePainter = _AnnotatedEditablePainter();
  RenderEditable? _attachedEditable;
  bool _foldHitSyncPending = false;

  void _attachEditable(RenderEditable editable) {
    if (_attachedEditable != null &&
        _attachedEditable != editable &&
        _attachedEditable!.attached &&
        _attachedEditable!.painter == _editablePainter) {
      _attachedEditable!.painter = null;
    }
    _attachedEditable = editable;
    if (editable.painter != _editablePainter) {
      editable.painter = _editablePainter;
    }
  }

  void _scheduleFoldHitSync() {
    if (_foldHitSyncPending || !mounted) return;
    _foldHitSyncPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _foldHitSyncPending = false;
      if (mounted) setState(() {});
    });
  }

  RenderEditable? _editable() {
    RenderEditable? render;
    void visit(RenderObject child) {
      if (child is RenderEditable) {
        render = child;
      } else {
        child.visitChildren(visit);
      }
    }

    final field = _fieldKey.currentContext?.findRenderObject();
    if (field != null) visit(field);
    return render;
  }

  /// Current caret/selection end in global coordinates, after text layout.
  Rect? selectionAnchor() {
    final editable = _editable();
    final selection = widget.controller.selection;
    if (editable == null || !editable.hasSize || !selection.isValid) {
      return null;
    }
    final caret = editable.getLocalRectForCaret(
      TextPosition(
        offset: selection.extentOffset.clamp(0, widget.controller.text.length),
        affinity: selection.affinity,
      ),
    );
    return Rect.fromPoints(
      editable.localToGlobal(caret.topLeft),
      editable.localToGlobal(caret.bottomRight),
    );
  }

  /// Use the visual line under the caret when a long token wraps.
  Rect? tokenAnchor(Tok token) {
    final render = _editable();
    final caret = selectionAnchor();
    if (render == null || caret == null) return caret;
    final boxes = render.getBoxesForSelection(
      TextSelection(baseOffset: token.nameStart, extentOffset: token.nameEnd),
    );
    for (final box in boxes) {
      final rect = box.toRect();
      final global = Rect.fromPoints(
        render.localToGlobal(rect.topLeft),
        render.localToGlobal(rect.bottomRight),
      );
      if (global.top <= caret.center.dy && global.bottom >= caret.center.dy) {
        return global;
      }
    }
    return caret;
  }

  late final _handles = _WatchedHandles(this);

  // Flutter compensates a text drag using only the nearest Scrollable. In the
  // sidebar that is often a stationary, shrink-wrapped reorder list, while the
  // outer sidebar actually moves. Keep the text origin instead of a screen
  // origin so a long selection can extend across any number of viewports.
  int? _mousePointer, _mouseBase;
  Offset? _mouseDown, _mousePoint;
  String? _mouseText;
  TextRange? _mouseWordRange;
  bool _mouseShift = false;
  bool _mouseSelecting = false, _correctingMouse = false;
  bool _mouseRevealHold = false, _mouseSyncQueued = false;
  Duration? _mouseLastTick;
  late final Ticker _mouseTicker;

  void _mousePress(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.mouse ||
        event.buttons != kPrimaryButton) {
      return;
    }
    final render = _editable();
    if (render == null) return;
    _mousePointer = event.pointer;
    _mouseDown = _mousePoint = event.position;
    final selection = widget.controller.selection;
    _mouseShift = HardwareKeyboard.instance.isShiftPressed;
    _mouseWordRange = null;
    _mouseBase = _mouseShift && selection.isValid
        ? selection.baseOffset
        : render.getPositionForPoint(event.position).offset;
    _mouseText = widget.controller.text;
  }

  void _mouseMove(PointerMoveEvent event) {
    if (event.pointer != _mousePointer) return;
    if (event.buttons & kPrimaryButton == 0) {
      cancelMouseGesture();
      return;
    }
    _mousePoint = event.position;
    if (!_mouseSelecting) {
      final slop = computePanSlop(
        event.kind,
        MediaQuery.gestureSettingsOf(context),
      );
      if ((event.position - _mouseDown!).distance <= slop) return;
      // A double-click has already selected a word on pointer down. Preserve
      // that granularity while extending it, rather than cutting through it.
      final selection = widget.controller.selection;
      if (!_mouseShift &&
          selection.isValid &&
          !selection.isCollapsed &&
          selection.start <= _mouseBase! &&
          selection.end >= _mouseBase!) {
        _mouseWordRange = _editable()?.getWordBoundary(
          TextPosition(offset: _mouseBase!),
        );
        _mouseBase = _mouseWordRange?.start ?? _mouseBase;
      }
      _mouseSelecting = true;
      _setDragging(true);
      _mouseLastTick = null;
      _mouseTicker.start();
    }
    // Run after TextField's gesture recognizer has processed this same event.
    scheduleMicrotask(() {
      if (mounted && _mouseSelecting) _syncMouseSelection();
    });
  }

  void _mouseRelease(PointerEvent event) {
    if (event.pointer != _mousePointer) return;
    if (_mouseSelecting && event is PointerUpEvent) _syncMouseSelection();
    _endMouseSelection();
  }

  /// The native text recognizer and our edge scrolling belong to the same drag.
  /// Stop both before a replacement document can receive the old pointer's moves.
  void cancelMouseGesture() {
    final pointer = _mousePointer;
    if (pointer == null) return;
    GestureBinding.instance.cancelPointer(pointer);
    _endMouseSelection();
  }

  void _endMouseSelection() {
    final wasSelecting = _mouseSelecting;
    _mousePointer = _mouseBase = null;
    _mouseDown = _mousePoint = null;
    _mouseText = null;
    _mouseWordRange = null;
    _mouseSelecting = false;
    _mouseTicker.stop();
    _mouseLastTick = null;
    if (!wasSelecting) return;
    // Ignore the native caret reveal queued for this last drag frame, too.
    _mouseRevealHold = true;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _mouseRevealHold = false,
    );
    _setDragging(false);
  }

  Rect? _globalRect(BuildContext context) {
    final box = context.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
  }

  void _tickMouseSelection(Duration elapsed) {
    final previous = _mouseLastTick;
    _mouseLastTick = elapsed;
    if (!_mouseSelecting || previous == null) return;
    if (_mouseText != widget.controller.text) {
      _endMouseSelection();
      return;
    }
    final seconds = ((elapsed - previous).inMicroseconds / 1000000).clamp(
      0.0,
      .05,
    );
    final ancestors = <ScrollableState>[];
    var current = _fieldKey.currentContext;
    while (current != null) {
      final scrollable = Scrollable.maybeOf(current, axis: Axis.vertical);
      if (scrollable == null) break;
      final position = scrollable.position;
      if (position.hasContentDimensions &&
          position.physics.allowUserScrolling &&
          position.maxScrollExtent > position.minScrollExtent) {
        ancestors.add(scrollable);
      }
      current = scrollable.context;
    }
    final view = View.of(context);
    final window = Offset.zero & (view.physicalSize / view.devicePixelRatio);
    var viewport = window;
    for (final ancestor in ancestors) {
      final rect = _globalRect(ancestor.context);
      if (rect != null) viewport = viewport.intersect(rect);
    }
    final point = _mousePoint!;
    final render = _editable();
    if (!viewport.isEmpty &&
        render != null &&
        window.contains(point) &&
        point.dx >= viewport.left &&
        point.dx <= viewport.right) {
      // Crossing words horizontally at the first/last visible line must not
      // move the sidebar. Engage edge scrolling only after vertical intent.
      final dy = point.dy - _mouseDown!.dy;
      final band = math.min(
        widget.scrollable ? 48.0 : 8.0,
        viewport.height / 2,
      );
      final proximity = dy < -4 && point.dy < viewport.top + band
          ? -(viewport.top + band - point.dy) / band
          : dy > 4 && point.dy > viewport.bottom - band
          ? (point.dy - viewport.bottom + band) / band
          : 0.0;
      final delta = proximity.clamp(-1.0, 1.0) * 800 * seconds;
      final textBounds = render.localToGlobal(Offset.zero) & render.size;
      for (final ancestor in ancestors) {
        final position = ancestor.position;
        final pixels = position.pixels;
        final lower = math.max(
          position.minScrollExtent,
          pixels + textBounds.top - viewport.top - 20,
        );
        final upper = math.min(
          position.maxScrollExtent,
          pixels + textBounds.bottom - viewport.bottom + 20,
        );
        final next = delta < 0 && pixels > lower
            ? math.max(lower, pixels + delta)
            : delta > 0 && pixels < upper
            ? math.min(upper, pixels + delta)
            : pixels;
        if (next != pixels) {
          position.jumpTo(next);
          break;
        }
      }
    }
    // Also refresh when the user wheels with the button held or keeps the
    // pointer still at an edge. Geometry is read after the scroll layout.
    if (_mouseSyncQueued) return;
    _mouseSyncQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _mouseSyncQueued = false;
      if (mounted && _mouseSelecting) _syncMouseSelection();
    });
  }

  void _syncMouseSelection() {
    final render = _editable();
    if (render == null ||
        _mouseBase == null ||
        _mousePoint == null ||
        _mouseText != widget.controller.text) {
      return;
    }
    final extent = render.getPositionForPoint(_mousePoint!);
    final bounds = render.localToGlobal(Offset.zero) & render.size;
    var offset = _mousePoint!.dy < bounds.top
        ? 0
        : _mousePoint!.dy > bounds.bottom
        ? widget.controller.text.length
        : extent.offset;
    if (_mouseWordRange case final word?) {
      final forward = offset >= word.start;
      final to = render.getWordBoundary(extent);
      _mouseBase = forward ? word.start : word.end;
      if (offset > 0 && offset < widget.controller.text.length) {
        offset = forward ? to.end : to.start;
      }
    }
    final next = TextSelection(
      baseOffset: _mouseBase!,
      extentOffset: offset,
      affinity: extent.affinity,
    );
    if (next != widget.controller.selection) widget.controller.selection = next;
  }

  /// 手柄上按住的那根指头起点,以及是否已经越过 slop 判成「在拖」。
  Offset? _fingerDown;
  bool _dragging = false;

  void _setDragging(bool v) {
    if (_dragging == v) return;
    _dragging = v;
    widget.onCursorDrag?.call(v);
  }

  void _pointerDown(PointerDownEvent e) => _fingerDown = e.position;

  /// 按下不等于在拖:点手柄是弹工具栏,不该把词条栏也一起收走。走够
  /// [computePanSlop] 才算 —— 那正是框架那颗 pan 认账、光标开始跟着走的门槛。
  void _pointerMove(PointerMoveEvent e) {
    final from = _fingerDown;
    if (from == null || _dragging) return;
    final slop = computePanSlop(e.kind, MediaQuery.gestureSettingsOf(context));
    if ((e.position - from).distance > slop) _setDragging(true);
  }

  void _pointerUp() {
    _fingerDown = null;
    if (_dragging) {
      // 最后一下拖动排在帧尾的那次滚动可能松手后才跑:这一帧照样拦着,
      // 不然松手那一下会被拽去露选区末尾(见 [_HandleDragReveal])
      _revealHold = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealHold = false);
    }
    _setDragging(false);
  }

  /// 松手后还要再拦一帧,见 [_pointerUp]。
  bool _revealHold = false;

  /// 拖手柄时贴边滚动留的边距,算法照抄 `EditableText._scheduleShowCaretOnScreen`:
  /// 四边 20(TextField.scrollPadding 的默认值),底下再让出手柄。手柄尺寸与锚点
  /// 都和行高无关,行高传 0 即可。
  EdgeInsets get _revealPadding {
    final h = _handles.getHandleSize(0).height;
    final center =
        h / 2 -
        _handles.getHandleAnchor(TextSelectionHandleType.collapsed, 0).dy;
    return const EdgeInsets.all(20).copyWith(
      bottom: math.max(center + math.max(h, kMinInteractiveDimension) / 2, 20),
    );
  }

  final _keep = KeepInViewTracker();
  TextSelection? _lastSel;

  void _onController() {
    _editablePainter.syncController(
      widget.controller.text,
      widget.controller.foldBodies,
      widget.controller.foldIcons,
      transCacheRev,
    );
    if (_mousePointer != null && _mouseText != widget.controller.text) {
      cancelMouseGesture();
    }
    final selection = widget.controller.selection;
    if (_mouseSelecting &&
        !_correctingMouse &&
        selection.isValid &&
        _mouseText == widget.controller.text &&
        selection.baseOffset != _mouseBase) {
      _correctingMouse = true;
      widget.controller.selection = selection.copyWith(baseOffset: _mouseBase);
      _correctingMouse = false;
      return;
    }
    if (selection == _lastSel) return;
    _lastSel = selection;
    _keep.arm();
  }

  void _revealCaret() {
    if (_mouseSelecting || _mouseRevealHold) return;
    final point = selectionAnchor();
    final box = _fieldKey.currentContext?.findRenderObject();
    if (point == null || box is! RenderBox || !box.attached) return;
    box.showOnScreen(
      rect: _revealPadding.inflateRect(
        Rect.fromPoints(
          box.globalToLocal(point.topLeft),
          box.globalToLocal(point.bottomRight),
        ),
      ),
    );
  }

  /// 兜底:手柄只在有焦点时挂着,焦点一丢它连同上面那层 [Listener] 一起拆掉,
  /// 松手事件就没人收了 —— 不在这里补一刀,拖动态会卡住,词条栏再也不出来。
  void _onFocusChanged() {
    if (!widget.focusNode.hasFocus) {
      cancelMouseGesture();
      _pointerUp();
    }
  }

  @override
  void initState() {
    super.initState();
    _mouseTicker = createTicker(_tickMouseSelection);
    widget.focusNode.addListener(_onFocusChanged);
    _lastSel = widget.controller.selection;
    widget.controller.addListener(_onController);
  }

  @override
  void didUpdateWidget(AnnotatedField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onController);
      widget.controller.addListener(_onController);
      _lastSel = widget.controller.selection;
    }
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChanged);
      widget.focusNode.addListener(_onFocusChanged);
    }
  }

  @override
  void dispose() {
    if (_attachedEditable case final editable?) {
      if (editable.attached && editable.painter == _editablePainter) {
        editable.painter = null;
      }
      _attachedEditable = null;
    }
    _editablePainter.dispose();
    _foldTap.reset();
    _mouseTicker.dispose();
    _textScroll.dispose();
    widget.focusNode.removeListener(_onFocusChanged);
    widget.controller.removeListener(_onController);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final pal = context.editor;
    final scaler = MediaQuery.textScalerOf(context);
    // TextField merges its style with bodyLarge (M3). The paint layers must
    // inherit the same font family/fallbacks, or highlights wrap at other words.
    final theme = Theme.of(context);
    final inputStyle = theme.useMaterial3
        ? context.texts.bodyLarge!
        : context.texts.titleMedium!;
    final base = inputStyle
        .merge(kEditorBaseStyle)
        .copyWith(
          fontSize: widget.fontSize,
          height: widget.showTrans ? null : 1.5,
        );
    final textStyle = base.copyWith(color: scheme.onSurface);
    _editablePainter.configure(
      text: widget.controller.text,
      foldBodies: widget.controller.foldBodies,
      foldIcons: widget.controller.foldIcons,
      iconColor: scheme.primary,
      disabledIconColor: scheme.outline,
      foldTitleColor: scheme.primary.withValues(alpha: .16),
      foldDisabledTitleColor: scheme.onSurface.withValues(alpha: .12),
      base: textStyle,
      showTrans: widget.showTrans,
      showWeightWash: widget.showWeightWash,
      pal: pal,
      sdWash: scheme.tertiary,
      disabledWash: scheme.onSurface,
      transColor: scheme.onSurfaceVariant,
      revision: transCacheRev,
    );
    if (_editable() case final editable?) {
      _attachEditable(editable);
    }

    return NotificationListener<Notification>(
      onNotification: (n) {
        if (widget.scrollable && _keep.update(n)) _revealCaret();
        return false;
      },
      child: EditorBody(
        controller: widget.scrollController,
        // 一屏放得下也照样接拖动:编辑页滚动收起顶栏后,靠「顶上往下拽」
        // 放出来(见 ChromeScrollTracker)
        scrollable: widget.scrollable,
        // 顶部只留 2:第一行 2 倍行高自带约 6 的上半行距,再多就和顶栏隔得太开
        padding: widget.padding,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            return Stack(
              children: [
                // EditableText 无 textHeightBehavior 直参,靠 DefaultTextHeightBehavior
                // 下发 even——高亮/注音直接挂在 RenderEditable.painter 上复用同一套排版。
                Listener(
                  onPointerDown: _mousePress,
                  onPointerMove: _mouseMove,
                  onPointerUp: _mouseRelease,
                  onPointerCancel: _mouseRelease,
                  child: _HandleDragReveal(
                    active: () => _dragging || _revealHold,
                    mouseActive: () =>
                        _mousePointer != null || _mouseRevealHold,
                    padding: _revealPadding,
                    onAttachEditable: _attachEditable,
                    child: DefaultTextHeightBehavior(
                      textHeightBehavior: _kEvenLeading,
                      child: TextField(
                        contextMenuBuilder: DesktopTextSelection.contextMenu,
                        inputFormatters: [
                          DesktopSelectionFormatter(widget.controller),
                        ],
                        key: _fieldKey,
                        controller: widget.controller,
                        scrollController: _textScroll,
                        focusNode: widget.focusNode,
                        style: textStyle,
                        maxLines: null,
                        minLines: widget.minLines,
                        scrollPhysics: widget.scrollable
                            ? null
                            : const NeverScrollableScrollPhysics(),
                        cursorColor: pal.cursor,
                        cursorWidth: _kCursorWidth,
                        selectionControls: _handles,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.newline,
                        decoration: InputDecoration(
                          isDense: true,
                          filled: false,
                          isCollapsed: true,
                          contentPadding: EdgeInsets.zero,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          disabledBorder: InputBorder.none,
                          errorBorder: InputBorder.none,
                          focusedErrorBorder: InputBorder.none,
                          hintText: widget.hint,
                          hintStyle: base.copyWith(color: scheme.outline),
                        ),
                      ),
                    ),
                  ),
                ),
                // The title hit area keeps inspection separate from caret movement.
                // 独立热区而不是靠光标落点驱动 —— 光标移动/方向键/选择经过折叠时
                // 不再误触发;矩形之外没有 widget,点击照常穿透给 TextField 定位
                // 光标。优先复用 RenderEditable 实际排版盒,首次构帧未排版时回退并
                // 于帧末同步对齐。
                Positioned.fill(
                  child: AnimatedBuilder(
                    animation: widget.controller,
                    builder: (hitBuildContext, _) {
                      final refs = parseFoldRefs(
                        widget.controller.text,
                        widget.controller.foldBodies,
                      );
                      if (refs.isEmpty || width <= 0) {
                        return const SizedBox.shrink();
                      }
                      final editable = _editable();
                      final editableAligned =
                          editable != null &&
                          editable.hasSize &&
                          editable.text?.toPlainText() ==
                              widget.controller.text &&
                          (editable.constraints.maxWidth - width).abs() < 0.5;
                      if (!editableAligned) _scheduleFoldHitSync();
                      final rects = _foldTitleRects(
                        refs: refs,
                        editable: editableAligned ? editable : null,
                        fallbackSpan: editableAligned
                            ? null
                            : widget.controller.buildTextSpan(
                                context: hitBuildContext,
                                style: textStyle,
                                withComposing: false,
                              ),
                        maxWidth: math.max(0.0, width - _kCaretMargin),
                        scaler: scaler,
                      );
                      if (rects.isEmpty) return const SizedBox.shrink();
                      return Stack(
                        children: [
                          for (final (name, r) in rects)
                            Positioned(
                              left: r.left,
                              top: r.top,
                              width: r.width,
                              height: r.height,
                              child: Builder(
                                builder: (hitContext) {
                                  void inspect() {
                                    final box =
                                        hitContext.findRenderObject()
                                            as RenderBox;
                                    widget.onFoldTap?.call(
                                      name,
                                      box.localToGlobal(Offset.zero) & box.size,
                                    );
                                  }

                                  return GestureDetector(
                                    key: ValueKey(
                                      'fold-hit-$name-${r.top}-${r.left}',
                                    ),
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () => _foldTap.activate(inspect),
                                    onTapUp: (details) => _foldTap(
                                      target: name,
                                      details: details,
                                      inspect: inspect,
                                      unfold: widget.onFoldDoubleTap == null
                                          ? null
                                          : () => widget.onFoldDoubleTap!(name),
                                    ),
                                    onTapCancel: _foldTap.reset,
                                  );
                                },
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 拖手柄时,贴边滚动只跟着**挪动的那一端**走。
///
/// 安卓上拖起点手柄,框架每挪一下滚两次:当场把起点拉进视口(往上,
/// `_bringIntoViewBySelectionState`),帧尾再带动画滚一次去露「选区末尾」
/// (`_scheduleShowCaretOnScreen`:base 在前就露最后一段)—— 可拖起点时 base 照样
/// 在前,露的是没动的那一头(往下)。一上一下,往上划选就来回抽。往下拖时两次都
/// 指向末尾,所以只坏往上这一边。
///
/// 拖动期间:带动画的那次丢掉,当场那次补上框架原本会留的边距 —— 往下拖、拖单个
/// 光标,最后停的位置和原来一样。
class _HandleDragReveal extends SingleChildRenderObjectWidget {
  const _HandleDragReveal({
    required this.active,
    required this.mouseActive,
    required this.padding,
    required this.onAttachEditable,
    super.child,
  });

  /// 现读,不等重建:拖动状态由手柄上的 [Listener] 同步改,框架的滚动请求紧跟着就到。
  final bool Function() active;
  final bool Function() mouseActive;
  final EdgeInsets padding;
  final ValueChanged<RenderEditable> onAttachEditable;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderHandleDragReveal(active, mouseActive, padding, onAttachEditable);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderHandleDragReveal renderObject,
  ) {
    renderObject
      ..active = active
      ..mouseActive = mouseActive
      ..padding = padding
      ..onAttachEditable = onAttachEditable;
  }
}

class _RenderHandleDragReveal extends RenderProxyBox {
  _RenderHandleDragReveal(
    this.active,
    this.mouseActive,
    this.padding,
    this.onAttachEditable,
  );

  bool Function() active;
  bool Function() mouseActive;
  EdgeInsets padding;
  ValueChanged<RenderEditable> onAttachEditable;

  RenderEditable? _findEditable(RenderObject? root) {
    RenderEditable? found;
    void visit(RenderObject node) {
      if (found != null) return;
      if (node is RenderEditable) {
        found = node;
      } else {
        node.visitChildren(visit);
      }
    }

    if (root != null) visit(root);
    return found;
  }

  @override
  void performLayout() {
    if (_findEditable(child) case final editable?) {
      onAttachEditable(editable);
    }
    super.performLayout();
  }

  @override
  void showOnScreen({
    RenderObject? descendant,
    Rect? rect,
    Duration duration = Duration.zero,
    Curve curve = Curves.ease,
  }) {
    if (mouseActive()) return;
    if (active()) {
      if (duration > Duration.zero) return;
      if (rect != null) rect = padding.inflateRect(rect);
    }
    super.showOnScreen(
      descendant: descendant,
      rect: rect,
      duration: duration,
      curve: curve,
    );
  }
}

const _kCursorWidth = 2.0;

/// RenderEditable 的 _caretMargin = cursorWidth + _kCaretGap(1)。
const _kCaretMargin = _kCursorWidth + 1.0;

/// 手柄的触摸盒。框架会把手柄的可点区域补到 [kMinInteractiveDimension] 见方,
/// 补出来的那圈内边距不属于 buildHandle 返回的 widget —— 而 [Listener] 只收
/// 落在自己身上的指头。所以报 48、自己居中放本体,整块触摸盒都在观察范围内。
const _kHandleTouch = kMinInteractiveDimension;

/// 观察手柄:外观、拖动手感、放大镜、点击弹工具栏,全都是框架原样那一套。
///
/// 这里只多套一层 [Listener] —— 它不进手势竞技场,不和框架那颗 pan 抢,
/// 纯粹是「有没有指头在手柄上拖」的探针,拿来通知页面把词条栏收起来。
class _WatchedHandles extends MaterialTextSelectionControls
    with TextSelectionHandleControls {
  _WatchedHandles(this.owner);

  final AnnotatedFieldState owner;

  @override
  Size getHandleSize(double textLineHeight) =>
      const Size(_kHandleTouch, _kHandleTouch);

  @override
  Offset getHandleAnchor(TextSelectionHandleType type, double textLineHeight) =>
      super.getHandleAnchor(type, textLineHeight) + _inset(textLineHeight);

  @override
  Widget buildHandle(
    BuildContext context,
    TextSelectionHandleType type,
    double textHeight, [
    VoidCallback? onTap,
  ]) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: owner._pointerDown,
      onPointerMove: owner._pointerMove,
      onPointerUp: (_) => owner._pointerUp(),
      onPointerCancel: (_) => owner._pointerUp(),
      child: SizedBox.square(
        dimension: _kHandleTouch,
        child: Center(
          child: super.buildHandle(context, type, textHeight, onTap),
        ),
      ),
    );
  }

  /// 本体居中放进触摸盒后,锚点(与光标重合的那个点)要跟着往右下挪这么多。
  Offset _inset(double textLineHeight) {
    final glyph = super.getHandleSize(textLineHeight);
    return Offset(
      (_kHandleTouch - glyph.width) / 2,
      (_kHandleTouch - glyph.height) / 2,
    );
  }
}

/// 折叠标题 `#名字` 的命中矩形(跨行则多条)→ (名字, 热区矩形)。
/// 优先直接读取 [RenderEditable] 实际排版盒,未排版时使用同款切分 span 回退,
/// 并竖向放宽 4px(clamp 至 >= 0) 让窄标题更易点击。
List<(String, Rect)> _foldTitleRects({
  required List<FoldRef> refs,
  RenderEditable? editable,
  InlineSpan? fallbackSpan,
  required double maxWidth,
  required TextScaler scaler,
}) {
  if (refs.isEmpty || (editable == null && maxWidth <= 0)) return const [];
  final out = <(String, Rect)>[];
  if (editable != null) {
    for (final r0 in refs) {
      final (a, b) = r0.titleRange;
      for (final box in editable.getBoxesForSelection(
        TextSelection(baseOffset: a, extentOffset: b),
      )) {
        final raw = box.toRect();
        if (raw.width <= 0.5) continue;
        final top = math.max(0.0, raw.top - 4.0);
        out.add((
          r0.name,
          Rect.fromLTRB(raw.left, top, raw.right, raw.bottom + 4.0),
        ));
      }
    }
    return out;
  }
  final tp = TextPainter(
    text: fallbackSpan,
    textDirection: TextDirection.ltr,
    textScaler: scaler,
    textHeightBehavior: _kEvenLeading,
    maxLines: null,
  )..layout(maxWidth: maxWidth);
  for (final r0 in refs) {
    final (a, b) = r0.titleRange;
    for (final box in tp.getBoxesForSelection(
      TextSelection(baseOffset: a, extentOffset: b),
    )) {
      final raw = box.toRect();
      if (raw.width <= 0.5) continue;
      final top = math.max(0.0, raw.top - 4.0);
      out.add((
        r0.name,
        Rect.fromLTRB(raw.left, top, raw.right, raw.bottom + 4.0),
      ));
    }
  }
  tp.dispose();
  return out;
}

/// 直接挂载到 [RenderEditable.painter] 的绘制器：与正文共用同一套 TextPainter
/// 排版与 `_paintOffset`，按「折叠底纹 -> 权重/警示/禁用底色 -> 译文注音」三遍
/// 绘制，消除独立 TextPainter 切分 span 不一致造成的断行与横向偏移。
class _AnnotatedEditablePainter extends RenderEditablePainter {
  String _text = '';
  Map<String, String> _foldBodies = const {};
  Map<String, IconData> _foldIcons = const {};
  Color _iconColor = Colors.transparent;
  Color _disabledIconColor = Colors.transparent;
  Color _foldTitleColor = Colors.transparent;
  Color _foldDisabledTitleColor = Colors.transparent;
  TextStyle _base = kEditorBaseStyle;
  bool _showTrans = true;
  bool _showWeightWash = true;
  EditorPalette _pal = EditorPalette.light;
  Color _sdWash = Colors.transparent;
  Color _disabledWash = Colors.transparent;
  Color _transColor = Colors.transparent;
  int _revision = 0;

  static const _vPad = 1.5;
  static const _radius = Radius.circular(4);
  static const _transGap = 1.0;

  void configure({
    required String text,
    required Map<String, String> foldBodies,
    required Map<String, IconData> foldIcons,
    required Color iconColor,
    required Color disabledIconColor,
    required Color foldTitleColor,
    required Color foldDisabledTitleColor,
    required TextStyle base,
    required bool showTrans,
    required bool showWeightWash,
    required EditorPalette pal,
    required Color sdWash,
    required Color disabledWash,
    required Color transColor,
    required int revision,
  }) {
    final changed =
        _text != text ||
        !mapEquals(_foldBodies, foldBodies) ||
        !mapEquals(_foldIcons, foldIcons) ||
        _iconColor != iconColor ||
        _disabledIconColor != disabledIconColor ||
        _foldTitleColor != foldTitleColor ||
        _foldDisabledTitleColor != foldDisabledTitleColor ||
        _base != base ||
        _showTrans != showTrans ||
        _showWeightWash != showWeightWash ||
        _pal != pal ||
        _sdWash != sdWash ||
        _disabledWash != disabledWash ||
        _transColor != transColor ||
        _revision != revision;
    if (!changed) return;
    _text = text;
    _foldBodies = Map.unmodifiable(foldBodies);
    _foldIcons = Map.unmodifiable(foldIcons);
    _iconColor = iconColor;
    _disabledIconColor = disabledIconColor;
    _foldTitleColor = foldTitleColor;
    _foldDisabledTitleColor = foldDisabledTitleColor;
    _base = base;
    _showTrans = showTrans;
    _showWeightWash = showWeightWash;
    _pal = pal;
    _sdWash = sdWash;
    _disabledWash = disabledWash;
    _transColor = transColor;
    _revision = revision;
    notifyListeners();
  }

  void syncController(
    String text,
    Map<String, String> foldBodies,
    Map<String, IconData> foldIcons,
    int revision,
  ) {
    final changed =
        _text != text ||
        !mapEquals(_foldBodies, foldBodies) ||
        !mapEquals(_foldIcons, foldIcons) ||
        _revision != revision;
    if (!changed) return;
    _text = text;
    _foldBodies = Map.unmodifiable(foldBodies);
    _foldIcons = Map.unmodifiable(foldIcons);
    _revision = revision;
    notifyListeners();
  }

  @override
  bool shouldRepaint(covariant _AnnotatedEditablePainter? old) {
    if (old == null) return true;
    return old._text != _text ||
        !mapEquals(old._foldBodies, _foldBodies) ||
        !mapEquals(old._foldIcons, _foldIcons) ||
        old._iconColor != _iconColor ||
        old._disabledIconColor != _disabledIconColor ||
        old._foldTitleColor != _foldTitleColor ||
        old._foldDisabledTitleColor != _foldDisabledTitleColor ||
        old._base != _base ||
        old._showTrans != _showTrans ||
        old._showWeightWash != _showWeightWash ||
        old._pal != _pal ||
        old._sdWash != _sdWash ||
        old._disabledWash != _disabledWash ||
        old._transColor != _transColor ||
        old._revision != _revision;
  }

  @override
  void paint(Canvas canvas, Size size, RenderEditable renderEditable) {
    final activeText = renderEditable.text?.toPlainText() ?? '';
    if (activeText.isEmpty || size.width <= 0) return;

    final scaler = renderEditable.textScaler;

    // 1. 折叠底纹与图标
    final refs = parseFoldRefs(activeText, _foldBodies);
    if (refs.isNotEmpty) {
      final foldPaint = Paint();
      for (final r0 in refs) {
        final disabled = foldBodyDisabled(_foldBodies[r0.name]!);
        foldPaint.color = disabled ? _foldDisabledTitleColor : _foldTitleColor;
        final (a, b) = r0.titleRange;
        for (final box in renderEditable.getBoxesForSelection(
          TextSelection(baseOffset: a, extentOffset: b),
        )) {
          final r = box.toRect();
          if (r.width <= 0.5) continue;
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTRB(
                r.left - 3,
                r.top - 1.5,
                r.right + 3,
                r.bottom + 1.5,
              ),
              const Radius.circular(5),
            ),
            foldPaint,
          );
        }
        if (_foldIcons[r0.name] case final icon?) {
          final cell = renderEditable
              .getBoxesForSelection(
                TextSelection(baseOffset: a + 1, extentOffset: a + 2),
              )
              .firstOrNull
              ?.toRect();
          if (cell == null || cell.width <= 0) continue;
          final glyph = TextPainter(
            text: TextSpan(
              text: String.fromCharCode(icon.codePoint),
              style: TextStyle(
                fontFamily: icon.fontFamily,
                package: icon.fontPackage,
                fontSize: math.min(
                  cell.width,
                  scaler.scale(_base.fontSize ?? 16),
                ),
                height: 1,
                color: disabled ? _disabledIconColor : _iconColor,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          glyph.paint(
            canvas,
            cell.center - Offset(glyph.width / 2, glyph.height / 2),
          );
          glyph.dispose();
        }
      }
    }

    if (!_showWeightWash && !_showTrans) return;
    final spans = <WeightSpan>[];
    final toks = parseToks(
      activeText,
      weightSpans: _showWeightWash ? spans : null,
    );

    // 2. 权重底色与 SD/禁用词条叠层
    if (_showWeightWash) {
      final overlays = <(int, int, Color)>[];
      final off = <(int, int)>[];
      for (final t in toks) {
        if (t.disabled) {
          off.add((t.segStart, t.segEnd));
          overlays.add((
            t.segStart,
            t.segEnd,
            _disabledWash.withValues(alpha: .1),
          ));
          continue;
        }
        if (isSdWeightSeg(activeText.substring(t.segStart, t.segEnd))) {
          overlays.add((t.segStart, t.segEnd, _sdWash.withValues(alpha: .16)));
        }
      }
      if (spans.isNotEmpty || overlays.isNotEmpty) {
        bool isOff(int a, int b) => off.any((r) => a >= r.$1 && b <= r.$2);
        final spacing = _showTrans
            ? tagExtraSpacing(activeText, scaler, base: _base)
            : const <int, double>{};

        void drawRange(int start, int end, Color color) {
          if (end <= start) return;
          final boxes = renderEditable.getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: end),
          );
          if (boxes.isEmpty) return;
          final paint = Paint()..color = color;
          final trim = spacing[end - 1] ?? 0.0;
          for (var i = 0; i < boxes.length; i++) {
            var r = boxes[i].toRect();
            if (i == boxes.length - 1 && trim > 0) {
              r = Rect.fromLTRB(
                r.left,
                r.top,
                (r.right - trim).clamp(r.left, double.infinity),
                r.bottom,
              );
            }
            if (r.width <= 0) continue;
            canvas.drawRRect(
              RRect.fromRectAndRadius(
                Rect.fromLTRB(
                  r.left - 1,
                  r.top - _vPad,
                  r.right + 1,
                  r.bottom + _vPad,
                ),
                _radius,
              ),
              paint,
            );
          }
        }

        for (final s in spans) {
          if (isOff(s.start, s.end)) continue;
          final c = _pal.weightWash(s.mult);
          if (c != null) drawRange(s.start, s.end, c);
        }
        for (final (a, b, c) in overlays) {
          drawRange(a, b, c);
        }
      }
    }

    // 3. 译文注音：复用 RenderEditable 的词面盒子，按视觉行归组并用行底向下落位
    if (!_showTrans) return;
    final maxWidth = math.max(0.0, size.width - _kCaretMargin);
    if (maxWidth <= 0) return;
    final transStyle = tagTranslationStyle(_base).copyWith(color: _transColor);

    final rawItems =
        <(double top, double bottom, double left, String tr, TextPainter tp)>[];
    for (final tok in toks) {
      final tr = tok.trans;
      if (tr == null || tr.isEmpty || tok.nameEnd <= tok.nameStart) continue;
      final boxes = renderEditable.getBoxesForSelection(
        TextSelection(baseOffset: tok.nameStart, extentOffset: tok.nameEnd),
      );
      if (boxes.isEmpty) continue;
      final tp = TextPainter(
        text: TextSpan(text: tr, style: transStyle),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
      )..layout();
      final b = (boxes.length == 1 || tp.width <= maxWidth - boxes.first.left)
          ? boxes.first
          : boxes.last;
      rawItems.add((b.top, b.bottom, b.left, tr, tp));
    }
    if (rawItems.isEmpty) return;

    rawItems.sort((a, b) => a.$1.compareTo(b.$1));
    final visualLines =
        <
          (
            double lineBottom,
            List<(double left, String tr, TextPainter tp)> row,
          )
        >[];
    for (final item in rawItems) {
      if (visualLines.isEmpty || item.$1 >= visualLines.last.$1 - 1.0) {
        visualLines.add((item.$2, [(item.$3, item.$4, item.$5)]));
      } else {
        final prev = visualLines.last;
        prev.$2.add((item.$3, item.$4, item.$5));
        visualLines[visualLines.length - 1] = (
          math.max(prev.$1, item.$2),
          prev.$2,
        );
      }
    }

    for (final (lineBottom, row) in visualLines) {
      row.sort((a, b) => a.$1.compareTo(b.$1));
      var lastRight = double.negativeInfinity;
      for (final (left, tr, tp0) in row) {
        var tp = tp0;
        var x = left;
        if (x + tp.width > maxWidth) x = maxWidth - tp.width;
        final floor = lastRight.isFinite ? lastRight + 6 : 0.0;
        if (x < floor) x = floor;
        if (x + tp.width > maxWidth) {
          tp.dispose();
          tp = TextPainter(
            text: TextSpan(text: tr, style: transStyle),
            textDirection: TextDirection.ltr,
            textScaler: scaler,
            maxLines: 1,
            ellipsis: '…',
          )..layout(maxWidth: (maxWidth - x).clamp(0.0, maxWidth));
        }
        tp.paint(canvas, Offset(x, lineBottom + _transGap));
        lastRight = x + tp.width;
        tp.dispose();
      }
    }
  }
}
