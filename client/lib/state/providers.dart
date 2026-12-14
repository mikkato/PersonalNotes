import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pncore/pncore.dart' as core;
import 'package:shared_preferences/shared_preferences.dart';

import '../db/dao.dart';
import '../db/database.dart';
import '../crypto/session.dart';
import '../llm/llm_client.dart';
import '../llm/llm_settings.dart';
import '../strings.dart';
import '../sync/orchestrator.dart';
import '../util/applog.dart';

/// Global wiring (design §6/§7). Widgets use these providers.

final databaseProvider = Provider<AppDatabase>((ref) {
  throw UnimplementedError('overridden in main');
});

final daoProvider = Provider<Dao>((ref) => Dao(ref.watch(databaseProvider)));

final mkSessionProvider = Provider<MkSession>((ref) => MkSession());

/// Стабильный meta-ключ вывода MK ('pn_account'; NE email). null = ещё не
/// настроен (первый запуск).
final accountProvider = StateProvider<String?>((ref) => null);

final lockedProvider = StateProvider<bool>((ref) => true);

/// v1.9.6 «окно разблокировки»: до этого момента возврат из паузы НЕ
/// требует повторной разблокировки — пользователь может переключаться
/// между приложениями (копировать/вставлять) без постоянного ввода
/// пароля/PIN. Ставится при каждой успешной разблокировке (пароль,
/// биометрия, восстановление из .pnkit), длительность 3 минуты.
/// Механика — как consumeUnlock: MK на паузе по-прежнему уходит из памяти,
/// но на resumed в пределах окна молча поднимается из secure storage.
final unlockGraceUntilProvider = StateProvider<DateTime?>((ref) => null);

const kUnlockGrace = Duration(minutes: 3);

/// Inert transport for the decryption-only DiskSyncClient in
/// NotesNotifier.refresh() — the local DB drift is the source, no network.
class _LocalDiskTransport implements core.DiskTransport {
  @override
  Future<Uint8List?> get() async => null;
  @override
  Future<void> put(Uint8List data) async {}
  @override
  Future<String?> sha() async => null;
}

final orchestratorProvider = Provider<SyncOrchestrator>((ref) {
  final o = SyncOrchestrator(
    db: ref.watch(databaseProvider),
    session: ref.watch(mkSessionProvider),
    // OAuth-токен Диска живёт в secure storage ('pn.disk_token').
    diskToken: () => ref.read(mkSessionProvider).diskToken(),
    account: () async =>
        await Dao(ref.read(databaseProvider)).metaGet('pn_account') ??
        'default',
    diskPath: () async =>
        await Dao(ref.read(databaseProvider)).metaGet('disk_file') ??
        kDiskFileDefault,
    // 401/403 от Диска — OAuth пережить не могём. НЕ локам сессию:
    // истёкший токен Диска не компрометирует локальный хранилище, а лок
    // выкидывал юзера на UnlockScreen и гонял его по кругу (unlock →
    // syncNow → 401 → лок), не давая добраться до настроек токена.
    // Баннер «обновить токен» в списке заметок — entry point смены токена.
    onTokenExpired: () async =>
        AppLog.i('sync', 'сессия цела; требуем новый OAuth-токен диска'),
    // v1.8.0 «Хранить локально»: sync полностью выключён в локальном режиме.
    localOnly: () async =>
        await Dao(ref.read(databaseProvider)).metaGet('local_only') == '1',
  );
  // GAP-2: connectivity_plus was declared but never wired — start watching
  // so reconnecting Wi-Fi/data drains the outbox immediately. Android-only:
  // desktop/test hosts either lack the plugin or leave its channel pending,
  // which leaks a live subscription/timer into every widget test.
  // macOS-порт: на живом хосте канал отвечает сразу, тестовый исключён явно.
  if (Platform.isAndroid ||
      (Platform.isMacOS &&
          !Platform.environment.containsKey('FLUTTER_TEST'))) {
    o.startConnectivityWatch();
  }
  ref.onDispose(o.dispose);
  return o;
});

final syncStatusProvider = StreamProvider<SyncStatus>((ref) {
  final o = ref.watch(orchestratorProvider);
  return o.statusStream;
});

/// v1.8.0: режим «Хранить локально» (выбор при стартовой настройке).
/// От него зависит видимость пункта «Локальное хранилище» в настройках.
final localOnlyProvider = FutureProvider<bool>((ref) async =>
    await Dao(ref.watch(databaseProvider)).metaGet('local_only') == '1');

// ---------- notes ----------

class NotesState {
  final List<NoteRow> notes; // non-trashed, filtered, sorted
  final Map<String, String> snippets; // FTS snippet by id (search mode)
  final bool loading;
  /// v1.4.1 статус-бар: все живые заметки (до фильтров) и их размер в памяти
  final int allCount;
  final int allBytes;
  /// v1.7.3: живые строки (для детектора похожих) — id -> row.
  final Map<String, NoteRow> allLive;
  const NotesState(
      {this.notes = const [],
      this.snippets = const {},
      this.loading = true,
      this.allCount = 0,
      this.allBytes = 0,
      this.allLive = const {}});
}

enum SortMode { modifiedDesc, modifiedAsc, createdDesc, createdAsc, alphaAsc, alphaDesc }

class NotesNotifier extends StateNotifier<NotesState> {
  final Ref ref;
  String query = '';
  Set<String> tagFilter = {};
  String? folderFilter; // null = all, '' = root
  SortMode sort = SortMode.modifiedDesc;
  bool showTrash = false;

  NotesNotifier(this.ref) : super(const NotesState()) {
    ref.listen<AsyncValue<SyncStatus>>(syncStatusProvider, (_, _) => refresh());
  }

  /// MINOR-4: id -> decrypted row keyed on envelope; hit means no unseal.
  final Map<String, NoteRow> _decCache = {};
  /// v1.7: отпечаток MK, для которого построен кэш. Смена ключа (logout,
  /// разблокировка другим способом, recovery) обязана сбрасывать кэш — иначе
  /// старые строкиmaskируют несовпадение ключа до рестарта процесса.
  String? _decCacheMkFp;

  static String _mkFp(Uint8List mk) =>
      crypto.sha256.convert(mk).toString().substring(0, 16);

  Future<void> refresh() async {
    final db = ref.read(databaseProvider);
    final dao = ref.read(daoProvider);
    final mk = ref.read(mkSessionProvider).mk;
    if (mk == null) {
      state = const NotesState(loading: false);
      return;
    }
    final fp = _mkFp(mk);
    if (fp != _decCacheMkFp) {
      _decCache.clear();
      _decCacheMkFp = fp;
    }
    // Server-less revision: the drift DB is the source (post-sync persist);
    // a decryption-only DiskSyncClient provides getNote's dec-cache/unseal.
    final c = core.DiskSyncClient(mk, 'local', _LocalDiskTransport());
    for (final r in await db.select(db.items).get()) {
      if (r.kind != 'note') continue;
      c.items[r.id] = core.LocalItem(r.id, r.kind, r.bodyEnvelopeB64,
          jsonDecode(r.openMeta) as Map, r.version, r.syncedVersion,
          r.updatedAt, r.dirty);
    }
    var rows = <NoteRow>[];
    for (final id in c.items.keys) {
      final it = c.items[id]!;
      // MINOR-4: decrypted-кэш — unseal only rows whose envelope changed.
      final cached = _decCache[id];
      if (cached != null && cached.envelopeB64 == it.body) {
        rows.add(cached.copyWith(dirty: it.dirty, updatedAt: it.updatedAt,
            syncedVersion: it.syncedVersion, version: it.version));
        continue;
      }
      try {
        final (text, meta) = c.getNote(id);
        final row = NoteRow(
          id: id,
          kind: it.kind,
          envelopeB64: it.body,
          openMeta: it.openMeta,
          version: it.version,
          syncedVersion: it.syncedVersion,
          updatedAt: it.updatedAt,
          dirty: it.dirty,
          title: (meta['title'] as String?) ?? '',
          text: text,
          meta: meta,
        );
        _decCache[id] = row;
        rows.add(row);
      } catch (_) {
        // v1.7: нечитаемый конверт — явный флаг, НЕ пустая заметка.
        AppLog.i('app', 'unseal failed for $id — строка помечена как нечитаемая');
        rows.add(NoteRow(
          id: id,
          kind: 'note',
          envelopeB64: it.body,
          openMeta: it.openMeta,
          version: it.version,
          syncedVersion: it.syncedVersion,
          updatedAt: it.updatedAt,
          dirty: it.dirty,
          title: kUntitled,
          text: '',
          meta: const {},
          undecryptable: true,
        ));
      }
    }
    if (showTrash) {
      rows = rows.where((n) => n.deleted).toList();
    } else {
      rows = rows.where((n) => !n.deleted).toList();
    }
    if (tagFilter.isNotEmpty) {
      rows = rows.where((n) => n.tags.any(tagFilter.contains)).toList();
    }
    if (folderFilter != null) {
      rows = folderFilter == ''
          ? rows.where((n) => n.folderId == null).toList()
          : rows.where((n) => n.folderId == folderFilter).toList();
    }
    Map<String, String> snippets = const {};
    if (query.isNotEmpty) {
      snippets = await dao.search(query);
      rows = rows.where((n) => snippets.containsKey(n.id)).toList();
    }
    int cmp(NoteRow a, NoteRow b) {
      switch (sort) {
        case SortMode.modifiedDesc:
          return b.updatedAt.compareTo(a.updatedAt);
        case SortMode.modifiedAsc:
          return a.updatedAt.compareTo(b.updatedAt);
        case SortMode.createdDesc:
        case SortMode.createdAsc:
          // ULID prefix is the creation time
          final r = a.id.compareTo(b.id);
          return sort == SortMode.createdAsc ? r : -r;
        case SortMode.alphaAsc:
          return a.title.toLowerCase().compareTo(b.title.toLowerCase());
        case SortMode.alphaDesc:
          return b.title.toLowerCase().compareTo(a.title.toLowerCase());
      }
    }

    rows.sort(cmp);
    final pinned = rows.where((n) => n.pinned).toList();
    final rest = rows.where((n) => !n.pinned).toList();
    // статус-бар: число и вес живых заметок (все, без фильтра/поиска)
    final live = rows.where((n) => !n.deleted).toList();
    state = NotesState(
        notes: [...pinned, ...rest],
        snippets: snippets,
        loading: false,
        allCount: live.length,
        allBytes:
            live.fold<int>(0, (s, n) => s + n.envelopeB64.length),
        allLive: {for (final n in live) n.id: n});
  }

  void setQuery(String q) {
    query = q;
    refresh();
  }

  void setSort(SortMode m) {
    sort = m;
    refresh();
  }

  void setTagFilter(Set<String> t) {
    tagFilter = t;
    refresh();
  }

  void setFolderFilter(String? f) {
    folderFilter = f;
    refresh();
  }

  void setTrashMode(bool t) {
    showTrash = t;
    refresh();
  }
}

final notesProvider =
    StateNotifierProvider<NotesNotifier, NotesState>((ref) => NotesNotifier(ref));

// ---------- tags / folders ----------

class KindItemsNotifier extends StateNotifier<List<NoteRow>> {
  final Ref ref;
  final String kind;
  KindItemsNotifier(this.ref, {required this.kind}) : super(const []) {
    refresh();
    ref.listen<AsyncValue<SyncStatus>>(syncStatusProvider, (_, _) => refresh());
  }

  Future<void> refresh() async {
    final mk = ref.read(mkSessionProvider).mk;
    if (mk == null) return;
    final db = ref.read(databaseProvider);
    final rows = await (ref
            .read(databaseProvider)
            .select(db.items)
          ..where((t) => t.kind.equals(kind)))
        .get();
    final out = <NoteRow>[];
    for (final r in rows) {
      try {
        // v1.7 BUGFIX: раньше здесь первым вызывался unsealNote, который для
        // tag/folder-конвертов всегда бросает SealException (в body нет 'text')
        // — catch глотал его, и списки тегов/папок были навсегда пусты.
        final body = core.unsealTagFolder(r.id, mk, r.bodyEnvelopeB64);
        out.add(NoteRow(
          id: r.id,
          kind: kind,
          envelopeB64: r.bodyEnvelopeB64,
          openMeta: jsonDecode(r.openMeta) as Map,
          version: r.version,
          syncedVersion: r.syncedVersion,
          updatedAt: r.updatedAt,
          dirty: r.dirty,
          title: body['name'] as String? ?? '',
          text: '',
          meta: {'name': body['name'], 'index': body['index']},
        ));
      } catch (_) {}
    }
    // v2.0.3: теги, назначенные заметкам, но отсутствующие в справочнике
    // (проставлялись до введения справочника) — показываем как «виртуальные»
    // пункты с id='virtual:<имя>'; переименование/удаление таких тегов
    // переписывает меты заметок (см. rename/remove).
    if (kind == 'tag') {
      final used = <String>{};
      for (final n in ref.read(notesProvider).allLive.values) {
        used.addAll(n.tags);
      }
      final have = out.map((t) => t.title).toSet();
      var idx = out.length;
      for (final name in (used.difference(have)).toList()..sort()) {
        out.add(NoteRow(
            id: 'virtual:$name',
            kind: kind,
            envelopeB64: '',
            openMeta: const {'virtual': true},
            version: 0,
            syncedVersion: 0,
            updatedAt: '',
            dirty: false,
            title: name,
            text: '',
            meta: {'name': name, 'index': idx++, 'virtual': true}));
      }
    }
    out.sort((a, b) =>
        ((a.meta['index'] as int?) ?? 0).compareTo((b.meta['index'] as int?) ?? 0));
    state = out;
  }

  /// v2.0.3: переписать тег во всех живых заметках.
  /// from!=null, to!=null — замена; to==null — удаление тега из мет.
  Future<void> rewriteNotesTag(String from, {String? to}) async {
    final orch = ref.read(orchestratorProvider);
    for (final n in ref.read(notesProvider).allLive.values) {
      if (!n.tags.contains(from) || n.undecryptable) continue;
      final nt = to == null
          ? n.tags.where((t) => t != from).toList()
          : n.tags.map((t) => t == from ? to : t).toList();
      final meta = Map.of(n.meta)..['tags'] = nt;
      try {
        await orch.saveNote(n.id, n.text, meta);
      } catch (_) {}
    }
    orch.scheduleSoon();
  }

  Future<void> create(String name) async {
    final mk = ref.read(mkSessionProvider).mk;
    if (mk == null) return;
    final id = core.ulid();
    final index = state.length;
    final meta = {
      'title': name,
      'tags': <String>[],
      'pinned': false,
      'folderId': null,
      'markdown': false,
      'deleted': false,
      'trashedAt': null,
    };
    final env = core.sealTagFolder(id, mk, {'name': name, 'index': index}, meta);
    await ref.read(daoProvider).upsertDecrypted(
        id: id,
        kind: kind,
        envelopeB64: env,
        openMeta: {},
        version: 1,
        syncedVersion: 0,
        updatedAt: core.nowIso(),
        dirty: true,
        text: '',
        meta: {...meta, 'name': name, 'index': index});
    ref.read(orchestratorProvider).scheduleSoon();
    await refresh();
  }

  Future<void> rename(String id, String name) async {
    final mk = ref.read(mkSessionProvider).mk;
    if (mk == null) return;
    // v2.0.3: «виртуальный» тег (есть в метах заметок, нет в справочнике) —
    // переименование = замена во всех метах заметок, справочник не трогаем
    if (id.startsWith('virtual:')) {
      final old = id.substring('virtual:'.length);
      if (old == name) return;
      await rewriteNotesTag(old, to: name);
      await refresh();
      return;
    }
    final cur = state.firstWhere((t) => t.id == id);
    final oldName = cur.meta['name'] as String? ?? cur.title;
    final meta = Map.of(cur.meta)..remove('name')..remove('index');
    meta['title'] = name;
    final env = core.sealTagFolder(
        id, mk, {'name': name, 'index': cur.meta['index']}, meta);
    await ref.read(daoProvider).upsertDecrypted(
        id: id,
        kind: kind,
        envelopeB64: env,
        openMeta: cur.openMeta,
        version: cur.version + 1,
        syncedVersion: cur.syncedVersion,
        updatedAt: core.nowIso(),
        dirty: true,
        text: '',
        meta: {...meta, 'name': name, 'index': cur.meta['index']});
    // v2.0.3: переименование справочного тега обновляет и назначения в
    // метах заметок — иначе на заметках оставалось старое имя-призрак
    if (kind == 'tag' && oldName != name && oldName.isNotEmpty) {
      await rewriteNotesTag(oldName, to: name);
    }
    ref.read(orchestratorProvider).scheduleSoon();
    await refresh();
  }

  Future<void> remove(String id) async {
    // v2.0.3: виртуальный тег — только снять назначения с заметок
    if (id.startsWith('virtual:')) {
      await rewriteNotesTag(id.substring('virtual:'.length));
      await refresh();
      return;
    }
    // disk revision: удаление = tombstone в контейнере (разойдётся по
    // устройствам), а не только локальный delete
    if (kind == 'tag') {
      final cur = state.where((t) => t.id == id).firstOrNull;
      final name = cur?.meta['name'] as String? ?? cur?.title;
      if (name != null && name.isNotEmpty) await rewriteNotesTag(name);
    }
    await ref.read(orchestratorProvider).purgeLocal([id]);
    await refresh();
  }
}

class TagsNotifier extends KindItemsNotifier {
  TagsNotifier(super.ref) : super(kind: 'tag');
}

class FoldersNotifier extends KindItemsNotifier {
  FoldersNotifier(super.ref) : super(kind: 'folder');
}

final tagsProvider =
    StateNotifierProvider<TagsNotifier, List<NoteRow>>(
        (ref) => TagsNotifier(ref));
final foldersProvider =
    StateNotifierProvider<FoldersNotifier, List<NoteRow>>(
        (ref) => FoldersNotifier(ref));

// ---------- settings ----------

class AppSettings {
  final String theme; // light|dark|amoled
  final double fontScale;
  final int lineLength;
  final int previewLines;
  final String deviceName;
  const AppSettings({
    this.theme = 'system',
    this.fontScale = 1.0,
    this.lineLength = 80,
    this.previewLines = 2,
    this.deviceName = 'android',
  });

  AppSettings copyWith(
          {String? theme,
          double? fontScale,
          int? lineLength,
          int? previewLines,
          String? deviceName}) =>
      AppSettings(
          theme: theme ?? this.theme,
          fontScale: fontScale ?? this.fontScale,
          lineLength: lineLength ?? this.lineLength,
          previewLines: previewLines ?? this.previewLines,
          deviceName: deviceName ?? this.deviceName);
}

class SettingsNotifier extends StateNotifier<AppSettings> {
  SettingsNotifier() : super(const AppSettings()) {
    load();
  }

  Future<void> load() async {
    final sp = await SharedPreferences.getInstance();
    state = AppSettings(
      theme: sp.getString('theme') ?? 'system',
      fontScale: sp.getDouble('fontScale') ?? 1.0,
      lineLength: sp.getInt('lineLength') ?? 80,
      previewLines: sp.getInt('previewLines') ?? 2,
      // имя устройства попадает в tombstones (deletedBy) — на macOS писать
      // «android» значило бы врать в данных синка
      deviceName: sp.getString('deviceName') ??
          (Platform.isMacOS ? 'macos' : 'android'),
    );
  }

  Future<void> set(AppSettings s) async {
    state = s;
    final sp = await SharedPreferences.getInstance();
    await sp.setString('theme', s.theme);
    await sp.setDouble('fontScale', s.fontScale);
    await sp.setInt('lineLength', s.lineLength);
    await sp.setInt('previewLines', s.previewLines);
    await sp.setString('deviceName', s.deviceName);
  }
}

final settingsProvider =
    StateNotifierProvider<SettingsNotifier, AppSettings>(
        (ref) => SettingsNotifier());

// ---- ИИ-ассистент (v1.7.3) ----

final llmSettingsStoreProvider = Provider<LlmSettingsStore>((ref) {
  // flutter test: канал плагина secure storage недоступен — мем-стор
  // (тот же контракт, что у MkSession.mkOverrideForTest)
  if (Platform.environment.containsKey('FLUTTER_TEST')) {
    return LlmSettingsStore(memStore: {});
  }
  return LlmSettingsStore();
});

class LlmSettingsNotifier extends StateNotifier<LlmSettings> {
  final LlmSettingsStore _store;
  LlmSettingsNotifier(this._store) : super(const LlmSettings()) {
    load();
  }

  Future<void> load() async {
    final s = await _store.load();
    // таймер-сборщик Riverpod в тестах: не трогать state после dispose
    if (mounted) state = s;
  }

  Future<void> save(
          {required String baseUrl,
          required String model,
          required bool enabled}) async =>
      state = await _store.save(
          baseUrl: baseUrl.trim(), model: model.trim(), enabled: enabled);

  Future<void> setApiKey(String key) async {
    await _store.setApiKey(key);
    state = state.copyWith(hasKey: key.isNotEmpty);
  }

  Future<String?> apiKey() => _store.apiKey();
}

final llmSettingsProvider =
    StateNotifierProvider<LlmSettingsNotifier, LlmSettings>(
        (ref) => LlmSettingsNotifier(ref.watch(llmSettingsStoreProvider)));

/// null, пока ассистент не настроен — UI скрывает кнопки целиком.
final llmClientProvider = Provider<LlmClient?>((ref) {
  final s = ref.watch(llmSettingsProvider);
  return s.configured ? LlmClient() : null;
});
