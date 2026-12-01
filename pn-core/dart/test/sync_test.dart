/// T4: SyncClient scenarios ported from pncore test_sync.py (fake Transport).
import 'dart:convert';
import 'dart:typed_data';

import 'package:pncore/pncore.dart';
import 'package:test/test.dart';

const email = 'sync@example.com';
const pw = 's3cret-ключ';
const item = '01SYNCITEM0000000000000A';
final meta = <String, dynamic>{
  'title': 'hi',
  'tags': <String>[],
  'pinned': false,
  'folderId': null,
  'markdown': true,
  'deleted': false,
  'trashedAt': null,
};

const pat = 'pn_QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ';

class Call {
  final String method;
  final String path;
  final Map<String, String> headers;
  final Map<String, dynamic>? body;
  final Map<String, String> query;
  Call(this.method, this.path, this.headers, this.body, this.query);
}

/// M0 wire shape mirror of FakeServer in test_sync.py.
class FakeServer {
  final Map<String, Map<String, dynamic>> items = {};
  int seq = 0;
  final List<Map<String, dynamic>> changes = [];
  final List<String> patSeen = [];
  final List<Call> log = [];

  Resp handle(Call c) {
    log.add(c);
    final p = c.path;
    if (p == '/api/auth/login') {
      final b = c.body!;
      if (b['email'] == email && b['password'] == pw) {
        return Resp(200, {'access': 'tok', 'refresh': 'r1'});
      }
      return Resp(401, {'error': 'bad'});
    }
    if (p == '/api/items' || p.startsWith('/api/items/') || p == '/api/sync/changes') {
      final auth = c.headers['Authorization'] ?? '';
      patSeen.add(auth);
      if (auth != 'Bearer $pat') return Resp(401, {'error': 'bad token'});
    }
    if (p == '/api/items') {
      final b = c.body!;
      final iid = b['id'] as String;
      if (items.containsKey(iid)) {
        return Resp(409, {'error': 'exists', 'server': items[iid]});
      }
      final it = {
        'id': iid,
        'kind': b['kind'],
        'openMeta': b['openMeta'] ?? {},
        'body': b['body'],
        'version': 1,
        'updatedAt': '2026-01-01T00:00:00.000Z',
      };
      items[iid] = it;
      seq += 1;
      changes.add({'op': 'create', 'seq': seq, 'item': it});
      return Resp(201, it);
    }
    if (p.startsWith('/api/items/')) {
      final iid = p.split('/')[3];
      if (c.method == 'PUT') {
        final cur = items[iid];
        if (cur == null) return Resp(404, {'error': 'not found'});
        final ifMatch = c.headers['If-Match'];
        if (ifMatch != null && int.parse(ifMatch) != cur['version']) {
          return Resp(409, {'error': 'conflict', 'server': cur});
        }
        final b = c.body!;
        final it = {
          ...cur,
          'body': b['body'],
          'openMeta': b['openMeta'] ?? cur['openMeta'],
          'version': (cur['version'] as int) + 1,
          'updatedAt': '2026-01-05T00:00:00.000Z',
        };
        items[iid] = it;
        seq += 1;
        changes.add({'op': 'update', 'seq': seq, 'item': it});
        return Resp(200, it);
      }
    }
    if (p == '/api/sync/changes') {
      final cursor = int.parse(c.query['cursor'] ?? '0');
      final out = changes.where((ch) => (ch['seq'] as int) > cursor).take(200).toList();
      final nxt = out.isNotEmpty ? out.last['seq'] : cursor;
      return Resp(200, {'changes': out, 'nextCursor': nxt});
    }
    throw StateError('unhandled ${c.method} $p');
  }
}

class FakeTransport implements Transport {
  final FakeServer srv;
  FakeTransport(this.srv);
  @override
  Future<Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    return srv.handle(Call(method, path, headers ?? {}, jsonBody, query ?? {}));
  }
}

/// Transport поверх произвольного sync-хука (может бросить TransportError).
class _HookTransport implements Transport {
  final Resp Function(Call c) hook;
  _HookTransport(this.hook);
  @override
  Future<Resp> request(String method, String path,
      {Map<String, String>? headers,
      Map<String, dynamic>? jsonBody,
      Map<String, String>? query}) async {
    return hook(Call(method, path, headers ?? {}, jsonBody, query ?? {}));
  }
}

SyncClient makeClient(FakeServer srv, {String? patOverride}) {
  final c = SyncClient('http://test', email,
      password: null, pat: patOverride ?? pat, transport: FakeTransport(srv));
  // MK without Argon2: derive deterministically (crypto tests cover parity).
  c.setMk(Uint8List.fromList(List.generate(32, (i) => (i * 31 + 7) & 0xFF)));
  return c;
}

/// Force the dec-cache like py tests do.
void setDec(SyncClient c, String id, String text, Map m, String u) {
  c.debugSetDec(id, text, m, u);
}

void main() {
  late FakeServer srv;
  setUp(() => srv = FakeServer());

  test('PAT header sent, login is no-op', () async {
    final c = makeClient(srv);
    await c.login();
    expect(c.accessToken, isNull);
    c.newNote(item, 'hi', meta);
    final rep = await c.push();
    expect(rep['pushed'], [item]);
    expect(srv.patSeen.every((h) => h == 'Bearer $pat'), isTrue);
    expect(srv.patSeen, isNotEmpty);
  });

  test('login without password or pat raises', () async {
    final c = SyncClient('http://test', email, transport: FakeTransport(srv));
    expect(() => c.login(), throwsA(isA<StateError>()));
  });

  test('login ok (JWT mode)', () async {
    final c = SyncClient('http://test', email,
        password: pw, pat: null, transport: FakeTransport(srv));
    c.setMk(Uint8List(32));
    await c.login();
    expect(c.accessToken, 'tok');
  });

  test('409 loop exhausts: item stays dirty + conflicted, batch continues',
      () async {
    // FLUTTER_M2_DESIGN §4 (409-петля): merge+re-PUT максимум 2 итерации;
    // второй 409 — item остаётся dirty и попадает в conflicted, цикл идёт
    // дальше и следующий item пушится штатно (ничего не бросается).
    const conflictId = '01CONFLICT0000000000000A';
    const laterId = '01LATERITEM000000000000B';

    // сервер при КАЖДОМ PUT на конфликтный item bumped-ит версию -> If-Match
    // вечно не совпадает -> merge+re-PUT упирается в 409 на обеих итерациях.
    final other = makeClient(srv);
    srv.items[conflictId] = {
      'id': conflictId,
      'kind': 'note',
      'openMeta': <String, dynamic>{},
      'body': sealNote(conflictId, other.mk, 'server text', meta),
      'version': 5,
      'updatedAt': '2026-01-01T00:00:00.000Z',
    };
    final srv0 = srv;
    final bumping = _HookTransport((c) {
      if (c.method == 'PUT' && c.path == '/api/items/$conflictId') {
        final cur = {...srv0.items[conflictId]!,
          'version': (srv0.items[conflictId]!['version'] as int) + 1};
        srv0.items[conflictId] = cur;
        return Resp(409, {'error': 'conflict', 'server': cur});
      }
      return srv0.handle(c);
    });
    final c = SyncClient('http://test', email, pat: pat, transport: bumping);
    c.setMk(Uint8List.fromList(List.generate(32, (i) => (i * 31 + 7) & 0xFF)));
    c.newNote(conflictId, 'local edit', meta);
    c.newNote(laterId, 'later item', meta);

    final rep = await c.push(); // не бросает
    expect(rep['conflicted'], contains(conflictId));
    expect(rep['pushed'], isNot(contains(conflictId)));
    expect(rep['merged'], isNot(contains(conflictId)));
    expect(c.items[conflictId]!.dirty, isTrue); // остался dirty
    expect(rep['network_error'], false);
    // ЛАЙТЕР в том же батче протолкнулся (цикл продолжился)
    expect(rep['pushed'], [laterId]);
    expect(c.items[laterId]!.dirty, isFalse);
  });

  test('transport error mid-batch: partial acks + network_error, no throw',
      () async {
    // Транспортный сбой (не HTTP-статус) в середине батча: push НЕ бросает,
    // возвращает накопленные ack'и и network_error=true; последующие items
    // не пушатся.
    const firstId = '01FIRSTOKK000000000000A1';
    const secondId = '01SECONDXX000000000000B2';
    const thirdId = '01THIRDDON000000000000C3';
    var boom = false;
    final flaky = _HookTransport((cl) {
      // у нового item первая попытка — POST /api/items (id в теле, не в URL)
      if (cl.body != null && cl.body!['id'] == secondId && !boom) {
        boom = true;
        throw TransportError('connection refused');
      }
      return srv.handle(cl);
    });
    final c = SyncClient('http://test', email, pat: pat, transport: flaky);
    c.setMk(Uint8List.fromList(List.generate(32, (i) => (i * 31 + 7) & 0xFF)));
    c.newNote(firstId, 'first', meta);
    c.newNote(secondId, 'second', meta);
    c.newNote(thirdId, 'third', meta);

    final rep = await c.push(); // не бросает
    expect(rep['pushed'], [firstId]); // частичные ack'и живы
    expect(rep['network_error'], true);
    expect(c.items[firstId]!.dirty, isFalse); // ack'нутый не стал dirty
    expect(c.items[secondId]!.dirty, isTrue);
    expect(c.items[thirdId]!.dirty, isTrue); // до него дело не дошло
  });

  test('HTTP status error (non-409) still raises — network_error is not it',
      () async {
    // Регресс семантики: HTTP-статус (не 409, не транспорт) — как раньше,
    // летит вверх (network_error не про него).
    final c = makeClient(srv);
    c.newNote(item, 'x', meta);
    c.items[item]!.syncedVersion = 7; // PUT по несуществующему id -> 404
    expect(() => c.push(), throwsA(isA<HttpError>()));
  });

  test('push/pull roundtrip', () async {
    final c1 = makeClient(srv);
    c1.newNote(item, 'hello world', meta);
    final rep = await c1.push();
    expect(rep['pushed'], [item]);
    expect(c1.items[item]!.dirty, isFalse);

    final c2 = makeClient(srv);
    final rep2 = await c2.pull();
    expect(rep2['applied'], contains(item));
    final (text, m) = c2.getNote(item);
    expect(text, 'hello world');
    expect(m['tags'], []);
  });

  test('pull is idempotent, cursor stable', () async {
    final c1 = makeClient(srv);
    c1.newNote(item, 'x', meta);
    await c1.push();
    final c2 = makeClient(srv);
    await c2.pull();
    final cur = c2.cursor;
    final rep = await c2.pull();
    expect(rep['applied'], isEmpty);
    expect(c2.cursor, cur);
  });

  test('409 conflict -> clean 3-way merge, re-PUT', () async {
    final cA = makeClient(srv);
    cA.newNote(item, 'the quick fox', meta);
    await cA.push();

    final cB = makeClient(srv);
    await cB.pull();
    setDec(cB, item, 'the quick fox', meta, '2026-01-02T00:00:00.000Z');
    cB.setNote(item, 'the quick fox lazy', meta);

    setDec(cA, item, 'the quick fox', meta, '2026-01-02T00:00:00.000Z');
    cA.setNote(item, 'a quick fox', meta);
    await cA.push();

    final rep = await cB.push();
    expect([...rep['merged']!, ...rep['pushed']!], contains(item));
    final (text, _) = cB.getNote(item);
    expect(text.contains('lazy'), isTrue);
    expect(text.startsWith('a quick fox'), isTrue, reason: text);
    final srvText = unsealNote(item, cA.mk, srv.items[item]!['body'] as String).text;
    expect(srvText, text);
  });

  test('insert then server-side exists -> POST 409 exists -> PUT If-Match:0', () async {
    // Pre-seed server with the same id (ghost state on client).
    srv.items[item] = {
      'id': item,
      'kind': 'note',
      'openMeta': {},
      'body': 'eyJub3RlYW52ZWxvcGUic3RhcnRlZCJ9', // opaque; will be 409-exists body
      'version': 1,
      'updatedAt': '2026-01-01T00:00:00.000Z',
    };
    final c = makeClient(srv);
    c.newNote(item, 'brand new', meta);
    // push must NOT throw: POST -> 409 exists -> PUT If-Match 0 -> 409 conflict
    // -> merge path with a server we cannot unseal is impossible; instead the
    // fake returns 409 conflict with an *unsealable* body -> to keep the test
    // about routing, replace body with a real sealed one:
    final other = makeClient(srv);
    final realBody = sealNote(item, other.mk, 'server text', meta);
    srv.items[item]!['body'] = realBody;
    final rep = await c.push();
    expect([...rep['merged']!, ...rep['conflicted']!, ...rep['pushed']!],
        contains(item));
    // PUT with If-Match: 0 must have been attempted
    expect(srv.log.any((l) => l.method == 'PUT' && l.headers['If-Match'] == '0'),
        isTrue);
  });

  test('pull: dirty local item untouched by non-dirty path; stays dirty', () async {
    final cA = makeClient(srv);
    cA.newNote(item, 'base text', meta);
    await cA.push();

    final cB = makeClient(srv);
    await cB.pull();
    // cB edits locally (dirty), does NOT push — edit at the START (disjoint
    // from A's append at the end; same-position inserts DO conflict by design)
    setDec(cB, item, 'base text', meta, '2026-01-02T00:00:00.000Z');
    cB.setNote(item, 'EDITED: base text', meta);

    // A changes the note on the server
    setDec(cA, item, 'base text', meta, '2026-01-02T00:00:00.000Z');
    cA.setNote(item, 'base text server-side', meta);
    await cA.push();

    // B pulls: dirty + remote change -> merge path, stays dirty
    final rep = await cB.pull();
    expect([...rep['merged']!, ...rep['conflicted']!], contains(item));
    expect(cB.items[item]!.dirty, isTrue);
    final (text, _) = cB.getNote(item);
    // disjoint edits merge without markers
    expect(text.contains('EDITED'), isTrue, reason: text);
    expect(text.contains('server-side'), isTrue, reason: text);
    expect(text.contains('<<<<<<<'), isFalse, reason: text);
  });

  test('sync() = push + pull + push2; converges two clients', () async {
    final cA = makeClient(srv);
    cA.newNote(item, 'the quick fox', meta);
    await cA.push();

    // B pulls (ghost established), then edits offline; meanwhile A appends
    // elsewhere and pushes first.
    final cB = makeClient(srv);
    await cB.pull();
    setDec(cB, item, 'the quick fox', meta, '2026-01-02T00:00:00.000Z');
    cB.setNote(item, 'the sleepy fox', meta);

    setDec(cA, item, 'the quick fox', meta, '2026-01-02T00:00:00.000Z');
    cA.setNote(item, 'the quick fox jumps', meta);
    await cA.push();

    final res = await cB.sync();
    expect(res['cursor'], isNotNull);
    expect(cB.items[item]!.dirty, isFalse);
    final (text, _) = cB.getNote(item);
    expect(text.contains('sleepy'), isTrue, reason: text);
    expect(text.contains('jumps'), isTrue, reason: text);
  });

  test('pull applies op=delete tombstone (B5-contract)', () async {
    final cA = makeClient(srv);
    cA.newNote(item, 'doomed', meta);
    await cA.push();

    // server hard-deletes the item and emits a tombstone change
    srv.items.remove(item);
    srv.seq += 1;
    srv.changes.add({
      'op': 'delete',
      'seq': srv.seq,
      'item': {'id': item},
    });

    final cB = makeClient(srv);
    final rep = await cB.pull();
    // cB saw create (applied) then tombstone (final state: gone)
    expect(rep['applied'], contains(item));
    expect(cB.items.containsKey(item), isFalse);
    expect(cB.ghosts.containsKey(item), isFalse);
    expect(cB.cursor, srv.seq);
  });

  test('cursor advances only after page applied; onPageCommitted fires', () async {
    final c = makeClient(srv);
    final seen = <int>[];
    c.onPageCommitted = seen.add;
    // seed one change
    c.newNote(item, 'x', meta);
    await c.push();
    final c2 = makeClient(srv);
    c2.onPageCommitted = seen.add;
    await c2.pull();
    expect(seen, isNotEmpty);
    expect(seen.last, c2.cursor);
    // ghost persister fired during pull
    final persisted = <String>[];
    final c3 = makeClient(srv);
    c3.ghostPersister = (id, g, u) => persisted.add(id);
    await c3.pull();
    expect(persisted, contains(item));
  });

  test('Rev1.1 mergeOpenMeta fullRemote: server-deleted key drops if untouched', () {
    // base has k; local untouched (== base); full server snapshot lacks k
    // -> server deletion wins (symmetric deletion).
    final r = mergeOpenMeta({'k': 1, 'a': 2}, {'k': 1, 'a': 2}, {'a': 2},
        '2026-01-01T00:00:00.000Z', '2026-01-02T00:00:00.000Z',
        fullRemote: true);
    expect(r.containsKey('k'), isFalse);
    expect(r['a'], 2);
    // local modified k on top of server deletion -> local wins
    final r2 = mergeOpenMeta({'k': 1}, {'k': 9}, {}, '2026-01-01T00:00:00.000Z',
        '2026-01-02T00:00:00.000Z',
        fullRemote: true);
    expect(r2['k'], 9);
    // locally-added key absent in remote stays
    final r3 = mergeOpenMeta({}, {'n': 'x'}, {}, '', '', fullRemote: true);
    expect(r3['n'], 'x');
    // key in base, absent both sides -> dropped
    final r4 = mergeOpenMeta({'z': 1}, {}, {}, '', '', fullRemote: true);
    expect(r4.containsKey('z'), isFalse);
    // non-fullRemote: absent in server = no-change, local lives
    final r5 = mergeOpenMeta({'k': 1}, {'k': 1}, {}, '', '', fullRemote: false);
    expect(r5['k'], 1);
  });

  test('v1.7.9 tombstone of dirty item -> local edit survives as re-create',
      () async {
    final cA = makeClient(srv);
    cA.newNote(item, 'doomed', meta);
    await cA.push();

    final cB = makeClient(srv);
    await cB.pull();
    // local unacked edit
    setDec(cB, item, 'doomed edited', meta, '2026-01-05T00:00:00.000Z');
    cB.setNote(item, 'doomed edited', meta);

    srv.items.remove(item);
    srv.seq += 1;
    srv.changes.add({
      'op': 'delete',
      'seq': srv.seq,
      'item': {'id': item, 'updatedAt': '2026-01-06T00:00:00.000Z'},
    });

    final cleared = <String, bool>{};
    cB.ghostPersister = (id, g, u) => cleared[id] = g == null;
    final rep = await cB.pull();
    expect(rep['conflicted'], contains(item));
    // v1.7.9 (C4): локальная не-аканутая правка НЕ уничтожается tombstone —
    // item остаётся dirty со syncedVersion=0 (push создаст его заново)
    expect(cB.items.containsKey(item), isTrue);
    expect(cB.items[item]!.dirty, isTrue);
    expect(cB.items[item]!.syncedVersion, 0);
    expect(cleared.containsKey(item), isFalse); // null-signal НЕ шлётся
    // курсор всё же двинут за tombstone
    expect(cB.cursor, srv.seq);
  });

  test('export_json shape', () async {
    final c = makeClient(srv);
    c.newNote(item, 'note one', meta);
    await c.push();
    final data = (jsonDecode(c.exportJson()) as List);
    final first = data[0] as Map;
    expect(first['id'], item);
    expect(first['dirty'], false);
    expect(first['text'], 'note one');
  });

  test('ulid shape', () {
    final u = ulid();
    expect(u.length, 26);
    expect(u, u.toUpperCase());
    expect(
        u.split('').every((ch) => '0123456789ABCDEFGHJKMNPQRSTVWXYZ'.contains(ch)),
        isTrue);
    // fixed timestamp roundtrips into the first 10 chars
    final fixed = ulid(tsMs: 0);
    expect(fixed.substring(0, 10), '0000000000');
  });

  test('nowIso format', () {
    final s = nowIso();
    expect(RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$').hasMatch(s),
        isTrue,
        reason: s);
  });
}
