import 'deepseek_delegate.dart';

/// Whitelisted Chinese cities for real-time weather web lookup (Issue #11 R5 §7).
const kWeatherCityWhitelist = <String>[
  '北京', '上海', '广州', '深圳', '杭州', '南京', '苏州', '成都', '重庆', '武汉',
  '西安', '天津', '青岛', '大连', '厦门', '宁波', '长沙', '郑州', '济南', '合肥',
  '福州', '沈阳', '哈尔滨', '长春', '昆明', '南宁', '贵阳', '太原', '石家庄', '南昌',
  '海口', '三亚', '兰州', '银川', '西宁', '呼和浩特', '乌鲁木齐', '拉萨', '香港', '澳门', '台北',
  '无锡', '佛山', '东莞', '珠海', '中山', '常州', '温州', '嘉兴', '绍兴', '烟台',
];

class WeatherQueryIntent {
  const WeatherQueryIntent({
    required this.city,
    required this.timeLabel,
    required this.topic,
    required this.needsCityClarification,
  });

  final String? city;
  final String timeLabel;
  final String topic;
  final bool needsCityClarification;

  String get normalizedSearchQuery => '${city!} $timeLabel 天气预报 $topic'.trim();
}

/// Stateful helper for real-time weather intent detection & short follow-up ("北京" -> "那明天呢").
/// Clear on identity switch or permission revocation.
class FamilyWeatherRecognizer {
  String? _lastCity;
  bool _awaitingCity = false;
  String _pendingTimeLabel = '今天';
  String _pendingTopic = '气温降水';

  void reset() {
    _lastCity = null;
    _awaitingCity = false;
    _pendingTimeLabel = '今天';
    _pendingTopic = '气温降水';
  }

  static final RegExp _falsePositiveRegex = RegExp(
    r'(记一笔|记录|备忘|翻译|translate|写一首|写诗|造句|作文|故事|科普|为什么会|原理|体温|发烧|感冒|空调|暖气|湿度计|去年|前年|历史天气)',
    caseSensitive: false,
  );

  static final RegExp _weatherSignalRegex = RegExp(
    r'(天气|气温|温度|下雨|降雨|下雪|降水|大风|台风|雾霾|空气质量|aqi|pm2\.5|紫外线|穿什么|带伞|预报|晴天|多云|阴天)',
    caseSensitive: false,
  );

  static final RegExp _timeFollowUpRegex = RegExp(r'^(那|还有)?(今天|明天|后天|大后天|周末|这周|下周)(呢|怎么样|如何|天气)?[？?！!。]?$');

  /// Recognizes a real-time weather intent; returns null for non-weather turns.
  WeatherQueryIntent? match(String input) {
    final text = input.trim();
    if (text.isEmpty || _falsePositiveRegex.hasMatch(text)) {
      _awaitingCity = false;
      return null;
    }

    final matchedCities = [for (final c in kWeatherCityWhitelist) if (text.contains(c)) c];
    final uniqueCity = matchedCities.length == 1 ? matchedCities.first : null;

    // Answering a previous city clarification with just a city name (e.g. "北京").
    if (_awaitingCity && uniqueCity != null && text.length <= uniqueCity.length + 4) {
      _awaitingCity = false;
      _lastCity = uniqueCity;
      return WeatherQueryIntent(
        city: uniqueCity,
        timeLabel: _pendingTimeLabel,
        topic: _pendingTopic,
        needsCityClarification: false,
      );
    }

    // Short time follow-up when a city was recently queried (e.g. "那明天呢").
    if (_lastCity != null && _timeFollowUpRegex.hasMatch(text)) {
      final timeLabel = _extractTimeLabel(text);
      return WeatherQueryIntent(
        city: _lastCity,
        timeLabel: timeLabel,
        topic: '气温降水',
        needsCityClarification: false,
      );
    }

    if (!_weatherSignalRegex.hasMatch(text)) {
      _awaitingCity = false;
      return null;
    }

    final timeLabel = _extractTimeLabel(text);
    final topic = _extractTopic(text);
    if (uniqueCity == null) {
      _awaitingCity = true;
      _pendingTimeLabel = timeLabel;
      _pendingTopic = topic;
      return WeatherQueryIntent(
        city: null,
        timeLabel: timeLabel,
        topic: topic,
        needsCityClarification: true,
      );
    }

    _awaitingCity = false;
    _lastCity = uniqueCity;
    return WeatherQueryIntent(
      city: uniqueCity,
      timeLabel: timeLabel,
      topic: topic,
      needsCityClarification: false,
    );
  }

  static String _extractTimeLabel(String text) {
    if (text.contains('大后天')) return '大后天';
    if (text.contains('后天')) return '后天';
    if (text.contains('明天')) return '明天';
    if (text.contains('周末')) return '周末';
    if (text.contains('下周')) return '下周';
    if (text.contains('这周') || text.contains('本周')) return '本周';
    return '今天';
  }

  static String _extractTopic(String text) {
    if (text.contains('空气') || text.contains('雾霾') || text.toLowerCase().contains('aqi')) return '空气质量';
    if (text.contains('雨') || text.contains('伞') || text.contains('雪')) return '降水';
    if (text.contains('风')) return '风力气温';
    return '气温降水';
  }
}

/// Executes and filters real-time weather search via [DeepSeekDelegate.searchWeb].
/// Never feeds search snippets back into an LLM to fabricate numbers.
class FamilyWeatherService {
  static final RegExp _weatherFactRegex = RegExp(r'(天气|晴|多云|阴|雨|雪|℃|°|度|气温|风|降水|空气|湿度)');

  /// Returns a verified local explanation when prerequisites are missing, or formatted
  /// real-time snippets (max 2) when verified within 48h.
  static Future<String> lookup({
    required WeatherQueryIntent intent,
    required bool isOnline,
    required bool hasApiKey,
    required bool allowDelegate,
    required bool allowWebLookup,
    required Future<List<WebSearchResultItem>> Function(String query) search,
    DateTime Function() now = DateTime.now,
  }) async {
    if (intent.needsCityClarification || intent.city == null) {
      return '请告诉我您想查询哪个城市的实时天气（例如：北京、上海、杭州），我不会从家庭记录中自动推断地址。';
    }
    if (!isOnline) {
      return '当前处于离线状态，无法联网核实${intent.city}${intent.timeLabel}的实时天气。';
    }
    if (!hasApiKey) {
      return '尚未配置 DeepSeek API Key，无法联网查询${intent.city}${intent.timeLabel}的实时天气。';
    }
    if (!allowDelegate || !allowWebLookup) {
      return '未开启云端委派或联网查证权限，无法查询${intent.city}${intent.timeLabel}的实时天气；请在「设置 → 云端权限」中明确授权。';
    }

    final List<WebSearchResultItem> rawResults;
    try {
      rawResults = await search(intent.normalizedSearchQuery);
    } catch (_) {
      return '实时天气查询请求失败，暂时无法核实${intent.city}${intent.timeLabel}的天气情况。';
    }

    final current = now().toUtc();
    final verified = <WebSearchResultItem>[];
    for (final item in rawResults) {
      if (verified.length >= 2) break;
      final combined = '${item.title} ${item.snippet}';
      if (!combined.contains(intent.city!)) continue;
      if (!_weatherFactRegex.hasMatch(combined)) continue;
      if (item.date != null) {
        final parsed = DateTime.tryParse(item.date!)?.toUtc();
        if (parsed != null && current.difference(parsed).abs() > const Duration(hours: 48)) {
          continue;
        }
      }
      verified.add(item);
    }

    if (verified.isEmpty) {
      return '未找到 48 小时内包含${intent.city}实时天气的有效公开来源，暂时无法核实。';
    }

    final buf = StringBuffer('${intent.city}${intent.timeLabel}实时天气检索摘要（请以来源中的预报发布时间为准）：\n');
    for (var i = 0; i < verified.length; i++) {
      final item = verified[i];
      buf.writeln('${i + 1}. ${item.title}');
      buf.writeln('   ${item.snippet}');
      buf.writeln('   来源：${item.url}');
    }
    return buf.toString().trim();
  }
}
