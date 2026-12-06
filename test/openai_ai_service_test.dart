import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ideaboard/ai_service.dart';
import 'package:ideaboard/board_controller.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/openai_ai_service.dart';

void main() {
  final selected = BoardObject(
    id: 'selected',
    kind: ObjectKind.text,
    bounds: const Rect.fromLTWH(10, 20, 100, 30),
    text: 'selected idea',
  );
  final unselected = BoardObject(
    id: 'unselected',
    kind: ObjectKind.text,
    bounds: const Rect.fromLTWH(200, 20, 100, 30),
    text: 'private unrelated note',
  );
  final document = BoardDocument(
    id: 'doc-1',
    name: 'Board',
    pages: [
      BoardPage(id: 'page-1', name: 'Page', objects: [selected, unselected]),
    ],
    updatedAt: DateTime.utc(2026),
    revision: 3,
  );
  AIRequest request() => AIRequest(
    document: document,
    pageId: 'page-1',
    prompt: 'Create a related idea',
    selectedIds: {'selected'},
  );
  http.Response envelope(Map<String, Object?> body) =>
      http.Response(jsonEncode(body), 200);

  test('posts selected scope to Responses API and parses output', () async {
    final generated = BoardObject(
      id: 'created',
      kind: ObjectKind.shape,
      bounds: const Rect.fromLTWH(20, 80, 120, 60),
      text: 'New idea',
    );
    http.Request? sent;
    final client = MockClient((r) async {
      sent = r;
      return envelope({
        'status': 'completed',
        'output': [
          {'type': 'reasoning', 'summary': []},
          {
            'type': 'message',
            'content': [
              {
                'type': 'output_text',
                'text': jsonEncode({
                  'explanation': 'Add a related idea',
                  'operations': [
                    {'operation': 'create', 'object': generated.toJson()},
                  ],
                }),
              },
            ],
          },
        ],
      });
    });
    addTearDown(client.close);
    final service = OpenAIAIService(
      apiKey: 'sk-test',
      model: 'gpt-test',
      client: client,
    );

    final proposal = await service.propose(request(), AICancellation());

    expect(sent!.url.toString(), 'https://api.openai.com/v1/responses');
    expect(sent!.headers['authorization'], 'Bearer sk-test');
    final body = jsonDecode(sent!.body) as Map<String, dynamic>;
    expect(body['model'], 'gpt-test');
    expect(body['store'], isFalse);
    expect(body['text']['format']['type'], 'json_object');
    expect(body['input'], contains('selected idea'));
    expect(body['input'], isNot(contains('private unrelated note')));
    expect(proposal.baseRevision, 3);
    expect(proposal.operations.single.object.id, 'created');
    expect(proposal.allowedUpdateIds, {'selected'});
  });

  test('reports API errors, incomplete output and refusals', () async {
    Future<void> expectFailure(http.Response response, String message) async {
      final client = MockClient((_) async => response);
      addTearDown(client.close);
      final service = OpenAIAIService(apiKey: 'sk-test', client: client);
      await expectLater(
        service.propose(request(), AICancellation()),
        throwsA(
          isA<AIServiceException>().having(
            (e) => e.message,
            'message',
            contains(message),
          ),
        ),
      );
    }

    await expectFailure(
      http.Response(
        jsonEncode({
          'error': {'message': 'Incorrect API key provided'},
        }),
        401,
      ),
      'OpenAI API エラー (401): Incorrect API key provided',
    );
    await expectFailure(
      envelope({'status': 'incomplete', 'output': []}),
      '途中で終了',
    );
    await expectFailure(
      envelope({
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'content': [
              {'type': 'refusal', 'refusal': 'no'},
            ],
          },
        ],
      }),
      '拒否',
    );
  });
  test('accepts a no-change answer, x/y-only ink points and names the bad '
      'operation', () async {
    Future<AIProposal> propose(Object reply) {
      final client = MockClient(
        (_) async => envelope({
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': jsonEncode(reply)},
              ],
            },
          ],
        }),
      );
      addTearDown(client.close);
      return OpenAIAIService(
        apiKey: 'sk-test',
        client: client,
      ).propose(request(), AICancellation());
    }

    final none = await propose({
      'explanation': 'Ink cannot be moved',
      'operations': <Object>[],
    });
    expect(none.operations, isEmpty);
    expect(none.explanation, 'Ink cannot be moved');

    final stroke = BoardObject(
      id: 'ink-copy',
      kind: ObjectKind.stroke,
      bounds: const Rect.fromLTWH(0, 0, 10, 10),
      points: const [InkPoint(Offset(0, 0)), InkPoint(Offset(10, 10))],
    ).toJson();
    stroke['points'] = [
      {'x': 0, 'y': 0},
      {'x': 10, 'y': 10},
    ];
    final withInk = await propose({
      'explanation': 'copy',
      'operations': [
        {'operation': 'create', 'object': stroke},
      ],
    });
    expect(
      withInk.operations.single.object.points.last.position,
      const Offset(10, 10),
    );

    await expectLater(
      propose({
        'explanation': 'bad',
        'operations': [
          {'operation': 'create', 'object': stroke},
          {
            'operation': 'create',
            'object': {...stroke, 'id': 'bad', 'color': '#ff0000'},
          },
        ],
      }),
      throwsA(
        isA<AIServiceException>().having(
          (e) => e.message,
          'message',
          contains('2件目'),
        ),
      ),
    );
  });

  test('regenerating ink hides it as a restorable source', () async {
    final ink = BoardObject(
      id: 'ink',
      kind: ObjectKind.stroke,
      bounds: const Rect.fromLTWH(0, 0, 50, 50),
      points: const [InkPoint(Offset(0, 0)), InkPoint(Offset(50, 50))],
    );
    final board = BoardDocument(
      id: 'doc-2',
      name: 'Board',
      pages: [
        BoardPage(id: 'page-1', name: 'Page', objects: [ink]),
      ],
      updatedAt: DateTime.utc(2026),
    );
    final art = [
      BoardObject(
        id: 'art-1',
        kind: ObjectKind.shape,
        shape: ShapeKind.star,
        bounds: const Rect.fromLTWH(0, 0, 50, 50),
      ).toJson(),
      BoardObject(
        id: 'art-2',
        kind: ObjectKind.stroke,
        bounds: const Rect.fromLTWH(0, 0, 50, 50),
        points: const [InkPoint(Offset(0, 50)), InkPoint(Offset(50, 0))],
      ).toJson(),
    ];
    final client = MockClient(
      (_) async => envelope({
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'content': [
              {
                'type': 'output_text',
                'text': jsonEncode({
                  'explanation': 'Artistic version',
                  'replaceSources': true,
                  'operations': [
                    for (final object in art)
                      {'operation': 'create', 'object': object},
                  ],
                }),
              },
            ],
          },
        ],
      }),
    );
    addTearDown(client.close);
    final proposal = await OpenAIAIService(apiKey: 'sk-test', client: client)
        .propose(
          AIRequest(
            document: board,
            pageId: 'page-1',
            prompt: 'Make it artistic',
            selectedIds: {'ink'},
          ),
          AICancellation(),
        );
    expect(proposal.replaceableIds, {'ink'});
    expect(proposal.replaceSources, isTrue);
    expect(
      proposal.operations.map((o) => o.object.sourceIds),
      everyElement(['ink']),
    );

    final controller = BoardController(board);
    proposal.apply(controller);
    final hidden = controller.page.objects.singleWhere((o) => o.id == 'ink');
    expect(hidden.layerId, BoardController.handwritingLayerId);
    expect(controller.isRestorable(controller.index['art-2']!), isTrue);

    controller.restoreHandwriting('art-2');
    expect(controller.page.objects.map((o) => o.id), ['ink']);
    expect(controller.page.objects.single.layerId, ink.layerId);

    controller.undo();
    expect(
      controller.index['ink']!.layerId,
      BoardController.handwritingLayerId,
    );
  });

  test('restore returns every hidden stroke shared by generated objects', () {
    final layers = BoardController.withHandwritingLayer(
      BoardPage(id: 'p', name: 'P').layers,
    );
    BoardObject ink(String id) => BoardObject(
      id: id,
      kind: ObjectKind.stroke,
      layerId: BoardController.handwritingLayerId,
      bounds: const Rect.fromLTWH(0, 0, 10, 10),
      points: const [InkPoint(Offset(0, 0)), InkPoint(Offset(10, 10))],
    );
    BoardObject result(String id, List<String> sources) => BoardObject(
      id: id,
      kind: ObjectKind.shape,
      bounds: const Rect.fromLTWH(0, 0, 10, 10),
      sourceIds: sources,
    );
    final controller = BoardController(
      BoardDocument(
        id: 'doc-3',
        name: 'Board',
        pages: [
          BoardPage(
            id: 'p',
            name: 'P',
            layers: layers,
            objects: [
              ink('a'),
              ink('b'),
              result('x', ['a']),
              result('y', ['a', 'b']),
            ],
          ),
        ],
        updatedAt: DateTime.utc(2026),
      ),
    );

    controller.restoreHandwriting('x');

    expect(controller.page.objects.map((o) => o.id), ['a', 'b']);
    expect(
      controller.page.objects.every(
        (o) => o.layerId != BoardController.handwritingLayerId,
      ),
      isTrue,
    );

    controller.undo();
    controller.select({'x'});
    controller.deleteSelection();
    expect(controller.page.objects.map((o) => o.id), ['a', 'b', 'y']);
    controller.select({'y'});
    controller.deleteSelection();
    expect(controller.page.objects, isEmpty);
  });

  test('times out while waiting for response headers', () async {
    final client = MockClient(
      (_) => Future.delayed(const Duration(seconds: 5), () => envelope({})),
    );
    addTearDown(client.close);
    final service = OpenAIAIService(
      apiKey: 'sk-test',
      client: client,
      timeout: const Duration(milliseconds: 50),
    );
    final cancellation = AICancellation();
    await expectLater(
      service.propose(request(), cancellation),
      throwsA(
        isA<AIServiceException>().having(
          (e) => e.message,
          'message',
          contains('タイムアウト'),
        ),
      ),
    );
  });
  test('transcribe uploads the memo as multipart m4a and reads text', () async {
    late http.Request sent;
    final service = OpenAIAIService(
      apiKey: 'test-key',
      client: MockClient((request) async {
        sent = request;
        return http.Response(jsonEncode({'text': ' hello memo '}), 200);
      }),
    );
    final text = await service.transcribe(
      Uint8List.fromList([1, 2, 3, 4]),
      mimeType: 'audio/mp4',
      cancellation: AICancellation(),
    );
    expect(text, 'hello memo');
    expect(sent.url.path, '/v1/audio/transcriptions');
    expect(sent.headers['authorization'], 'Bearer test-key');
    expect(sent.headers['content-type'], startsWith('multipart/form-data'));
    final body = latin1.decode(sent.bodyBytes);
    expect(body, contains('filename="memo.m4a"'));
    expect(body, contains(OpenAIAIService.transcriptionModel));
  });
}
