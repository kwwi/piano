import 'dart:convert';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

/// Status of a backend transcription job.
class JobStatus {
  final String id;
  final String state; // queued | processing | done | error
  final double progress; // 0..1
  final String? stage;
  final String? error;

  const JobStatus({
    required this.id,
    required this.state,
    this.progress = 0,
    this.stage,
    this.error,
  });

  bool get isDone => state == 'done';
  bool get isError => state == 'error';

  factory JobStatus.fromJson(Map<String, dynamic> json) => JobStatus(
        id: json['job_id'] as String,
        state: json['status'] as String,
        progress: (json['progress'] as num?)?.toDouble() ?? 0,
        stage: json['stage'] as String?,
        error: json['error'] as String?,
      );
}

/// How the backend engraves pitched tracks (MIDI2ScoreTransformer).
enum ScoreMode {
  /// Every non-drum track → its own piano grand-staff part.
  perTrack('per_track', '逐轨'),

  /// Only GM piano tracks via the model; other tracks via rules.
  pianoOnly('piano_only', '仅钢琴'),

  /// All non-drum tracks merged into one piano score (drums dropped).
  reduceAll('reduce_all', '合并缩谱');

  const ScoreMode(this.wire, this.label);

  final String wire;
  final String label;
}

/// One instrument / program track inside ``transcription_raw.mid``.
class MidiTrackInfo {
  final int index;
  final String name;
  final int program;
  final String programName;
  final String abbreviation;
  final bool isDrum;
  final int noteCount;
  final double durationSec;

  const MidiTrackInfo({
    required this.index,
    required this.name,
    required this.program,
    required this.programName,
    this.abbreviation = '',
    this.isDrum = false,
    this.noteCount = 0,
    this.durationSec = 0,
  });

  factory MidiTrackInfo.fromJson(Map<String, dynamic> json) => MidiTrackInfo(
        index: json['index'] as int,
        name: json['name'] as String? ?? 'Track',
        program: json['program'] as int? ?? 0,
        programName: json['program_name'] as String? ?? '',
        abbreviation: json['abbreviation'] as String? ?? '',
        isDrum: json['is_drum'] as bool? ?? false,
        noteCount: json['note_count'] as int? ?? 0,
        durationSec: (json['duration_sec'] as num?)?.toDouble() ?? 0,
      );

  /// Chip label: prefer MIDI / score-style name (e.g. ``Pno0``).
  String get chipLabel => name;

  String get detailLabel {
    final notes = noteCount > 0 ? '$noteCount 音' : '';
    final prog = programName.isNotEmpty && programName != name
        ? programName
        : '';
    return [prog, notes].where((s) => s.isNotEmpty).join(' · ');
  }
}

class JobTracks {
  final String jobId;
  final String source;
  final List<MidiTrackInfo> tracks;

  const JobTracks({
    required this.jobId,
    required this.source,
    required this.tracks,
  });

  factory JobTracks.fromJson(Map<String, dynamic> json) => JobTracks(
        jobId: json['job_id'] as String,
        source: json['source'] as String? ?? 'transcription_raw.mid',
        tracks: (json['tracks'] as List<dynamic>? ?? [])
            .map((e) => MidiTrackInfo.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
}

/// Result of ``POST /omr`` (Jianpu image recognition).
class OmrApiResult {
  final String dsl;
  final double confidence;
  final String message;
  final List<int>? deskewedPng;

  const OmrApiResult({
    required this.dsl,
    required this.confidence,
    required this.message,
    this.deskewedPng,
  });

  factory OmrApiResult.fromJson(Map<String, dynamic> json) {
    List<int>? png;
    final b64 = json['deskewed_png_base64'] as String?;
    if (b64 != null && b64.isNotEmpty) {
      png = base64Decode(b64);
    }
    return OmrApiResult(
      dsl: json['dsl'] as String? ?? '',
      confidence: (json['confidence'] as num?)?.toDouble() ?? 0,
      message: json['message'] as String? ?? '',
      deskewedPng: png,
    );
  }
}

/// Client for the FastAPI backend that powers the "upload audio/video" feature.
class ApiClient {
  final String baseUrl;
  final http.Client _http;

  ApiClient({required this.baseUrl, http.Client? client})
      : _http = client ?? http.Client();

  /// Enforced client-side upload ceiling (bytes). Mirrors the backend limit.
  static const int maxUploadBytes = 100 * 1024 * 1024;

  Uri _u(String path) => Uri.parse('$baseUrl$path');

  /// Submit an audio file for transcription. Returns the created job id.
  Future<String> createJob({
    required List<int> bytes,
    required String filename,
    bool removeVocals = false,
    bool extractMelody = false,
    String model = 'muscriptor',
    bool splitAudio = false,
    double splitSeconds = 30,
    String arrangement = 'full',
    String? scoreMode,
  }) async {
    if (bytes.length > maxUploadBytes) {
      throw ApiException('文件超过 100MB 上限 (${bytes.length ~/ (1024 * 1024)}MB)');
    }
    final req = http.MultipartRequest('POST', _u('/jobs'))
      ..fields['remove_vocals'] = removeVocals.toString()
      ..fields['extract_melody'] = extractMelody.toString()
      ..fields['model'] = model
      ..fields['split_audio'] = splitAudio.toString()
      ..fields['split_seconds'] = splitSeconds.toString()
      ..fields['arrangement'] = arrangement
      ..files.add(http.MultipartFile.fromBytes('file', bytes, filename: filename));
    if (scoreMode != null && scoreMode.isNotEmpty) {
      req.fields['score_mode'] = scoreMode;
    }
    final streamed = await _http.send(req);
    final resp = await http.Response.fromStream(streamed);
    if (resp.statusCode != 200 && resp.statusCode != 201) {
      throw ApiException('创建任务失败 (${resp.statusCode}): ${resp.body}');
    }
    return (jsonDecode(resp.body) as Map<String, dynamic>)['job_id'] as String;
  }

  /// Deskew + OCR a Jianpu photo. Returns editable DSL for the preview dialog.
  Future<OmrApiResult> recognizeJianpuImage({
    required List<int> bytes,
    String filename = 'jianpu.jpg',
  }) async {
    if (bytes.length > maxUploadBytes) {
      throw ApiException('图片超过 100MB 上限');
    }
    final req = http.MultipartRequest('POST', _u('/omr'))
      ..files
          .add(http.MultipartFile.fromBytes('file', bytes, filename: filename));
    final streamed = await _http.send(req);
    final resp = await http.Response.fromStream(streamed);
    if (resp.statusCode != 200) {
      throw ApiException('图片识别失败 (${resp.statusCode}): ${resp.body}');
    }
    return OmrApiResult.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<JobStatus> getStatus(String id) async {
    final resp = await _http.get(_u('/jobs/$id'));
    if (resp.statusCode != 200) {
      throw ApiException('查询任务失败 (${resp.statusCode})');
    }
    return JobStatus.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Uri _jobArtifact(
    String id,
    String artifact, {
    List<String>? tracks,
    String? arrange,
    String? pianoStyle,
    String? pianoChords,
    String? scoreMode,
  }) {
    final base = Uri.parse('$baseUrl/jobs/$id/$artifact');
    final params = <String, String>{};
    if (tracks != null && tracks.isNotEmpty) {
      params['tracks'] = tracks.join(',');
    }
    if (arrange != null && arrange.isNotEmpty) {
      params['arrange'] = arrange;
    }
    if (pianoStyle != null && pianoStyle.isNotEmpty) {
      params['piano_style'] = pianoStyle;
    }
    if (pianoChords != null && pianoChords.isNotEmpty) {
      params['piano_chords'] = pianoChords;
    }
    if (scoreMode != null && scoreMode.isNotEmpty) {
      params['score_mode'] = scoreMode;
    }
    if (params.isEmpty) return base;
    return base.replace(queryParameters: params);
  }

  Future<JobTracks> getTracks(String id) async {
    final resp = await _http.get(_u('/jobs/$id/tracks'));
    if (resp.statusCode != 200) {
      throw ApiException('获取音轨列表失败 (${resp.statusCode})');
    }
    return JobTracks.fromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  /// [scoreMode]: ``per_track`` | ``piano_only`` | ``reduce_all`` (see
  /// [ScoreMode]); null → server default.
  Future<String> getMusicXml(
    String id, {
    List<String>? tracks,
    String? arrange,
    String? pianoStyle,
    String? pianoChords,
    String? scoreMode,
  }) async {
    final resp = await _http.get(_jobArtifact(
      id,
      'musicxml',
      tracks: tracks,
      arrange: arrange,
      pianoStyle: pianoStyle,
      pianoChords: pianoChords,
      scoreMode: scoreMode,
    ));
    if (resp.statusCode != 200) {
      throw ApiException(_httpError('获取结果失败', resp.statusCode, resp.body));
    }
    return utf8.decode(resp.bodyBytes);
  }

  /// Download MIDI for [tracks] tokens (null/empty = full multi-track MIDI).
  /// Tokens: ``0``, ``m0`` (melody), ``c0`` (chords).
  /// Set [arrange] to ``piano`` for playable piano reduction.
  /// [scoreMode] reshapes audition MIDI (仅钢琴 / 合并缩谱) to match the score.
  Future<List<int>> getMidi(
    String id, {
    List<String>? tracks,
    String? arrange,
    String? pianoStyle,
    String? pianoChords,
    String? scoreMode,
  }) async {
    final resp = await _http.get(_jobArtifact(
      id,
      'midi',
      tracks: tracks,
      arrange: arrange,
      pianoStyle: pianoStyle,
      pianoChords: pianoChords,
      scoreMode: scoreMode,
    ));
    if (resp.statusCode != 200) {
      throw ApiException(_httpError('获取 MIDI 失败', resp.statusCode, resp.body));
    }
    return resp.bodyBytes;
  }

  /// Always the full multi-track ``transcription_raw.mid``.
  Future<List<int>> getMidiRaw(String id) async {
    final resp = await _http.get(_u('/jobs/$id/midi/raw'));
    if (resp.statusCode != 200) {
      throw ApiException('获取原始 MIDI 失败 (${resp.statusCode})');
    }
    return resp.bodyBytes;
  }

  /// Download ABC for [tracks] tokens (null/empty = full score).
  Future<String> getAbc(
    String id, {
    List<String>? tracks,
    String? arrange,
    String? pianoStyle,
    String? pianoChords,
  }) async {
    final resp = await _http.get(_jobArtifact(
      id,
      'abc',
      tracks: tracks,
      arrange: arrange,
      pianoStyle: pianoStyle,
      pianoChords: pianoChords,
    ));
    if (resp.statusCode != 200) {
      throw ApiException('获取 ABC 失败 (${resp.statusCode})');
    }
    return utf8.decode(resp.bodyBytes);
  }

  /// Poll [getStatus] until the job finishes, forwarding progress to [onUpdate].
  Future<JobStatus> pollUntilDone(
    String id, {
    Duration interval = const Duration(seconds: 2),
    void Function(JobStatus)? onUpdate,
  }) async {
    while (true) {
      final status = await getStatus(id);
      onUpdate?.call(status);
      if (status.isDone || status.isError) return status;
      await Future<void>.delayed(interval);
    }
  }
}

class ApiException implements Exception {
  final String message;
  ApiException(this.message);
  @override
  String toString() => message;
}

String _httpError(String prefix, int status, String body) {
  String detail = body.trim();
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map && decoded['detail'] != null) {
      final d = decoded['detail'];
      detail = d is String ? d : d.toString();
    }
  } catch (_) {}
  if (detail.isEmpty) return '$prefix ($status)';
  return '$prefix ($status): $detail';
}

/// Default backend endpoint.
/// - Web / desktop → localhost, unless the page is served with the API proxy
/// - Android emulator → 10.0.2.2 (host loopback)
///
/// A forwarded preview loads the page from the viewer's browser, so
/// `http://127.0.0.1:8000` is the viewer's machine and the upload fails with
/// "Failed to fetch". Build with `--dart-define=BACKEND_SAME_ORIGIN=true` and
/// serve the page through `tool/serve_web_proxy.py`, which forwards `/jobs`
/// and `/omr` to the backend on the same origin.
const bool _backendSameOrigin = bool.fromEnvironment('BACKEND_SAME_ORIGIN');

final backendBaseUrlProvider = Provider<String>((ref) {
  if (kIsWeb && _backendSameOrigin) return Uri.base.origin;
  if (kIsWeb) return 'http://127.0.0.1:8000';
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
      return 'http://10.0.2.2:8000';
    default:
      return 'http://127.0.0.1:8000';
  }
});

final apiClientProvider = Provider<ApiClient>((ref) {
  return ApiClient(baseUrl: ref.watch(backendBaseUrlProvider));
});
