import 'dart:convert';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ideaboard/ai_service.dart';
import 'package:ideaboard/document.dart';
import 'package:ideaboard/gemini_ai_service.dart';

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
}
