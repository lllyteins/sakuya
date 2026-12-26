import 'dart:io';

import 'package:dsh_app/diagnostics/ring_log_store.dart';
import 'package:dsh_app/family_kb/media_lru_cache.dart';
import 'package:dsh_app/state/family_presets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('RingLogStore enforces 2x5MB cap and redacts API keys/Bearer tokens at ingress', () {
    final dir = Directory.systemTemp.createTempSync('ring_log_test_');
    addTearDown(() => dir.deleteSync(recursive: true));

    // Use small maxFileBytes (512B) to exercise 2-file ring rotation deterministically.
    final store = RingLogStore(directory: dir, maxFileBytes: 512);
    for (var i = 0; i < 30; i++) {
      store.append('sync', 'attempt $i token=Bearer secretToken123456 key=sk-abcdef1234567890');
    }

    expect(store.totalBytes(), lessThanOrEqualTo(1024));
    final files = dir.listSync().whereType<File>().toList();
    expect(files.length, lessThanOrEqualTo(2));
    for (final f in files) {
      final text = f.readAsStringSync();
      expect(text, isNot(contains('secretToken123456')));
      expect(text, isNot(contains('sk-abcdef1234567890')));
      expect(text, contains('[REDACTED]'));
    }
  });

  test('MediaLruCache enforces byte cap and downgrades 30-day synced originals to <=30KB thumbnails', () {
    final dir = Directory.systemTemp.createTempSync('media_lru_test_');
    addTearDown(() => dir.deleteSync(recursive: true));

    final now = DateTime.utc(2026, 12, 25);
    final oldOrig = File('${dir.path}/baby_day20.jpg')..writeAsBytesSync(List<int>.filled(4096, 1));
    oldOrig.setLastModifiedSync(now.subtract(const Duration(days: 35)));

    final recent1 = File('${dir.path}/recent1.jpg')..writeAsBytesSync(List<int>.filled(3000, 2));
    recent1.setLastModifiedSync(now.subtract(const Duration(days: 2)));

    final recent2 = File('${dir.path}/recent2.jpg')..writeAsBytesSync(List<int>.filled(3000, 3));
    recent2.setLastModifiedSync(now.subtract(const Duration(days: 1)));

    final cache = MediaLruCache(directory: dir, maxBytes: 4500);
    final downgraded = cache.downgradeSyncedOriginals({'baby_day20.jpg'}, now: now);
    expect(downgraded, 1);
    expect(oldOrig.existsSync(), isFalse);
    final thumb = File('${dir.path}/baby_day20.jpg.thumb.webp');
    expect(thumb.existsSync(), isTrue);
    expect(thumb.lengthSync(), lessThanOrEqualTo(30 * 1024));

    final evicted = cache.enforceLruCap();
    expect(evicted, greaterThanOrEqualTo(1));
    final remainingBytes = dir.listSync().whereType<File>().fold<int>(0, (s, f) => s + f.lengthSync());
    expect(remainingBytes, lessThanOrEqualTo(4500));
  });

  test('Husband and Wife presets match full vs simple family parenting configurations', () {
    expect(FamilyDevicePreset.husbandStandard.familySimpleMode, isFalse);
    expect(FamilyDevicePreset.husbandStandard.scopes, containsAll(['real:family', 'real:husband']));
    expect(FamilyDevicePreset.husbandStandard.modelsToSync, contains('mlx-community/FLUX.2-klein-4B-4bit'));

    expect(FamilyDevicePreset.wifeSimple.familySimpleMode, isTrue);
    expect(FamilyDevicePreset.wifeSimple.scopes, containsAll(['real:family', 'real:wife']));
    expect(FamilyDevicePreset.wifeSimple.modelsToSync, isNot(contains('mlx-community/FLUX.2-klein-4B-4bit')));
    expect(FamilyDevicePreset.husbandStandard.modelsToSync, contains('mlx-community/gemma-4-e2b-it-4bit'));
    expect(FamilyDevicePreset.wifeSimple.modelsToSync, isNot(contains('mlx-community/gemma-4-e2b-it-4bit')));
  });
}
