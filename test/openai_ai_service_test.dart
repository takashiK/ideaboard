import 'dart:convert';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:ideaboard/ai_service.dart';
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
}
