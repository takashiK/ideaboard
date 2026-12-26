import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ideaboard/ai_health.dart';
import 'package:ideaboard/ai_service.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/gemini_ai_service.dart';
import 'package:ideaboard/remote_ai_service.dart';

void main() {
  test(
    'sends only selected objects and binds returned actions to snapshot',
    () async {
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
      final selectedStroke = BoardObject(
        id: 'selected-stroke',
        kind: ObjectKind.stroke,
        bounds: const Rect.fromLTWH(1, 2, 8, 9),
        points: [
          const InkPoint(
            Offset(1, 2),
            pressure: 0.4,
            tilt: 0.2,
            timestamp: 123,
            device: 'stylus',
          ),
        ],
      );
      final document = BoardDocument(
        id: 'doc-1',
        name: 'Board',
        pages: [
          BoardPage(
            id: 'page-1',
            name: 'Page',
            objects: [selected, selectedStroke, unselected],
          ),
        ],
        updatedAt: DateTime.utc(2026),
        revision: 7,
      );
      final generated = BoardObject(
        id: 'created',
        kind: ObjectKind.shape,
        bounds: const Rect.fromLTWH(20, 80, 120, 60),
        text: 'New idea',
      );
      http.Request? sent;
      final client = MockClient((request) async {
        sent = request;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {
                      'text': jsonEncode({
                        'explanation': 'Add a related idea',
                        'operations': [
                          {'operation': 'create', 'object': generated.toJson()},
                        ],
                      }),
                    },
                  ],
                },
              },
            ],
          }),
          200,
        );
      });
      final service = GeminiAIService(
        apiKey: 'test-key',
        model: 'gemini-test',
        client: client,
      );
      addTearDown(client.close);

      final proposal = await service.propose(
        AIRequest(
          document: document,
          pageId: 'page-1',
          prompt: 'Create a related idea',
          selectedIds: {'selected', 'selected-stroke'},
        ),
        AICancellation(),
      );

      expect(sent!.url.host, 'generativelanguage.googleapis.com');
      expect(sent!.url.queryParameters, isEmpty);
      expect(sent!.headers['x-goog-api-key'], 'test-key');
      expect(
        jsonDecode(sent!.body)['generationConfig']['responseMimeType'],
        'application/json',
      );
      final sentContent =
          jsonDecode(sent!.body)['contents'][0]['parts'][0]['text'] as String;
      expect(sentContent, contains('selected idea'));
      expect(sentContent, isNot(contains('private unrelated note')));
      expect(sentContent, contains('"x":1.0'));
      expect(sentContent, isNot(contains('pressure')));
      expect(sentContent, isNot(contains('timestamp')));
      expect(sentContent, isNot(contains('stylus')));
      expect(proposal.documentId, document.id);
      expect(proposal.pageId, 'page-1');
      expect(proposal.baseRevision, 7);
      expect(proposal.operations.single.object.id, 'created');
      expect(proposal.allowedUpdateIds, {'selected'});
    },
  );

  test('rejects empty scope without making a network request', () async {
    final document = BoardDocument.empty();
    var sent = false;
    final client = MockClient((_) async {
      sent = true;
      return http.Response('', 500);
    });
    final service = GeminiAIService(apiKey: 'test-key', client: client);
    addTearDown(client.close);

    await expectLater(
      service.propose(
        AIRequest(
          document: document,
          pageId: document.pages.single.id,
          prompt: 'Do something',
          selectedIds: {},
        ),
        AICancellation(),
      ),
      throwsA(isA<AIServiceException>()),
    );
    expect(sent, isFalse);
  });

  test('rejects proposed updates to objects outside the selection', () async {
    final selected = BoardObject(
      id: 'selected',
      kind: ObjectKind.text,
      bounds: const Rect.fromLTWH(0, 0, 20, 20),
      text: 'selected',
    );
    final unselected = BoardObject(
      id: 'unselected',
      kind: ObjectKind.text,
      bounds: const Rect.fromLTWH(40, 0, 20, 20),
      text: 'not selected',
    );
    final document = BoardDocument(
      id: 'doc-1',
      name: 'Board',
      pages: [
        BoardPage(id: 'page-1', name: 'Page', objects: [selected, unselected]),
      ],
      updatedAt: DateTime.utc(2026),
      revision: 1,
    );
    final responseText = jsonEncode({
      'explanation': 'Modify the other object',
      'operations': [
        {
          'operation': 'update',
          'object': unselected.copyWith(text: 'changed').toJson(),
        },
      ],
    });
    final client = MockClient(
      (_) async => http.Response(
        jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': responseText},
                ],
              },
            },
          ],
        }),
        200,
      ),
    );
    final service = GeminiAIService(
      apiKey: 'test-key',
      model: 'gemini-test',
      client: client,
    );
    addTearDown(client.close);

    await expectLater(
      service.propose(
        AIRequest(
          document: document,
          pageId: 'page-1',
          prompt: 'Modify the selected object',
          selectedIds: {'selected'},
        ),
        AICancellation(),
      ),
      throwsA(isA<AIServiceException>()),
    );
  });

  test('connection test checks the configured model via GET and generates '
      'with the fast model without board instructions', () async {
    final sent = <http.Request>[];
    final client = MockClient((request) async {
      sent.add(request);
      if (request.method == 'GET') {
        return http.Response(
          jsonEncode({'name': 'models/gemini-3.8-flash'}),
          200,
        );
      }
      return http.Response(
        jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': '{"ok":true}'},
                ],
              },
            },
          ],
        }),
        200,
      );
    });
    addTearDown(client.close);
    final service = GeminiAIService(apiKey: 'test-key', client: client);

    await service.checkConnection(AICancellation());

    expect(sent.first.method, 'GET');
    expect(sent.first.url.path, '/v1beta/models/gemini-3.8-flash');
    expect(sent.first.headers['x-goog-api-key'], 'test-key');
    expect(
      sent.last.url.path,
      '/v1beta/models/${GeminiAIService.connectionTestModel}:generateContent',
    );
    expect(jsonDecode(sent.last.body), isNot(contains('systemInstruction')));
  });

  test('503 is reported as congestion and tracked per model', () async {
    final client = MockClient(
      (_) async => http.Response(
        jsonEncode({
          'error': {
            'code': 503,
            'message': 'high demand',
            'status': 'UNAVAILABLE',
          },
        }),
        503,
      ),
    );
    addTearDown(client.close);
    final document = BoardDocument(
      id: 'doc-1',
      name: 'Board',
      pages: [
        BoardPage(
          id: 'page-1',
          name: 'Page',
          objects: [
            BoardObject(
              id: 'a',
              kind: ObjectKind.text,
              bounds: const Rect.fromLTWH(0, 0, 20, 20),
              text: 'a',
            ),
          ],
        ),
      ],
      updatedAt: DateTime.utc(2026),
    );
    var now = DateTime.utc(2026, 11, 29, 12);
    final monitor = AIHealthMonitor(clock: () => now);
    final service = GeminiAIService(apiKey: 'test-key', client: client);

    try {
      await service.propose(
        AIRequest(
          document: document,
          pageId: 'page-1',
          prompt: 'Do it',
          selectedIds: {'a'},
        ),
        AICancellation(),
      );
      fail('expected congestion error');
    } on AIServiceException catch (error) {
      expect(error.kind, AIFailureKind.overloaded);
      expect(error.message, contains('混雑'));
      monitor.recordFailure('gemini', 'gemini-3.8-flash', error);
    }

    expect(
      monitor.latest('gemini', 'gemini-3.8-flash')?.state,
      AIHealthState.overloaded,
    );
    expect(monitor.describe('gemini', 'gemini-3.8-flash'), contains('混雑中'));
    expect(monitor.latest('gemini', 'other-model'), isNull);
    now = now.add(AIHealthMonitor.window + const Duration(minutes: 1));
    expect(monitor.latest('gemini', 'gemini-3.8-flash'), isNull);
  });
  test('command mode sends visible context read-only and parses delete and '
      'understanding', () async {
    BoardObject text(String id, double x) => BoardObject(
      id: id,
      kind: ObjectKind.text,
      bounds: Rect.fromLTWH(x, 0, 40, 20),
      text: 'text $id',
    );
    final document = BoardDocument(
      id: 'doc-1',
      name: 'Board',
      pages: [
        BoardPage(
          id: 'page-1',
          name: 'Page',
          objects: [text('a', 0), text('ctx', 100), text('far', 5000)],
        ),
      ],
      updatedAt: DateTime.utc(2026),
    );
    var reply = <String, Object?>{};
    final bodies = <String>[];
    final client = MockClient((request) async {
      bodies.add(
        jsonDecode(request.body)['contents'][0]['parts'][0]['text'] as String,
      );
      return http.Response(
        jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': jsonEncode(reply)},
                ],
              },
            },
          ],
        }),
        200,
      );
    });
    addTearDown(client.close);
    final service = GeminiAIService(apiKey: 'test-key', client: client);
    Future<AIProposal> ask(Set<String> selected) => service.propose(
      AIRequest(
        document: document,
        pageId: 'page-1',
        prompt: 'Tidy up',
        selectedIds: selected,
        viewport: const Rect.fromLTWH(-10, -10, 400, 300),
      ),
      AICancellation(),
    );

    reply = {
      'explanation': 'remove a',
      'understanding': [
        {'id': 'a', 'meaning': 'title'},
        {'id': 'ctx', 'meaning': 'note'},
        {'id': 'far', 'meaning': 'unknown'},
      ],
      'operations': [
        {'operation': 'delete', 'id': 'a', 'label': 'drop the title'},
      ],
    };
    final proposal = await ask({'a'});
    final sent = jsonDecode(bodies.last) as Map<String, dynamic>;
    expect(sent['placementArea'], {'x': -10, 'y': -10, 'w': 400, 'h': 300});
    expect([for (final o in sent['contextObjects']) o['id']], ['ctx']);
    expect(bodies.last, isNot(contains('text far')));
    expect(proposal.operations.single.kind, AIOperationKind.delete);
    expect(proposal.operations.single.object.id, 'a');
    expect(proposal.operations.single.label, 'drop the title');
    expect([for (final u in proposal.understanding) u.id], ['a', 'ctx']);

    // Context objects can be read but never deleted.
    reply = {
      'explanation': 'remove ctx',
      'operations': [
        {'operation': 'delete', 'id': 'ctx'},
      ],
    };
    await expectLater(ask({}), throwsA(isA<AIServiceException>()));
    expect(jsonDecode(bodies.last)['selectedObjects'], isEmpty);
  });

  test('transcribe sends inline audio and returns the transcript', () async {
    late Map<String, dynamic> body;
    final service = GeminiAIService(
      apiKey: 'test-key',
      client: MockClient((request) async {
        body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(request.url.path, endsWith('gemini-3.8-flash:generateContent'));
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': 'hello memo\n'},
                  ],
                },
              },
            ],
          }),
          200,
        );
      }),
    );
    final text = await service.transcribe(
      Uint8List.fromList([1, 2, 3]),
      mimeType: 'audio/mp4',
      cancellation: AICancellation(),
    );
    expect(text, 'hello memo');
    final parts = (body['contents'] as List).single['parts'] as List;
    expect(parts.last['inline_data'], {
      'mime_type': 'audio/mp4',
      'data': base64Encode([1, 2, 3]),
    });
  });
}
