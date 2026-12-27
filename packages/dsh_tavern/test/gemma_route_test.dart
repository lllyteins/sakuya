import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

Uint8List _cardBytes(String name, {Map<String, Object?> extra = const {}}) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'spec': 'chara_card_v3',
      'spec_version': '3.0',
      'data': {
        'name': name,
        'description': 'A quiet companion.',
        'first_mes': 'Hello.',
        ...extra,
      },
    }),
  ),
);

http.StreamedResponse _sseResponse(List<String> events, {int status = 200}) {
  final body = '${events.map((e) => 'data: $e\n\n').join()}';
  return http.StreamedResponse(Stream.value(utf8.encode(body)), status, headers: {'content-type': 'text/event-stream'});
}

List<String> _okSse(String text) => [
  jsonEncode({
    'choices': [
      {
        'index': 0,
        'delta': {'role': 'assistant', 'content': text},
      },
    ],
  }),
  jsonEncode({
    'choices': [
      {'index': 0, 'delta': <String, Object?>{}, 'finish_reason': 'stop'},
    ],
  }),
  '[DONE]',
];

void main() {
  group('local Gemma session tagging, prefix continuity, and header isolation', () {
    test('same chat keeps stable 32-hex x-fp-session, different chat differs, cloud sends none', () async {
      final dir = await Directory.systemTemp.createTemp('gemma-route-session-');
      addTearDown(() => dir.delete(recursive: true));

      final capturedRequests = <({Uri uri, Map<String, String> headers, Map<String, Object?> body, bool followRedirects})>[];
      var replyCounter = 0;

      final client = TavernModelClient(
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          final rawBody = await utf8.decodeStream(bodyStream);
          capturedRequests.add((
            uri: request.url,
            headers: Map<String, String>.of(request.headers),
            body: jsonDecode(rawBody) as Map<String, Object?>,
            followRedirects: request.followRedirects,
          ));
          replyCounter++;
          return _sseResponse(_okSse('Reply $replyCounter'));
        }),
      );

      final localConfig = TavernModelConfig(
        apiKey: () async => 'loopback-secret',
        baseUrl: 'http://127.0.0.1:49152/v1',
        model: 'gemma4_e2b',
        deepseek: false,
        isLocalGemma: true,
        allowCloudAuxiliary: false,
        headers: const {'X-FP-Session': 'spoofed-value-should-be-stripped'},
      );

      final engine = await TavernEngine.open(dir, config: localConfig, modelClient: client);
      addTearDown(engine.close);

      final character = await engine.importCard(_cardBytes('Iris'));
      final chatA = await engine.createChat(character.id);
      final chatB = await engine.createChat(character.id);

      // Turn 1 in chat A
      final eventsA1 = await engine.send(chatA, 'First message in A').toList();
      expect(eventsA1.last, isA<TavernTurnDone>());

      // Turn 2 in chat A
      final eventsA2 = await engine.send(chatA, 'Second message in A').toList();
      expect(eventsA2.last, isA<TavernTurnDone>());

      // Turn 1 in chat B
      final eventsB1 = await engine.send(chatB, 'First message in B').toList();
      expect(eventsB1.last, isA<TavernTurnDone>());

      expect(capturedRequests, hasLength(3));
      final tagA1 = capturedRequests[0].headers['x-fp-session'];
      final tagA2 = capturedRequests[1].headers['x-fp-session'];
      final tagB1 = capturedRequests[2].headers['x-fp-session'];

      final hex32 = RegExp(r'^[0-9a-f]{32}$');
      expect(tagA1, isNotNull);
      expect(hex32.hasMatch(tagA1!), isTrue);
      expect(tagA1, isNot(contains(chatA)));
      expect(tagA1, isNot(contains(character.id)));
      expect(tagA2, tagA1);
      expect(tagB1, isNotNull);
      expect(hex32.hasMatch(tagB1!), isTrue);
      expect(tagB1, isNot(tagA1));
      for (final req in capturedRequests) {
        expect(req.followRedirects, isFalse);
      }

      // Consecutive send in chat A has exact prefix match: turn 1 messages + exact assistant reply + new user.
      final msgs1 = capturedRequests[0].body['messages'] as List<Object?>;
      final msgs2 = capturedRequests[1].body['messages'] as List<Object?>;
      expect(msgs2.length, msgs1.length + 2);
      for (var i = 0; i < msgs1.length; i++) {
        expect(msgs2[i], msgs1[i]);
      }
      expect((msgs2[msgs1.length] as Map<String, Object?>)['role'], 'assistant');
      expect((msgs2[msgs1.length] as Map<String, Object?>)['content'], 'Reply 1');
      expect((msgs2[msgs1.length + 1] as Map<String, Object?>)['role'], 'user');
      expect((msgs2[msgs1.length + 1] as Map<String, Object?>)['content'], 'Second message in A');

      // Switch to cloud route: must NOT send x-fp-session (and strips spoofed header).
      engine.configure(
        TavernModelConfig(
          apiKey: () async => 'cloud-key',
          baseUrl: 'https://api.deepseek.com',
          model: 'deepseek-flash',
          deepseek: true,
          isLocalGemma: false,
          headers: const {'x-fp-session': '0123456789abcdef0123456789abcdef'},
        ),
      );
      final eventsCloud = await engine.send(chatA, 'Cloud turn').toList();
      expect(eventsCloud.last, isA<TavernTurnDone>());
      expect(capturedRequests, hasLength(4));
      final cloudHeaders = capturedRequests[3].headers;
      expect(cloudHeaders.keys.map((k) => k.toLowerCase()), isNot(contains('x-fp-session')));
    });
  });

  group('local Gemma deterministic failures, zero retries, and no raw leak', () {
    test('HTTP 503 model_busy maps to TavernFailure.busy with 0 retries and no raw message leak', () async {
      var attempts = 0;
      final client = TavernModelClient(
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          attempts++;
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'type': 'error',
                  'error': {
                    'type': 'overloaded_error',
                    'code': 'model_busy',
                    'message': 'SECRET_RAW_INTERNAL_DETAIL_DO_NOT_LEAK',
                  },
                }),
              ),
            ),
            503,
          );
        }),
      );

      final config = TavernModelConfig(
        apiKey: () async => 'loopback-secret',
        baseUrl: 'http://127.0.0.1:49152/v1',
        model: 'gemma4_e2b',
        deepseek: false,
        isLocalGemma: true,
      );

      await expectLater(
        client.generate(
          config: config,
          body: const {'messages': [{'role': 'user', 'content': 'hi'}]},
          cancellation: ModelCancellation(),
        ).toList(),
        throwsA(
          isA<TavernModelException>()
              .having((e) => e.kind, 'kind', TavernFailure.busy)
              .having((e) => e.detail, 'detail', 'model_busy')
              .having((e) => e.detail, 'no raw leak', isNot(contains('SECRET_RAW'))),
        ),
      );
      expect(attempts, 1);
    });

    test('SSE error event and incomplete SSE stream fail with fixed code and 0 retries', () async {
      for (final scenario in [
        (
          name: 'SSE context_too_long error event',
          events: [
            jsonEncode({
              'error': {'code': 'context_too_long', 'message': 'RAW_PROMPT_ECHO'},
            }),
          ],
          expectedKind: TavernFailure.contextTooLong,
          expectedDetail: 'context_too_long',
        ),
        (
          name: 'SSE missing [DONE]',
          events: [
            jsonEncode({
              'choices': [
                {'index': 0, 'delta': {'content': 'partial'}, 'finish_reason': 'stop'},
              ],
            }),
          ],
          expectedKind: TavernFailure.server,
          expectedDetail: 'incomplete',
        ),
        (
          name: 'SSE missing finish_reason',
          events: [
            jsonEncode({
              'choices': [
                {'index': 0, 'delta': {'content': 'partial'}},
              ],
            }),
            '[DONE]',
          ],
          expectedKind: TavernFailure.server,
          expectedDetail: 'incomplete',
        ),
      ]) {
        var attempts = 0;
        final client = TavernModelClient(
          clientFactory: () => MockClient.streaming((request, bodyStream) async {
            attempts++;
            return _sseResponse(scenario.events);
          }),
        );
        final config = TavernModelConfig(
          apiKey: () async => 'loopback-secret',
          baseUrl: 'http://127.0.0.1:49152/v1',
          model: 'gemma4_e2b',
          deepseek: false,
          isLocalGemma: true,
        );

        await expectLater(
          client.generate(
            config: config,
            body: const {'messages': [{'role': 'user', 'content': 'hi'}]},
            cancellation: ModelCancellation(),
          ).toList(),
          throwsA(
            isA<TavernModelException>()
                .having((e) => e.kind, 'kind', scenario.expectedKind)
                .having((e) => e.detail, 'detail', scenario.expectedDetail)
                .having((e) => e.detail, 'no raw leak', isNot(contains('RAW_PROMPT_ECHO'))),
          ),
          reason: scenario.name,
        );
        expect(attempts, 1, reason: scenario.name);
      }
    });

    test('non-streaming malformed or missing finish_reason JSON fails with incomplete and 0 retries', () async {
      var attempts = 0;
      final client = TavernModelClient(
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          attempts++;
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({
                  'choices': [
                    {'index': 0, 'message': {'role': 'assistant', 'content': 'truncated'}},
                  ],
                }),
              ),
            ),
            200,
          );
        }),
      );
      final config = TavernModelConfig(
        apiKey: () async => 'loopback-secret',
        baseUrl: 'http://127.0.0.1:49152/v1',
        model: 'gemma4_e2b',
        deepseek: false,
        isLocalGemma: true,
      );

      await expectLater(
        client.generate(
          config: config,
          body: const {'stream': false, 'messages': [{'role': 'user', 'content': 'hi'}]},
          cancellation: ModelCancellation(),
        ).toList(),
        throwsA(
          isA<TavernModelException>()
              .having((e) => e.kind, 'kind', TavernFailure.server)
              .having((e) => e.detail, 'detail', 'incomplete'),
        ),
      );
      expect(attempts, 1);
    });
  });

  group('auxiliary authorization, revocation epoch, and activeRoute verification', () {
    test('director defers immediately when localGemma or allowCloudAuxiliary is false and close does not hang', () async {
      final dir = await Directory.systemTemp.createTemp('gemma-route-aux-');
      addTearDown(() => dir.delete(recursive: true));

      var httpCalls = 0;
      final client = TavernModelClient(
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          httpCalls++;
          return _sseResponse(_okSse('unexpected'));
        }),
      );

      final engine = await TavernEngine.open(
        dir,
        config: TavernModelConfig(
          apiKey: () async => 'loopback-secret',
          baseUrl: 'http://127.0.0.1:49152/v1',
          model: 'gemma4_e2b',
          deepseek: false,
          isLocalGemma: true,
          allowCloudAuxiliary: false,
        ),
        modelClient: client,
      );
      final character = await engine.importCard(_cardBytes('Iris'));
      final chatId = await engine.createChat(character.id);

      final run = await engine.runDirector(chatId);
      expect(run.failure, 'auxiliary_deferred');
      expect(httpCalls, 0);

      // Cloud with allowCloudAuxiliary: false also defers.
      engine.configure(
        TavernModelConfig(
          apiKey: () async => 'cloud-key',
          baseUrl: 'https://api.deepseek.com',
          model: 'deepseek-flash',
          deepseek: true,
          isLocalGemma: false,
          allowCloudAuxiliary: false,
        ),
      );
      final cloudDeferred = await engine.runDirector(chatId);
      expect(cloudDeferred.failure, 'auxiliary_deferred');
      expect(httpCalls, 0);

      await engine.close().timeout(const Duration(seconds: 5));
    });

    test('revoking auxiliary authorization cancels waiting director job and re-enabling does not resurrect it', () async {
      final dir = await Directory.systemTemp.createTemp('gemma-route-epoch-');
      addTearDown(() => dir.delete(recursive: true));

      final firstStarted = Completer<void>();
      final firstGate = Completer<void>();
      var httpCalls = 0;

      final client = TavernModelClient(
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          httpCalls++;
          if (httpCalls == 1) {
            firstStarted.complete();
            await firstGate.future;
          }
          return http.StreamedResponse(Stream.value(utf8.encode('{}')), 200);
        }),
      );

      final cloudAuxEnabled = TavernModelConfig(
        apiKey: () async => 'cloud-key',
        baseUrl: 'https://api.deepseek.com',
        model: 'deepseek-flash',
        deepseek: true,
        isLocalGemma: false,
        allowCloudAuxiliary: true,
      );
      final cloudAuxDisabled = TavernModelConfig(
        apiKey: () async => 'cloud-key',
        baseUrl: 'https://api.deepseek.com',
        model: 'deepseek-flash',
        deepseek: true,
        isLocalGemma: false,
        allowCloudAuxiliary: false,
      );

      final engine = await TavernEngine.open(dir, config: cloudAuxEnabled, modelClient: client);
      addTearDown(engine.close);
      final character = await engine.importCard(_cardBytes('Iris'));
      final chatId = await engine.createChat(character.id);

      final jobFuture = engine.runDirector(chatId);
      await firstStarted.future;

      // Revoke authorization, then re-enable immediately.
      engine.configure(cloudAuxDisabled);
      engine.configure(cloudAuxEnabled);
      firstGate.complete();

      final run = await jobFuture;
      expect(run.failure, 'auxiliary_deferred');
      expect(httpCalls, 1);
    });

    test('activeRoute cancels send when route changes before send or before retry', () async {
      var active = TavernModelConfig(
        apiKey: () async => 'cloud-key',
        baseUrl: 'https://api.deepseek.com',
        model: 'deepseek-flash',
        deepseek: true,
        isLocalGemma: false,
        allowCloudAuxiliary: true,
      );

      var attempts = 0;
      final client = TavernModelClient(
        activeRoute: () => active,
        clientFactory: () => MockClient.streaming((request, bodyStream) async {
          attempts++;
          // Switch active route to local Gemma after the first 500 response; retry must be cancelled.
          active = TavernModelConfig(
            apiKey: () async => 'loopback-secret',
            baseUrl: 'http://127.0.0.1:49152/v1',
            model: 'gemma4_e2b',
            deepseek: false,
            isLocalGemma: true,
            allowCloudAuxiliary: false,
          );
          return http.StreamedResponse(Stream.value(utf8.encode('upstream 500')), 500);
        }),
      );

      await expectLater(
        client.generate(
          config: active,
          body: const {'messages': [{'role': 'user', 'content': 'hi'}]},
          cancellation: ModelCancellation(),
        ).toList(),
        throwsA(
          isA<TavernModelException>()
              .having((e) => e.kind, 'kind', TavernFailure.cancelled)
              .having((e) => e.detail, 'detail', 'route_changed'),
        ),
      );
      expect(attempts, 1);
    });
  });
}
