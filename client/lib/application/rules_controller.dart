import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/rules.dart';
import '../infrastructure/storage/rule_repository.dart';

/// Injected in `main` for the real app; null in demo/tests that do not need
/// persistence.
final ruleRepositoryProvider = Provider<JsonRuleRepository?>((ref) => null);

final rulesProvider = NotifierProvider<RulesController, RulesUiState>(
  RulesController.new,
);

class RulesUiState {
  const RulesUiState({
    this.set = const PolicyRuleSet(),
    this.loaded = false,
    this.loadError,
    this.notice,
    this.noticeIsError = false,
    this.saving = false,
  });

  final PolicyRuleSet set;
  final bool loaded;
  final String? loadError;
  final String? notice;
  final bool noticeIsError;
  final bool saving;

  List<PolicyRule> get rules => set.rules;
  List<RuleConflict> get conflicts => detectRuleConflicts(set);
  String get versionLabel => set.versionLabel;

  RulesUiState copyWith({
    PolicyRuleSet? set,
    bool? loaded,
    Object? loadError = _keep,
    Object? notice = _keep,
    bool? noticeIsError,
    bool? saving,
  }) => RulesUiState(
    set: set ?? this.set,
    loaded: loaded ?? this.loaded,
    loadError: identical(loadError, _keep)
        ? this.loadError
        : loadError as String?,
    notice: identical(notice, _keep) ? this.notice : notice as String?,
    noticeIsError: noticeIsError ?? this.noticeIsError,
    saving: saving ?? this.saving,
  );

  static const Object _keep = Object();
}

class RulesController extends Notifier<RulesUiState> {
  JsonRuleRepository? _repository;
  Future<void> ready = Future.value();
  bool _disposed = false;

  @override
  RulesUiState build() {
    _disposed = false;
    ref.onDispose(() => _disposed = true);
    _repository = ref.watch(ruleRepositoryProvider);
    if (_repository != null) {
      ready = _load(_repository!);
    } else {
      return const RulesUiState(loaded: true);
    }
    return const RulesUiState();
  }

  Future<void> _load(JsonRuleRepository repository) async {
    try {
      final set = await repository.load();
      if (_disposed) return;
      state = state.copyWith(set: set, loaded: true, loadError: null);
    } catch (error) {
      if (_disposed) return;
      state = state.copyWith(
        loaded: true,
        loadError: error is FormatException ? error.message : '规则文件无法读取。',
      );
    }
  }

  Future<void> reload() async {
    final repository = _repository;
    if (repository == null || state.saving) return;
    state = state.copyWith(loaded: false, notice: null, noticeIsError: false);
    await _load(repository);
  }

  /// Adds or updates one rule. Returns an error message for the editor, or
  /// null after the change was saved.
  Future<String?> saveRule({
    String? id,
    required RuleKind kind,
    required String target,
    required RuleAction action,
    DomainMatch match = DomainMatch.suffix,
    bool enabled = true,
  }) async {
    if (!state.loaded || state.saving) return '规则正在读取或保存，请稍后重试。';
    if (state.loadError != null) {
      return '请先重置规则文件后再编辑。';
    }
    PolicyRuleSet next;
    try {
      next = upsertRule(
        state.set,
        id: id,
        kind: kind,
        target: target,
        action: action,
        match: match,
        enabled: enabled,
      );
    } on FormatException catch (error) {
      return error.message;
    }
    if (next.version == state.set.version) return null;
    final saved = await _persist(next, '规则已保存 · ${next.versionLabel}');
    return saved ? null : '规则保存失败，未应用本次更改。';
  }

  Future<bool> setEnabled(String id, bool enabled) async {
    if (!state.loaded || state.saving || state.loadError != null) return false;
    final next = setRuleEnabled(state.set, id, enabled);
    if (identical(next, state.set)) return true;
    return _persist(next, enabled ? '已启用规则并更新规则版本' : '已停用规则并更新规则版本');
  }

  Future<bool> remove(String id) async {
    if (!state.loaded || state.saving || state.loadError != null) return false;
    final next = removeRule(state.set, id);
    if (identical(next, state.set)) return true;
    return _persist(next, '已删除规则 · ${next.versionLabel}');
  }

  Future<bool> resetAll() async {
    final repository = _repository;
    if (repository == null || !state.loaded || state.saving) return false;
    state = state.copyWith(saving: true);
    try {
      final next = PolicyRuleSet(
        version: state.set.version + 1,
        updatedAt: DateTime.now(),
      );
      await repository.save(next, reset: true);
      if (_disposed) return false;
      state = state.copyWith(
        set: next,
        saving: false,
        loadError: null,
        notice: '规则文件已重置。',
        noticeIsError: false,
      );
      return true;
    } catch (_) {
      if (_disposed) return false;
      state = state.copyWith(
        saving: false,
        notice: '重置规则失败。',
        noticeIsError: true,
      );
      return false;
    }
  }

  void showNotice(String? message, {bool error = false}) {
    state = state.copyWith(notice: message, noticeIsError: error);
  }

  Future<bool> _persist(PolicyRuleSet next, String notice) async {
    final repository = _repository;
    final previous = state.set;
    if (repository == null) {
      state = state.copyWith(set: next, notice: notice, noticeIsError: false);
      return true;
    }
    state = state.copyWith(saving: true, notice: null);
    try {
      await repository.save(next);
      if (_disposed) return false;
      state = state.copyWith(
        set: next,
        saving: false,
        notice: notice,
        noticeIsError: false,
        loadError: null,
      );
      return true;
    } catch (_) {
      if (_disposed) return false;
      state = state.copyWith(
        set: previous,
        saving: false,
        notice: '写入规则文件失败，已保留上一版已验证的规则。',
        noticeIsError: true,
      );
      return false;
    }
  }
}
