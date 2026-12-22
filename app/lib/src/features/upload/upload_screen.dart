import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/backend/api_client.dart';
import '../../core/notation/score_export.dart';
import '../../core/notation/score_result_controller.dart';
import '../../core/notation/verovio_renderer.dart';
import '../../widgets/midi_track_picker.dart';
import '../../widgets/score_result_actions.dart';
import '../../widgets/score_view.dart';

class UploadScreen extends ConsumerStatefulWidget {
  const UploadScreen({super.key});

  @override
  ConsumerState<UploadScreen> createState() => _UploadScreenState();
}

class _UploadScreenState extends ConsumerState<UploadScreen> {
  final _result = ScoreResultController();

  bool _extractMelody = false;
  bool _splitAudio = false;
  double _splitSeconds = 30;
  String _model = 'muscriptor';
  bool _busy = false;
  bool _previewPlaying = false;
  bool _trackLoading = false;
  bool _previewLoading = false;
  String _statusText = '';
  double _progress = 0;
  String? _jobId;
  String? _musicXml;
  Uint8List? _midiBytes;
  String? _abcText;
  String? _error;
  List<MidiTrackInfo> _tracks = const [];
  /// Draft selection tokens: ``0``, ``m0``, ``c0``, …
  final Set<String> _selected = {};
  /// Last selection applied to MusicXML / export MIDI / ABC.
  final Set<String> _applied = {};
  bool _arrangePiano = false;
  bool _appliedArrangePiano = false;
  /// Draft / confirmed score-generation mode (MusicXML only; MIDI audition
  /// is unaffected).
  ScoreMode _scoreMode = ScoreMode.perTrack;
  ScoreMode _appliedScoreMode = ScoreMode.perTrack;
  int _reloadToken = 0;
  int _previewToken = 0;

  static const int _maxBytes = ApiClient.maxUploadBytes;

  /// Models that transcribe the full mix and already window long audio.
  bool get _usesFullMix => _model == 'muscriptor' || _model == 'sheetsage2';

  String get _modelHint {
    switch (_model) {
      case 'muscriptor':
        return '完整混音 → 多轨 MIDI；下方勾选音轨后导出/试听';
      case 'yourmt3':
        return '完整混音 → 多乐器 MIDI（含人声）；首次会下载 YourMT3 权重';
      case 'sheetsage2':
        return '整曲 → 主旋律与和弦 MIDI；需先安装 SheetSage2 独立环境';
      case 'mt3':
        return '多轨 MIDI；长音频可打开分段转录';
      case 'crepe':
        return '先分离人声，再提取主旋律';
      default:
        return '轻量多声部转录';
    }
  }

  bool get _selectionDirty {
    if (_tracks.isEmpty) return false;
    if (_arrangePiano != _appliedArrangePiano) return true;
    if (!_arrangePiano && _scoreMode != _appliedScoreMode) return true;
    if (_selected.length != _applied.length) return true;
    return !_selected.containsAll(_applied);
  }

  String? get _arrangeQuery => _arrangePiano ? 'piano' : null;

  @override
  void initState() {
    super.initState();
    _result.onPlayingChanged = (playing) {
      if (mounted) setState(() => _previewPlaying = playing);
    };
    _result.attach();
  }

  @override
  void dispose() {
    _result.dispose();
    super.dispose();
  }

  List<String>? _tracksQueryFor(Set<String> ids) {
    if (_tracks.isEmpty) return null;
    final allSources = _tracks
        .map((t) => MidiTrackPicker.sourceToken(t.index))
        .toSet();
    // Full original multi-track only (no derived) → omit query.
    if (ids.length == allSources.length &&
        ids.containsAll(allSources) &&
        ids.every((t) => !t.startsWith('m') && !t.startsWith('c'))) {
      return null;
    }
    final sorted = ids.toList()
      ..sort((a, b) {
        int rank(String t) {
          if (t.startsWith('m')) return 1000000 + int.parse(t.substring(1));
          if (t.startsWith('c')) return 2000000 + int.parse(t.substring(1));
          return int.parse(t);
        }

        return rank(a).compareTo(rank(b));
      });
    return sorted;
  }

  Future<void> _pickAndUpload() async {
    await _result.stop();
    setState(() {
      _error = null;
      _musicXml = null;
      _midiBytes = null;
      _abcText = null;
      _jobId = null;
      _tracks = const [];
      _selected.clear();
      _applied.clear();
      _arrangePiano = false;
      _appliedArrangePiano = false;
      _appliedScoreMode = _scoreMode;
    });

    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const [
        'mp3', 'wav', 'm4a', 'aac', 'flac', 'ogg', // audio
        'mp4', 'mov', 'mkv', 'webm', // video (audio extracted server-side)
      ],
    );
    if (file == null) return;

    final size = await file.length();
    if (size > _maxBytes) {
      setState(() => _error =
          '文件 ${(size / (1024 * 1024)).toStringAsFixed(1)}MB 超过 100MB 上限，请先压缩或裁剪');
      return;
    }
    final bytes = await file.readAsBytes();

    final api = ref.read(apiClientProvider);
    setState(() {
      _busy = true;
      _statusText = '上传中…';
      _progress = 0;
    });

    try {
      final jobId = await api.createJob(
        bytes: bytes,
        filename: file.name,
        removeVocals: false,
        extractMelody: _usesFullMix ? false : _extractMelody,
        model: _model,
        splitAudio: _usesFullMix || _model == 'crepe' ? false : _splitAudio,
        splitSeconds: _splitSeconds,
        arrangement: 'full',
        scoreMode: _scoreMode.wire,
      );
      final status = await api.pollUntilDone(
        jobId,
        onUpdate: (s) {
          if (!mounted) return;
          setState(() {
            _statusText = '处理中: ${s.stage ?? s.state}';
            _progress = s.progress;
          });
        },
      );
      if (status.isError) {
        final detail = (status.error ?? '').trim();
        setState(() {
          _error = detail.isEmpty ? '处理失败: 未知错误' : detail;
        });
      } else {
        List<MidiTrackInfo> tracks = const [];
        String? trackErr;
        try {
          tracks = (await api.getTracks(jobId)).tracks;
        } catch (e) {
          trackErr = '音轨列表加载失败: $e';
        }
        setState(() {
          _jobId = jobId;
          _tracks = tracks;
          _selected
            ..clear()
            ..addAll(tracks.map((t) => MidiTrackPicker.sourceToken(t.index)));
          _applied
            ..clear()
            ..addAll(tracks.map((t) => MidiTrackPicker.sourceToken(t.index)));
          if (trackErr != null) {
            _error = trackErr;
          }
        });
        await _applySelection();
      }
    } catch (e) {
      setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Regenerate MusicXML / MIDI for the current draft selection.
  /// ABC is fetched lazily on export (it is slow and unused by the preview).
  Future<void> _applySelection() async {
    final jobId = _jobId;
    if (jobId == null) return;
    if (_tracks.isNotEmpty && _selected.isEmpty) {
      setState(() => _error = '请至少勾选一条音轨');
      return;
    }

    final token = ++_reloadToken;
    final api = ref.read(apiClientProvider);
    final q = _tracksQueryFor(_selected);
    setState(() {
      _trackLoading = true;
      _error = null;
      _abcText = null; // invalidate until next export
    });
    try {
      final arrange = _arrangeQuery;
      final scoreMode = _scoreMode;
      // Sequential: MIDI first, then MusicXML from the same cached arrange.
      // Parallel calls raced on writing exports/piano_*.mid and could diverge.
      Uint8List? midi;
      try {
        midi = Uint8List.fromList(
          await api.getMidi(
            jobId,
            tracks: q,
            arrange: arrange,
            scoreMode: arrange == null ? scoreMode.wire : null,
          ),
        );
      } catch (_) {
        midi = null;
      }
      final xml = await api.getMusicXml(
        jobId,
        tracks: q,
        arrange: arrange,
        scoreMode: scoreMode.wire,
      );
      if (!mounted || token != _reloadToken) return;
      await _result.stop();
      setState(() {
        _musicXml = xml;
        _midiBytes = midi;
        _applied
          ..clear()
          ..addAll(_selected);
        _appliedArrangePiano = _arrangePiano;
        _appliedScoreMode = scoreMode;
      });
    } catch (e) {
      if (mounted && token == _reloadToken) {
        setState(() => _error = '加载选中音轨失败: $e');
      }
    } finally {
      if (mounted && token == _reloadToken) {
        setState(() => _trackLoading = false);
      }
    }
  }

  void _toggleToken(String token, bool? checked) {
    setState(() {
      if (checked == true) {
        _selected.add(token);
      } else {
        _selected.remove(token);
      }
      _error = null;
    });
  }

  void _selectAllSources(bool all) {
    setState(() {
      _selected.clear();
      if (all) {
        _selected.addAll(
          _tracks.map((t) => MidiTrackPicker.sourceToken(t.index)),
        );
      }
      _error = null;
    });
  }

  /// Audition the last-confirmed selection (same MIDI as export / score).
  Future<void> _togglePreview() async {
    if (_previewPlaying) {
      await _result.stop();
      return;
    }
    if (_selectionDirty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('音轨/谱面选项已变更，请先点「确认」再试听')),
      );
      return;
    }
    if (_tracks.isNotEmpty && _applied.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请至少勾选一条音轨再试听')),
      );
      return;
    }

    final jobId = _jobId;
    final messenger = ScaffoldMessenger.of(context);
    final token = ++_previewToken;

    try {
      late final Uint8List midi;
      final cached = _midiBytes;
      if (cached != null && cached.isNotEmpty) {
        midi = cached;
      } else {
        if (jobId == null) {
          messenger.showSnackBar(
            const SnackBar(content: Text('当前结果没有 MIDI，无法试听')),
          );
          return;
        }
        setState(() => _previewLoading = true);
        final api = ref.read(apiClientProvider);
        final q = _tracksQueryFor(_applied);
        final arrange = _appliedArrangePiano ? 'piano' : null;
        final fetched = Uint8List.fromList(
          await api.getMidi(
            jobId,
            tracks: q,
            arrange: arrange,
            scoreMode: arrange == null ? _appliedScoreMode.wire : null,
          ),
        );
        if (!mounted || token != _previewToken) return;
        if (fetched.isEmpty) {
          messenger.showSnackBar(
            const SnackBar(content: Text('当前结果没有 MIDI，无法试听（请升级后端）')),
          );
          return;
        }
        midi = fetched;
        if (mounted) setState(() => _midiBytes = fetched);
      }
      await _result.togglePreview(midiBytes: midi);
    } catch (e) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text('试听失败: $e')));
      }
    } finally {
      if (mounted && token == _previewToken) {
        setState(() => _previewLoading = false);
      }
    }
  }

  Future<void> _export(String kind) async {
    if (kind == 'preview') {
      await _togglePreview();
      return;
    }
    if (_selectionDirty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('音轨/谱面选项已变更，请先点「确认」再导出谱子')),
      );
      return;
    }
    final export = const ScoreExport();
    final messenger = ScaffoldMessenger.of(context);
    final api = ref.read(apiClientProvider);
    final jobId = _jobId;
    try {
      switch (kind) {
        case 'musicxml':
          final xml = _musicXml;
          if (xml == null) return;
          final where = await export.saveMusicXmlText(xml, name: 'upload');
          messenger.showSnackBar(SnackBar(content: Text('已导出 MusicXML：$where')));
        case 'midi':
          final midi = _midiBytes;
          if (midi == null) {
            messenger.showSnackBar(
              const SnackBar(content: Text('当前结果没有 MIDI')),
            );
            return;
          }
          final where = await export.saveMidiBytes(midi, name: 'upload');
          messenger.showSnackBar(SnackBar(content: Text('已导出 MIDI：$where')));
        case 'midi_raw':
          if (jobId == null) return;
          final raw = Uint8List.fromList(await api.getMidiRaw(jobId));
          final where =
              await export.saveMidiBytes(raw, name: 'transcription_raw');
          messenger.showSnackBar(SnackBar(content: Text('已导出原始 MIDI：$where')));
        case 'abc':
          var abc = _abcText;
          if (abc == null || abc.trim().isEmpty) {
            if (jobId == null) {
              messenger.showSnackBar(
                const SnackBar(content: Text('当前结果没有 ABC')),
              );
              return;
            }
            try {
              final fetched = await api.getAbc(
                jobId,
                tracks: _tracksQueryFor(_applied),
                arrange: _appliedArrangePiano ? 'piano' : null,
              );
              abc = fetched;
              if (mounted) setState(() => _abcText = fetched);
            } catch (e) {
              messenger.showSnackBar(SnackBar(content: Text('生成 ABC 失败: $e')));
              return;
            }
          }
          if (abc.trim().isEmpty) {
            messenger.showSnackBar(
              const SnackBar(content: Text('当前结果没有 ABC')),
            );
            return;
          }
          final where = await export.saveAbcText(abc, name: 'upload');
          messenger.showSnackBar(SnackBar(content: Text('已导出 ABC：$where')));
        case 'pdf':
          final xml = _musicXml;
          if (xml == null) return;
          final renderer = ref.read(verovioRendererProvider);
          final first = await renderer.engrave(xml, page: 1);
          final svgs = <String>[first.svg];
          for (var p = 2; p <= first.pageCount; p++) {
            svgs.add((await renderer.engrave(xml, page: p)).svg);
          }
          final where = await export.sharePdfPages(svgs, name: 'upload');
          messenger.showSnackBar(SnackBar(content: Text('已导出 PDF：$where')));
      }
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('导出失败: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasResult = _musicXml != null && !_busy;
    final actionsEnabled =
        hasResult && !_trackLoading && !_previewLoading;
    return Scaffold(
      appBar: AppBar(
        title: const Text('上传音频/视频转五线谱'),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () => context.go('/'),
        ),
        actions: [
          ScoreResultActions(
            enabled: actionsEnabled,
            playing: _previewPlaying,
            includeAbc: true,
            includeRawMidi: _jobId != null,
            onPreview: _togglePreview,
            onExport: _export,
          ),
        ],
      ),
      body: Column(
        children: [
          if (!_usesFullMix)
            SwitchListTile(
              title: const Text('只提取主旋律（人声）'),
              subtitle: const Text('Demucs 分离人声后转录；关闭则转完整混音'),
              value: _extractMelody,
              onChanged:
                  _busy ? null : (v) => setState(() => _extractMelody = v),
            ),
          if (!_usesFullMix && _model != 'crepe') ...[
            SwitchListTile(
              title: const Text('分段转录'),
              subtitle: Text(
                _splitAudio
                    ? '先按 ${_splitSeconds.toInt()} 秒切段，再逐段转谱并合并（适合长音频 / MT3）'
                    : '整段一次转录',
              ),
              value: _splitAudio,
              onChanged:
                  _busy ? null : (v) => setState(() => _splitAudio = v),
            ),
            if (_splitAudio)
              ListTile(
                title: const Text('分段时长'),
                trailing: DropdownButton<double>(
                  value: _splitSeconds,
                  items: const [
                    DropdownMenuItem(value: 15, child: Text('15 秒')),
                    DropdownMenuItem(value: 30, child: Text('30 秒')),
                    DropdownMenuItem(value: 45, child: Text('45 秒')),
                    DropdownMenuItem(value: 60, child: Text('60 秒')),
                  ],
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => _splitSeconds = v ?? 30),
                ),
              ),
          ],
          ListTile(
            title: const Text('转录模型'),
            subtitle: Text(_modelHint),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: DropdownButton<String>(
              isExpanded: true,
              value: _model,
              items: const [
                DropdownMenuItem(
                    value: 'muscriptor',
                    child: Text('MuScriptor（多乐器混音）')),
                DropdownMenuItem(
                    value: 'yourmt3', child: Text('YourMT3（多乐器）')),
                DropdownMenuItem(
                    value: 'sheetsage2',
                    child: Text('SheetSage2（主旋律与和弦）')),
                DropdownMenuItem(value: 'mt3', child: Text('MT3（多轨）')),
                DropdownMenuItem(
                    value: 'crepe', child: Text('CREPE（人声主旋律）')),
                DropdownMenuItem(
                    value: 'basic_pitch', child: Text('Basic Pitch（轻量）')),
              ],
              onChanged: _busy
                  ? null
                  : (v) => setState(() => _model = v ?? 'muscriptor'),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: FilledButton.icon(
              onPressed: _busy ? null : _pickAndUpload,
              icon: const Icon(Icons.upload_file),
              label: const Text('选择文件并上传 (≤100MB)'),
            ),
          ),
          if (_busy) ...[
            LinearProgressIndicator(value: _progress == 0 ? null : _progress),
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(_statusText),
            ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          if (_tracks.isNotEmpty)
            MidiTrackPicker(
              tracks: _tracks,
              selected: _selected,
              dirty: _selectionDirty,
              enabled: !_busy,
              confirming: _trackLoading,
              arrangePiano: _arrangePiano,
              onArrangePianoChanged: (v) => setState(() {
                _arrangePiano = v;
                _error = null;
              }),
              scoreMode: _scoreMode,
              onScoreModeChanged: (m) => setState(() {
                _scoreMode = m;
                _error = null;
              }),
              onToggleToken: _toggleToken,
              onSelectAllSources: _selectAllSources,
              onConfirm: _applySelection,
            ),
          if (_trackLoading || _previewLoading)
            const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: _musicXml == null
                ? const Center(child: Text('上传后在此显示五线谱结果'))
                : ScoreView(musicXml: _musicXml!),
          ),
        ],
      ),
    );
  }
}
