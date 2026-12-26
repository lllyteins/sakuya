import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/t24_engine_harness.dart';

// Pause genuine file reads. The gate changes their scheduling, not their
// contents or the production parser/store. No elapsed-time race is assumed.
void main() {
  test('close keeps an uncached director character read and the directory reservation owned until it drains', () async {
    final h = await _open();
    await h.reopen();
    final gate = _ReadGate();
    await _withGates(h, {'${h.root.path}/characters/${h.characterId}/card.json': gate}, () async {
      final run = h.engine.runDirector(h.chatId);
      await gate.entered.future.timeout(_deadline);
      var closed = false;
      final closing = h.engine.close();
      unawaited(
        closing.then<void>((_) {
          closed = true;
        }),
      );
      expect((await run.timeout(_deadline)).success, isFalse);
      await _eventTurn();
      expect(closed, isFalse);
      expect(gate.finished.isCompleted, isFalse);
      await expectLater(TavernEngine.openDirectory(h.root), throwsStateError);
      gate.release();
      await closing.timeout(_deadline);
      expect(gate.finished.isCompleted, isTrue);
      expect(closed, isTrue);
      expect(h.model.generated, 0);
      final reopened = await TavernEngine.openDirectory(h.root);
      await reopened.close();
    });
  });

  test('cancelled book preparation drains its first real read and never admits the next bound book', () async {
    final h = await _open();
    await h.engine.putLorebook('first', {'entries': <String, Object?>{}});
    await h.engine.putLorebook('second', {'entries': <String, Object?>{}});
    await h.engine.bindLorebooks(['first', 'second']);
    await h.reopen();
    // Only the books should be uncached for this test.
    await h.engine.character(h.characterId);
    final first = _ReadGate();
    final second = _ReadGate()..release();
    await _withGates(
      h,
      {'${h.root.path}/lorebooks/first.json': first, '${h.root.path}/lorebooks/second.json': second},
      () async {
        final run = h.engine.runDirector(h.chatId);
        await first.entered.future.timeout(_deadline);
        var closed = false;
        final closing = h.engine.close();
        unawaited(
          closing.then<void>((_) {
            closed = true;
          }),
        );
        expect((await run.timeout(_deadline)).success, isFalse);
        await _eventTurn();
        expect(closed, isFalse);
        expect(second.reads, 0);
        first.release();
        await closing.timeout(_deadline);
        expect(first.finished.isCompleted, isTrue);
        expect(second.reads, 0);
        expect(h.model.generated, 0);
      },
    );
  });

  test('chat deletion drains cancelled local preparation and backup stays busy until that ownership ends', () async {
    final h = await _open();
    await h.reopen();
    final gate = _ReadGate();
    final work = await Directory.systemTemp.createTemp('dsh-t18-io-backup-');
    addTearDown(() => work.delete(recursive: true));
    await _withGates(h, {'${h.root.path}/characters/${h.characterId}/card.json': gate}, () async {
      final run = h.engine.runDirector(h.chatId);
      await gate.entered.future.timeout(_deadline);
      final deleting = h.engine.deleteChat(h.chatId);
      expect((await run.timeout(_deadline)).success, isFalse);
      await _eventTurn();
      final db = sqlite3.open('${h.root.path}/tavern.sqlite3');
      try {
        expect(db.select('SELECT id FROM chats WHERE id = ?', [h.chatId]), hasLength(1));
      } finally {
        db.close();
      }
      final output = File('${work.path}/not-created.zip');
      await expectLater(
        h.engine.backup(output.path),
        throwsA(isA<TavernModelException>().having((error) => error.kind, 'kind', TavernFailure.busy)),
      );
      expect(await output.exists(), isFalse);
      gate.release();
      await deleting.timeout(_deadline);
      expect(gate.finished.isCompleted, isTrue);
      expect(h.model.generated, 0);
      await expectLater(h.engine.path(h.chatId), throwsStateError);
      await h.engine.backup(output.path);
      expect(await output.exists(), isTrue);
    });
  });

  test('R4: deferAuxiliary with null auxiliary completes runDirector and close promptly with 0 model calls', () async {
    final root = await Directory.systemTemp.createTemp('dsh-t18-r4-defer-');
    addTearDown(() => root.delete(recursive: true));
    final model = T24Model();
    final engine = await TavernEngine.openDirectory(
      root,
      config: TavernModelConfig(
        apiKey: () async => 'tok',
        baseUrl: 'http://127.0.0.1:18080/v1',
        model: 'gemma4_e2b',
        deepseek: false,
        deferAuxiliary: true,
      ),
      modelClient: model,
    );
    await engine.setPreset(t24Preset());
    final character = await engine.importCard(t24Card());
    final chatId = await engine.createChat(character.id);
    final run = await engine.runDirector(chatId).timeout(const Duration(seconds: 2));
    expect(run.success, isFalse);
    expect(run.failure, 'auxiliary_deferred');
    expect(model.generated, 0);
    await engine.close().timeout(const Duration(seconds: 2));
  });

  test('R4.1: revoking cloud auxiliary after enqueue blocks dispatch and allow->deny->allow never resurrects old job', () async {
    final h = await _open();
    final allowed = TavernModelConfig(
      apiKey: () async => 'tok-local',
      baseUrl: 'http://127.0.0.1:18080/v1',
      model: 'gemma4_e2b',
      deepseek: false,
      deferAuxiliary: false,
      auxiliary: TavernModelConfig(
        apiKey: () async => 'sk-cloud-aux',
        baseUrl: 'https://api.deepseek.com',
        model: 'deepseek-flash',
        deepseek: true,
      ),
    );
    final denied = TavernModelConfig(
      apiKey: () async => 'tok-local',
      baseUrl: 'http://127.0.0.1:18080/v1',
      model: 'gemma4_e2b',
      deepseek: false,
      deferAuxiliary: true,
      auxiliary: null,
    );

    // 1) Enqueue under allowed, then immediately revoke (no await in between) -> 0 model calls.
    final call1 = h.model.prepare();
    unawaited(call1.listening.future.then((_) => call1.finish()));
    h.engine.configure(allowed);
    final pending1 = h.engine.runDirector(h.chatId);
    expect(h.model.generated, 0);
    h.engine.configure(denied);
    final result1 = await pending1.timeout(const Duration(seconds: 2));
    expect(h.model.generated, 0);
    expect(call1.body, isNull);
    expect(result1.success, isFalse);

    // 2) Enqueue under allowed, revoke, then immediately re-allow -> old job STILL never resurrects!
    h.engine.configure(allowed);
    final pending2 = h.engine.runDirector(h.chatId);
    h.engine.configure(denied);
    h.engine.configure(allowed);
    final result2 = await pending2.timeout(const Duration(seconds: 2));
    expect(h.model.generated, 0);
    expect(result2.success, isFalse);

    // 3) A NEW job enqueued under the re-allowed config dispatches normally.
    final pending3 = h.engine.runDirector(h.chatId);
    await pending3.timeout(const Duration(seconds: 2));
    expect(h.model.generated, 1);
    expect(call1.body, isNotNull);

    await h.engine.close().timeout(const Duration(seconds: 2));
  });
}

const _deadline = Duration(seconds: 10);
Future<void> _eventTurn() => Future<void>(() {});

Future<T24Harness> _open() async {
  final h = await T24Harness.open(thinking: false);
  addTearDown(h.dispose);
  return h;
}

Future<void> _withGates(T24Harness h, Map<String, _ReadGate> paths, Future<void> Function() body) async {
  final parent = Zone.current;
  final gates = {for (final entry in paths.entries) File(entry.key).absolute.uri: entry.value};
  try {
    await IOOverrides.runZoned(
      body,
      createFile: (path) {
        final real = parent.run(() => File(path));
        final gate = gates[parent.run(() => real.absolute.uri)];
        return gate == null ? real : _GatedFile(real, gate);
      },
    );
  } finally {
    for (final gate in gates.values) {
      gate.release();
    }
    await h.engine.close();
  }
}

class _ReadGate {
  final entered = Completer<void>();
  final finished = Completer<void>();
  final _released = Completer<void>();
  var reads = 0;
  void release() {
    if (!_released.isCompleted) {
      _released.complete();
    }
  }

  Future<T> read<T>(Future<T> Function() action) async {
    reads++;
    if (!entered.isCompleted) {
      entered.complete();
    }
    try {
      await _released.future;
      return await action();
    } finally {
      if (!finished.isCompleted) {
        finished.complete();
      }
    }
  }
}

class _GatedFile implements File {
  _GatedFile(this.real, this.gate);
  final File real;
  final _ReadGate gate;
  @override
  String get path => real.path;
  @override
  Uri get uri => real.uri;
  @override
  bool get isAbsolute => real.isAbsolute;
  @override
  File get absolute => real.absolute;
  @override
  Directory get parent => real.parent;
  @override
  Future<bool> exists() => real.exists();
  @override
  bool existsSync() => real.existsSync();
  @override
  Future<File> copy(String newPath) => real.copy(newPath);
  @override
  Future<Uint8List> readAsBytes() => gate.read(real.readAsBytes);
  @override
  Future<String> readAsString({Encoding encoding = utf8}) => gate.read(() => real.readAsString(encoding: encoding));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
