import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/rendering.dart'
    show SemanticsConfiguration, SemanticsNode, SemanticsOwner;
import 'package:flutter_test/flutter_test.dart';
import 'package:plana_app/core/platform/windows_semantics.dart';

class _RecordingBuilder implements SemanticsUpdateBuilder {
  _RecordingBuilder(this.delegate);

  final SemanticsUpdateBuilder delegate;
  final traversal = <int, List<int>>{};
  final hitTest = <int, List<int>>{};

  @override
  dynamic noSuchMethod(Invocation call) {
    if (call.memberName != #updateNode) return super.noSuchMethod(call);
    final args = call.namedArguments;
    final id = args[#id] as int;
    traversal[id] = (args[#childrenInTraversalOrder] as Int32List).toList();
    hitTest[id] = (args[#childrenInHitTestOrder] as Int32List).toList();
    return Function.apply(delegate.updateNode, call.positionalArguments, args);
  }

  @override
  void updateCustomAction({
    required int id,
    String? label,
    String? hint,
    int overrideId = -1,
  }) => delegate.updateCustomAction(
    id: id,
    label: label,
    hint: hint,
    overrideId: overrideId,
  );

  @override
  SemanticsUpdate build() => delegate.build();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Windows only receives reachable nodes and restores a reattached subtree',
    () {
      final tree = WindowsSemanticsTree();
      final alive = <int>{0, 1, 2, 3, 4};
      final writes = <int, List<int>>{};
      void node(int id, List<int> children) => tree.update(
        id,
        Int32List.fromList(children),
        (_, connected) => writes[id] = connected.toList(),
      );
      void frame() {
        writes.clear();
        final builder = SemanticsUpdateBuilder();
        tree.commit(builder, alive.contains);
        builder.build().dispose();
      }

      node(3, [4]);
      node(4, []);
      node(1, []);
      node(2, [0, 2, 90]);
      node(0, [1, 2]);
      frame();
      expect(writes, {
        0: [1, 2],
        1: [],
        2: [],
      });
      node(1, [3]);
      frame();
      expect(writes, {
        1: [3],
        3: [4],
        4: [],
      });
      node(1, []);
      node(2, [3]);
      frame();
      expect(writes, {
        1: [],
        2: [3],
        3: [4],
        4: [],
      });
      alive.remove(3);
      frame();
      expect(writes, {2: []});
      frame();
      expect(writes, isEmpty);
    },
  );

  test(
    'childrenInHitTestOrder drops detached, missing, duplicate, and cyclic nodes while keeping hit order',
    () {
      final owner = SemanticsOwner(onSemanticsUpdate: (_) {});
      addTearDown(owner.dispose);
      final root = SemanticsNode.root(owner: owner);
      // Wait: root is id 0, child nodes get sequential ids starting at 1.
      final n1 = SemanticsNode();
      final n2 = SemanticsNode();
      final n3 = SemanticsNode();
      root.updateWith(
        config: SemanticsConfiguration(),
        childrenInInversePaintOrder: [n1, n2, n3],
      );
      expect(root.id, 0);

      final tree = WindowsSemanticsTree();
      void emitNode(
        _RecordingBuilder recorder,
        SemanticsUpdateBuilder wrapper,
        int id,
        List<int> trav,
        List<int> hit,
      ) {
        wrapper.updateNode(
          id: id,
          flags: SemanticsFlags.none,
          actions: 0,
          maxValueLength: 0,
          currentValueLength: 0,
          textSelectionBase: -1,
          textSelectionExtent: -1,
          platformViewId: -1,
          scrollChildren: 0,
          scrollIndex: 0,
          traversalParent: -1,
          scrollPosition: 0,
          scrollExtentMax: 0,
          scrollExtentMin: 0,
          rect: Rect.zero,
          identifier: '',
          label: '',
          labelAttributes: const [],
          value: '',
          valueAttributes: const [],
          increasedValue: '',
          increasedValueAttributes: const [],
          decreasedValue: '',
          decreasedValueAttributes: const [],
          hint: '',
          hintAttributes: const [],
          tooltip: '',
          textDirection: TextDirection.ltr,
          transform: Float64List(16),
          hitTestTransform: Float64List(16),
          childrenInTraversalOrder: Int32List.fromList(trav),
          childrenInHitTestOrder: Int32List.fromList(hit),
          additionalActions: Int32List(0),
          controlsNodes: null,
          inputType: SemanticsInputType.none,
          locale: null,
          minValue: '0',
          maxValue: '0',
        );
      }

      final recorder1 = _RecordingBuilder(SemanticsUpdateBuilder());
      final wrapper1 = debugCreateWindowsSemanticsUpdateBuilder(
        recorder1,
        tree,
        owner,
      );
      emitNode(recorder1, wrapper1, n1.id, const [], const []);
      emitNode(recorder1, wrapper1, n2.id, const [], const []);
      emitNode(recorder1, wrapper1, n3.id, const [], const []);
      // Node 999 does not exist; duplicates of n3 and cycle 0 must be stripped,
      // while reverse hit-test order [n3, n1, n2] is preserved.
      emitNode(
        recorder1,
        wrapper1,
        0,
        [n1.id, n2.id, n3.id],
        [n3.id, 999, n1.id, n3.id, 0, n2.id],
      );
      wrapper1.build().dispose();

      expect(recorder1.traversal[0], [n1.id, n2.id, n3.id]);
      expect(recorder1.hitTest[0], [n3.id, n1.id, n2.id]);

      // Detach n2 from root in the next frame; hitTest order drops n2 as well.
      root.updateWith(
        config: SemanticsConfiguration(),
        childrenInInversePaintOrder: [n1, n3],
      );
      final recorder2 = _RecordingBuilder(SemanticsUpdateBuilder());
      final wrapper2 = debugCreateWindowsSemanticsUpdateBuilder(
        recorder2,
        tree,
        owner,
      );
      emitNode(
        recorder2,
        wrapper2,
        0,
        [n1.id, n2.id, n3.id],
        [n3.id, n2.id, n1.id],
      );
      wrapper2.build().dispose();

      expect(recorder2.traversal[0], [n1.id, n3.id]);
      expect(recorder2.hitTest[0], [n3.id, n1.id]);
    },
  );
}
