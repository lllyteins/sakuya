import 'package:dsh_app/speech/read_aloud.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parseEmotionDirective extracts emotion/style and strips hidden tag', () {
    final d = parseEmotionDirective('[emo:teasing | style:语速稍快，尾音轻笑]哼，我就知道你又熬夜写代码了！');
    expect(d.emotion, 'teasing');
    expect(d.styleInstruction, '语速稍快，尾音轻笑');
    expect(d.cleanText, '哼，我就知道你又熬夜写代码了！');
    expect(stripEmotionDirective('[emo:teasing | style:语速稍快，尾音轻笑]哼，我就知道你又熬夜写代码了！'), '哼，我就知道你又熬夜写代码了！');

    final plain = parseEmotionDirective('宝宝今天乖乖睡午觉了。');
    expect(plain.emotion, 'neutral');
    expect(plain.styleInstruction, isNull);
    expect(plain.cleanText, '宝宝今天乖乖睡午觉了。');
    expect(stripEmotionDirective('宝宝今天乖乖睡午觉了。'), '宝宝今天乖乖睡午觉了。');
  });

  test('chunkForStreamingTts emits >=8-char first sentence chunk immediately', () {
    final text = '今天天气真不错啊，适合推着婴儿车去公园晒太阳！' + '我们顺便带点温水和小毯子，防止起风着凉。' * 8;
    final chunks = chunkForStreamingTts(text);
    expect(chunks.length, greaterThanOrEqualTo(2));
    expect(chunks.first, '今天天气真不错啊，');
    expect(chunks.first.length, greaterThanOrEqualTo(8));
    for (final c in chunks) {
      expect(c.length, lessThanOrEqualTo(140));
    }
  });
}
