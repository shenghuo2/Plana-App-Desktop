import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/theme/app_theme.dart';
import 'package:plana_app/core/theme/editor_theme.dart';
import 'package:plana_app/features/editor/data/suggestions.dart';
import 'package:plana_app/features/editor/editor_models.dart';
import 'package:plana_app/features/editor/widgets/annotated_field.dart';
import 'package:plana_app/features/editor/widgets/rich_tag_controller.dart';

class _RecordingCanvas implements Canvas {
  _RecordingCanvas() : _recorder = ui.PictureRecorder(), _inner = null {
    _inner = ui.Canvas(_recorder);
  }

  final ui.PictureRecorder _recorder;
  ui.Canvas? _inner;
  final List<(RRect rrect, Color color)> rrects = [];

  void dispose() {
    _recorder.endRecording().dispose();
  }

  @override
  void drawRRect(RRect rrect, Paint paint) {
    rrects.add((rrect, paint.color));
    _inner!.drawRRect(rrect, paint);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final target = _inner!;
    return switch (invocation.memberName) {
      #drawParagraph => target.drawParagraph(
        invocation.positionalArguments[0] as ui.Paragraph,
        invocation.positionalArguments[1] as Offset,
      ),
      #save => target.save(),
      #restore => target.restore(),
      #translate => target.translate(
        invocation.positionalArguments[0] as double,
        invocation.positionalArguments[1] as double,
      ),
      #clipRect => target.clipRect(invocation.positionalArguments[0] as Rect),
      #getSaveCount => target.getSaveCount(),
      _ => super.noSuchMethod(invocation),
    };
  }
}

void main() {
  const samplePrompt =
      '1.6::thick line::, 1.2::high saturation::, year 2025, 2::chibi::, '
      'white simple background, 1.5::think crayon line::, '
      '1.5::small character::, flat color, medium complexity, '
      '0.6::artist: 294 (ranaga)::, 0.7::artist:ishikoro24 ::, '
      'artist:miratsu_(miratsu169), -2::artist collaboration::, 1girl';

  setUp(() {
    for (final entry in const {
      'thick line': '粗线条',
      'high saturation': '高饱和度',
      'year 2025': '2025年',
      'chibi': 'Q版',
      'white simple background': '白色简单背景',
      'think crayon line': '思考 蜡笔 线条',
      'small character': '角色在画面中偏小',
      'flat color': '平涂',
      'medium complexity': '中等复杂度',
      'artist collaboration': '画师合作',
      '1girl': '单人女性',
    }.entries) {
      cacheTagMeta(entry.key, trans: entry.value);
    }
  });

  RenderEditable findEditable(WidgetTester tester) {
    RenderEditable? found;
    void visit(RenderObject node) {
      if (found != null) return;
      if (node is RenderEditable) {
        found = node;
      } else {
        node.visitChildren(visit);
      }
    }

    visit(tester.renderObject(find.byType(TextField)));
    return found!;
  }

  testWidgets(
    'weight highlights align exactly with RenderEditable across widths and translation modes',
    (tester) async {
      final controller = RichTagController(text: samplePrompt);
      final focus = FocusNode();
      addTearDown(() {
        controller.dispose();
        focus.dispose();
      });

      Future<void> pumpField({
        required double width,
        required bool showTrans,
      }) async {
        controller.showTrans = showTrans;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light().copyWith(
              extensions: const [EditorPalette.light],
            ),
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: AnnotatedField(
                    controller: controller,
                    focusNode: focus,
                    hint: 'hint',
                    showTrans: showTrans,
                    showWeightWash: true,
                    scrollable: false,
                    padding: EdgeInsets.zero,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      for (final showTrans in [true, false]) {
        for (final width in [310.0, 420.0, 260.0]) {
          await pumpField(width: width, showTrans: showTrans);
          final editable = findEditable(tester);
          final painter = editable.painter;
          expect(painter, isNotNull);

          final canvas = _RecordingCanvas();
          painter!.paint(canvas, editable.size, editable);

          final spans = <WeightSpan>[];
          parseToks(controller.text, weightSpans: spans);
          final spacing = showTrans
              ? tagExtraSpacing(
                  controller.text,
                  editable.textScaler,
                  base: Theme.of(
                    tester.element(find.byType(TextField)),
                  ).textTheme.bodyLarge!.merge(kEditorBaseStyle),
                )
              : const <int, double>{};

          final expected = <Rect>[];
          for (final s in spans) {
            final boxes = editable.getBoxesForSelection(
              TextSelection(baseOffset: s.start, extentOffset: s.end),
            );
            final trim = spacing[s.end - 1] ?? 0.0;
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
              expected.add(
                Rect.fromLTRB(
                  r.left - 1,
                  r.top - 1.5,
                  r.right + 1,
                  r.bottom + 1.5,
                ),
              );
            }
          }

          expect(canvas.rrects.length, expected.length);
          for (var i = 0; i < expected.length; i++) {
            final actual = canvas.rrects[i].$1.outerRect;
            final want = expected[i];
            expect(actual.left, closeTo(want.left, 0.01));
            expect(actual.top, closeTo(want.top, 0.01));
            expect(actual.right, closeTo(want.right, 0.01));
            expect(actual.bottom, closeTo(want.bottom, 0.01));
          }
          canvas.dispose();
          expect(tester.takeException(), isNull);
        }
      }

      final disposedEditable = findEditable(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(disposedEditable.attached, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'TextField decoration strips theme fill and borders for AnnotatedField',
    (tester) async {
      final controller = RichTagController(text: '1.2::cat::');
      final focus = FocusNode();
      addTearDown(() {
        controller.dispose();
        focus.dispose();
      });

      for (final scrollable in [true, false]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light().copyWith(
              extensions: const [EditorPalette.light],
            ),
            home: Scaffold(
              body: AnnotatedField(
                controller: controller,
                focusNode: focus,
                hint: 'hint',
                scrollable: scrollable,
              ),
            ),
          ),
        );
        await tester.pump();
        final decoration = tester
            .widget<TextField>(find.byType(TextField))
            .decoration!;
        expect(decoration.filled, isFalse);
        expect(decoration.border, InputBorder.none);
        expect(decoration.enabledBorder, InputBorder.none);
        expect(decoration.focusedBorder, InputBorder.none);
        expect(decoration.disabledBorder, InputBorder.none);
        expect(decoration.errorBorder, InputBorder.none);
        expect(decoration.focusedErrorBorder, InputBorder.none);
      }
    },
  );

  testWidgets(
    'folded blocks align pills and hit targets and survive toggling options',
    (tester) async {
      final (display, bodies) = collapseFolds(
        '<#style: 1.4::oil painting::>, 1girl',
      );
      final controller = RichTagController(text: display)..foldBodies = bodies;
      final focus = FocusNode();
      addTearDown(() {
        controller.dispose();
        focus.dispose();
      });

      Future<void> mount({
        required bool showTrans,
        required bool showWeightWash,
      }) async {
        controller.showTrans = showTrans;
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light().copyWith(
              extensions: const [EditorPalette.light],
            ),
            home: Scaffold(
              body: SizedBox(
                width: 320,
                child: AnnotatedField(
                  controller: controller,
                  focusNode: focus,
                  hint: 'hint',
                  showTrans: showTrans,
                  showWeightWash: showWeightWash,
                  scrollable: false,
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await mount(showTrans: true, showWeightWash: true);
      final editable = findEditable(tester);
      final refs = parseFoldRefs(controller.text, controller.foldBodies);
      expect(refs, hasLength(1));

      final canvas = _RecordingCanvas();
      editable.painter!.paint(canvas, editable.size, editable);
      final titleBox = editable
          .getBoxesForSelection(
            TextSelection(
              baseOffset: refs.single.titleRange.$1,
              extentOffset: refs.single.titleRange.$2,
            ),
          )
          .single
          .toRect();
      expect(canvas.rrects, isNotEmpty);
      final foldRect = canvas.rrects.first.$1.outerRect;
      expect(foldRect.left, closeTo(titleBox.left - 3, 0.01));
      expect(foldRect.right, closeTo(titleBox.right + 3, 0.01));
      canvas.dispose();

      final hitFinder = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('fold-hit-style-'),
      );
      expect(hitFinder, findsOneWidget);
      final hitRect = tester.getRect(hitFinder);
      expect(hitRect.left, closeTo(titleBox.left, 0.5));
      expect(hitRect.right, closeTo(titleBox.right, 0.5));

      await mount(showTrans: true, showWeightWash: false);
      await mount(showTrans: false, showWeightWash: true);
      controller.text = '$display, 2::smile::';
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );
}
