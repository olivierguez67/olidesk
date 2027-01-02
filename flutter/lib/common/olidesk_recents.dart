import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/peer_model.dart';
import '../models/platform_model.dart';
import '../utils/http_service.dart' as http_svc;
import 'olidesk_ab_names.dart';
import 'widgets/olidesk_address_book.dart' show olideskAbApi;

// Recent connections shared by all admin devices, through olidesk-api's
// /api/recents. Only a peer's ID, name and connection time are ever sent:
// saved passwords and other per-peer settings stay in this device's own peer
// configs, which also still supply them for the peers it knows.
//
// Both local options below are shared by all windows, unlike Dart state: on
// desktop each connection runs in its own window and isolate.

/// The list as last fetched: {"url": ..., "recents": [...]}. Absent until this
/// device has added its own history to it; until then, and without an address
/// book token, Recent connections is the local list as before.
const _kCacheKey = 'olidesk-recents';

/// Connections the server hasn't been told about yet.
const _kPendingKey = 'olidesk-recents-pending';
const _kMaxPending = 500;

const kOlideskNotRemovedTip =
    'Could not remove it from the shared list. Check the connection and try again.';

class _Recent {
  final String id;
  final String name;
  final DateTime time;
  final String platform;

  /// The admin device that made the connection. Filled in by the server.
  final String device;

  _Recent(this.id, this.name, this.time,
      [this.platform = '', this.device = '']);

  _Recent.fromJson(Map<String, dynamic> j)
      : id = j['olidesk_id'] as String,
        name = j['name'] as String? ?? '',
        time = DateTime.parse(j['connected_at'] as String),
        platform = j['platform'] as String? ?? '',
        device = j['admin_device'] as String? ?? '';

  Map<String, dynamic> toJson() => {
        'olidesk_id': id,
        'name': name,
        'connected_at': time.toUtc().toIso8601String(),
      };
}

/// The ID a peer's config is stored under (see LoginConfigHandler::initialize
/// in src/client.rs): without the "/r" that asks for relay, or a server key.
String _storedId(String id) => id
    .replaceAll(' ', '')
    .split('?')
    .first
    .replaceFirst(RegExp(r'[/\\]r(?=@|$)'), '');

/// The address book's spelling of a platform as the one peers report.
String _peerPlatform(String platform) {
  final p = platform.toLowerCase();
  if (p.contains('mac') || p.contains('darwin')) return 'Mac OS';
  if (p.contains('win')) return 'Windows';
  if (p.contains('linux')) return 'Linux';
  if (p.contains('android')) return 'Android';
  return '';
}

/// The shared list in place of [local], most recent first. Peers this device
/// has connected to itself keep their [local] details. Local peers that
/// aren't shared were removed from the list on another device.
List<Peer> _merge(
    List<Peer> local, List<_Recent> shared, List<_Recent> pending) {
  final latest = <String, _Recent>{};
  for (final r in [...shared, ...pending]) {
    final other = latest[r.id];
    if (other == null || r.time.isAfter(other.time)) {
      latest[r.id] = _Recent(r.id, r.name, r.time,
          r.platform.isEmpty ? other?.platform ?? '' : r.platform, r.device);
    }
  }
  final localById = {for (final p in local) p.id: p};
  final recents = latest.values.toList()
    ..sort((a, b) => b.time.compareTo(a.time));
  return [
    for (final r in recents)
      localById[r.id] ??
          Peer.fromJson({
            'id': r.id,
            'hostname': r.name,
            'platform': _peerPlatform(r.platform),
          })
  ];
}

/// The cached list, or null if there is none for the current server.
List<_Recent>? _loadCache(String url) {
  try {
    final raw = bind.mainGetLocalOption(key: _kCacheKey);
    if (raw.isEmpty) return null;
    final cache = jsonDecode(raw) as Map<String, dynamic>;
    if (cache['url'] != url) return null;
    return _decode(cache['recents']);
  } catch (e) {
    debugPrint('Recent connections cache is unreadable: $e');
    return null;
  }
}

List<_Recent> _loadPending() {
  try {
    final raw = bind.mainGetLocalOption(key: _kPendingKey);
    return raw.isEmpty ? [] : _decode(jsonDecode(raw));
  } catch (e) {
    debugPrint('Pending recent connections are unreadable: $e');
    return [];
  }
}

List<_Recent> _decode(dynamic list) =>
    [for (final j in list as List) _Recent.fromJson(j as Map<String, dynamic>)];

Future<void> _storePending(List<_Recent> pending) => bind.mainSetLocalOption(
    key: _kPendingKey, value: pending.isEmpty ? '' : jsonEncode(pending));

final _lastConnection = <String, String>{};

/// "Home Office PC, 2027-01-02 14:05": which admin device last connected to
/// [id], and when. Null if it isn't in the shared list.
String? olideskLastConnection(String id) => _lastConnection[id];

/// Applied to the local recent peers whenever they are loaded.
List<Peer> applyOlideskRecents(List<Peer> local) {
  final api = olideskAbApi();
  final shared = api == null ? null : _loadCache(api.url);
  _lastConnection.clear();
  for (final r in shared ?? <_Recent>[]) {
    final time = r.time.toLocal().toString().substring(0, 16);
    _lastConnection[r.id] = r.device.isEmpty ? time : '${r.device}, $time';
  }
  return shared == null ? local : _merge(local, shared, _loadPending());
}

/// This device's own history, to start the shared list with.
Future<List<_Recent>> _localHistory() async {
  final now = DateTime.now();
  final list = jsonDecode(await bind.mainGetCommon(key: 'recent-peers'));
  return [
    for (final p in list as List)
      _Recent(p['id'] as String, olideskAbName(p['id']) ?? p['name'] as String,
          now.subtract(Duration(seconds: p['seconds_ago'] as int)))
  ];
}

/// Sends what the server doesn't have yet and fetches the shared list. Best
/// effort: after a failure the cached list stays, and so does what's pending.
Future<void> syncOlideskRecents() async {
  final api = olideskAbApi();
  if (api == null) return;
  try {
    final pending = _loadPending();
    final toSend = [
      if (_loadCache(api.url) == null) ...await _localHistory(),
      ...pending,
    ];
    final now = DateTime.now();
    final resp = await http_svc
        .post(Uri.parse('${api.url}/api/recents'),
            headers: {
              'Authorization': 'Bearer ${api.token}',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'connections': [
                for (final r in toSend)
                  {
                    'olidesk_id': r.id,
                    'name': r.name,
                    // Not a time of day: devices' clocks may disagree.
                    'seconds_ago': now.difference(r.time).inSeconds,
                  }
              ]
            }))
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) {
      debugPrint('syncOlideskRecents failed: HTTP ${resp.statusCode}');
      return;
    }
    if (pending.isNotEmpty) {
      // Connections may have been added meanwhile, so don't just clear it.
      final sent = {for (final r in pending) jsonEncode(r)};
      await _storePending(
          _loadPending().where((r) => !sent.contains(jsonEncode(r))).toList());
    }
    await _storeCache(api.url, jsonDecode(resp.body));
  } catch (e) {
    debugPrint('syncOlideskRecents failed: $e');
  }
}

Future<void> _storeCache(String url, dynamic recents) async {
  _decode(recents); // throws rather than store something unreadable
  final value = jsonEncode({'url': url, 'recents': recents});
  if (value == bind.mainGetLocalOption(key: _kCacheKey)) return;
  await bind.mainSetLocalOption(key: _kCacheKey, value: value);
  bind.mainLoadRecentPeers();
}

final _lastRecorded = <String, DateTime>{};

/// Called on every successful connection, of any kind.
Future<void> recordOlideskConnection(String peerId, String hostname) async {
  if (olideskAbApi() == null) return;
  final id = _storedId(peerId);
  final now = DateTime.now();
  // A port forward logs in again for every connection made through it.
  final last = _lastRecorded[id];
  if (last != null && now.difference(last).inSeconds < 60) return;
  _lastRecorded[id] = now;
  try {
    final alias = await bind.mainGetPeerOption(id: id, key: 'alias');
    final name = olideskAbName(id) ?? (alias.isNotEmpty ? alias : hostname);
    final pending = _loadPending()..add(_Recent(id, name, now));
    if (pending.length > _kMaxPending) {
      pending.removeRange(0, pending.length - _kMaxPending);
    }
    await _storePending(pending);
    bind.mainLoadRecentPeers();
  } catch (e) {
    debugPrint('recordOlideskConnection failed: $e');
  }
  await syncOlideskRecents();
}

/// Removes [ids] from the shared list. False if the server couldn't be told,
/// in which case they come back with the next sync.
Future<bool> removeOlideskRecents(List<String> ids) async {
  final api = olideskAbApi();
  if (api == null || _loadCache(api.url) == null) return true;
  try {
    await _storePending(
        _loadPending().where((r) => !ids.contains(r.id)).toList());
    final resp = await http_svc
        .post(Uri.parse('${api.url}/api/recents/remove'),
            headers: {
              'Authorization': 'Bearer ${api.token}',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'olidesk_ids': ids}))
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode == 200) {
      await _storeCache(api.url, jsonDecode(resp.body));
      return true;
    }
    debugPrint('removeOlideskRecents failed: HTTP ${resp.statusCode}');
  } catch (e) {
    debugPrint('removeOlideskRecents failed: $e');
  }
  return false;
}
