import 'remote_ai_service.dart';

enum AIHealthState { ok, slow, overloaded, rateLimited, timeout }

class AIHealthRecord {
  const AIHealthRecord(this.state, this.at, {this.latency, this.statusCode});
  final AIHealthState state;
  final DateTime at;
  final Duration? latency;
  final int? statusCode;

  bool get isWarning => state != AIHealthState.ok;
}

/// Congestion report built from this app's own recent requests per model.
/// It needs no extra API calls: the provider status pages do not expose
/// per-model load, so observed 503/429/timeouts are the most direct signal.
class AIHealthMonitor {
  AIHealthMonitor({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  static final shared = AIHealthMonitor();
  static const window = Duration(minutes: 30);
  static const slowThreshold = Duration(seconds: 30);

  final DateTime Function() _clock;
  final _records = <String, AIHealthRecord>{};

  DateTime get now => _clock();

  AIHealthRecord? latest(String provider, String model) {
    final record = _records['$provider/$model'];
    if (record == null || now.difference(record.at) > window) return null;
    return record;
  }

  void recordSuccess(String provider, String model, Duration latency) {
    _records['$provider/$model'] = AIHealthRecord(
      latency > slowThreshold ? AIHealthState.slow : AIHealthState.ok,
      now,
      latency: latency,
    );
  }

  void recordFailure(String provider, String model, AIServiceException error) {
    final state = switch (error.kind) {
      AIFailureKind.overloaded => AIHealthState.overloaded,
      AIFailureKind.rateLimited => AIHealthState.rateLimited,
      AIFailureKind.timeout => AIHealthState.timeout,
      AIFailureKind.other => null,
    };
    if (state == null) return;
    _records['$provider/$model'] = AIHealthRecord(
      state,
      now,
      statusCode: error.statusCode,
    );
  }

  String describe(String provider, String model) {
    final record = latest(provider, model);
    if (record == null) {
      return '記録なし（直近${window.inMinutes}分にこのモデルへの依頼はありません）';
    }
    final minutes = now.difference(record.at).inMinutes;
    final ago = minutes < 1 ? '1分以内' : '$minutes分前';
    final seconds = record.latency == null
        ? ''
        : '、応答${(record.latency!.inMilliseconds / 1000).toStringAsFixed(1)}秒';
    return switch (record.state) {
      AIHealthState.ok => '正常（$ago$seconds）',
      AIHealthState.slow => '応答が遅い・混雑気味（$ago$seconds）',
      AIHealthState.overloaded => '混雑中（${record.statusCode ?? ''} 高負荷、$ago）',
      AIHealthState.rateLimited => '利用上限に到達（429、$ago）',
      AIHealthState.timeout => '応答なし・タイムアウト（混雑の可能性、$ago）',
    };
  }
}
