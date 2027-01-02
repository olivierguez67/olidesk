import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../models/platform_model.dart';
import '../olidesk_ab_names.dart';
import '../../utils/http_service.dart' as http_svc;
import 'olidesk_admin_devices.dart' show showOlideskAdminDevicesDialog;
import 'olidesk_enrollment_codes.dart' show showOlideskEnrollmentCodesDialog;
import 'olidesk_session_log_dialog.dart' show showOlideskSessionLogDialog;
import 'peer_card.dart' show getOnline;
import 'peers_view.dart' show peerSearchText;

// ---------------------------------------------------------------------------
// Config keys
// ---------------------------------------------------------------------------

const _kApiUrlKey = 'olidesk-ab-api-url';
const _kTokenKey = 'olidesk-ab-token';
const _kDefaultApiUrl = 'https://olidesk.olisys.co.il';

// The API used to be reached over plaintext at its host:port before it moved
// behind nginx. Installs from that era saved the old URL into their local
// options, where it takes precedence over `_kDefaultApiUrl` forever, so rewrite
// it once on startup. Anything else the user typed is left alone.
const _kLegacyApiUrls = [
  'http://172.104.159.65:8443',
  'https://172.104.159.65:8443',
];

// Same rendezvous-server online query the recent connections view uses. The
// handler name only has to be distinct from the `Peers` ones, so that both this
// view and a peers view can listen for the same callback at once.
const _kCbQueryOnlines = 'callback_query_onlines';
const _kOnlineHandlerName = 'olidesk-address-book';

String _effectiveApiUrl() {
  final stored = bind.mainGetLocalOption(key: _kApiUrlKey);
  return stored.isEmpty || _kLegacyApiUrls.contains(stored)
      ? _kDefaultApiUrl
      : stored;
}

/// The olidesk-api server and this device's token, or null without a token.
({String url, String token})? olideskAbApi() {
  final token = bind.mainGetLocalOption(key: _kTokenKey);
  return token.isEmpty ? null : (url: _effectiveApiUrl(), token: token);
}

/// Fetches the full client list just for its names (see olidesk_ab_names.dart),
/// so Recent connections etc. show address-book names without the address
/// book tab having been opened. Best effort: a failure keeps the cached names.
Future<void> refreshOlideskAbNames() async {
  final token = bind.mainGetLocalOption(key: _kTokenKey);
  if (token.isEmpty) return;
  try {
    final resp = await http_svc
        .get(Uri.parse('${_effectiveApiUrl()}/api/clients'), headers: {
      'Authorization': 'Bearer $token'
    }).timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) return;
    final data = jsonDecode(resp.body) as List;
    setOlideskAbNames({
      for (final c in data.cast<Map<String, dynamic>>())
        (c['olidesk_id'] as String? ?? ''): (c['name'] as String? ?? ''),
    }, complete: true);
  } catch (e) {
    debugPrint('refreshOlideskAbNames failed: $e');
  }
}

/// Passes on the MAC a machine reported when we connected to it (see
/// src/primary_mac.rs), for its address book entry. [platformAdditions] is
/// the raw JSON from its peer info; versions that don't report a MAC just
/// lack the keys. The server decides whether the entry changes -- see
/// report_client_mac in olidesk-api/app.py. Best effort.
Future<void> reportOlideskMac(String peerId, dynamic platformAdditions) async {
  final token = bind.mainGetLocalOption(key: _kTokenKey);
  if (token.isEmpty ||
      platformAdditions is! String ||
      platformAdditions.isEmpty) {
    return;
  }
  try {
    final additions = jsonDecode(platformAdditions) as Map<String, dynamic>;
    final mac = additions['mac_address'];
    if (mac is! String || mac.isEmpty) return;
    final resp = await http_svc
        .post(Uri.parse('${_effectiveApiUrl()}/api/clients/report-mac'),
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              // "<id>/r" is an ID to be reached via relay.
              'olidesk_id': peerId.replaceFirst(RegExp(r'[/\\]r$'), ''),
              'mac_address': mac,
              'mac_is_wifi': additions['mac_is_wifi'] == true,
            }))
        .timeout(const Duration(seconds: 10));
    if (resp.statusCode != 200) {
      debugPrint('reportOlideskMac failed: HTTP ${resp.statusCode}');
    }
  } catch (e) {
    debugPrint('reportOlideskMac failed: $e');
  }
}

/// [input] as "AA:BB:CC:DD:EE:FF", or null if it isn't a MAC address. Same
/// rules as _normalize_mac in olidesk-api/app.py.
String? _normalizeMac(String input) {
  final digits = input.replaceAll(RegExp(r'[\s:.\-]'), '').toUpperCase();
  if (!RegExp(r'^[0-9A-F]{12}$').hasMatch(digits) ||
      digits == '0' * 12 ||
      int.parse(digits.substring(0, 2), radix: 16).isOdd) {
    return null;
  }
  return [for (var i = 0; i < 12; i += 2) digits.substring(i, i + 2)].join(':');
}

const _kWifiMacTip = 'Wi-Fi adapter: Wake-on-LAN is unlikely to work';

// ---------------------------------------------------------------------------
// Data models
// ---------------------------------------------------------------------------

class _AbGroup {
  final int id;
  final String name;
  final int? parentId;
  final List<_AbGroup> children;

  _AbGroup({
    required this.id,
    required this.name,
    this.parentId,
    List<_AbGroup>? children,
  }) : children = children ?? [];

  static _AbGroup fromJson(Map<String, dynamic> j) => _AbGroup(
        id: j['id'] as int,
        name: j['name'] as String? ?? '',
        parentId: j['parent_id'] as int?,
        children: (j['children'] as List? ?? [])
            .map((c) => _AbGroup.fromJson(c as Map<String, dynamic>))
            .toList(),
      );
}

class _AbClient {
  final int id;
  final String olideskId;
  final String name;
  final int? groupId;
  final String? groupName;
  final String? hostname;
  final String? platform;
  final String? notes;
  final String? lastSeen;
  final String macAddress;
  final bool macIsWifi;

  _AbClient.fromJson(Map<String, dynamic> j)
      : id = j['id'] as int,
        olideskId = j['olidesk_id'] as String? ?? '',
        name = j['name'] as String? ?? '',
        groupId = j['group_id'] as int?,
        groupName = j['group_name'] as String?,
        hostname = j['hostname'] as String?,
        platform = j['platform'] as String?,
        notes = j['notes'] as String?,
        lastSeen = j['last_seen'] as String?,
        macAddress = j['mac_address'] as String? ?? '',
        macIsWifi = j['mac_is_wifi'] == 1;
}

// ---------------------------------------------------------------------------
// Tree helpers
// ---------------------------------------------------------------------------

class _FlatGroup {
  final _AbGroup group;
  final int depth;
  _FlatGroup(this.group, this.depth);
}

/// All groups, depth-first, regardless of expansion state (for dropdowns).
List<_FlatGroup> _flattenAll(List<_AbGroup> roots, [int depth = 0]) {
  final out = <_FlatGroup>[];
  for (final g in roots) {
    out.add(_FlatGroup(g, depth));
    out.addAll(_flattenAll(g.children, depth + 1));
  }
  return out;
}

/// Only groups whose ancestors are all expanded (for the tree view).
List<_FlatGroup> _flattenVisible(
    List<_AbGroup> roots, Set<int> expanded, [int depth = 0]) {
  final out = <_FlatGroup>[];
  for (final g in roots) {
    out.add(_FlatGroup(g, depth));
    if (expanded.contains(g.id) && g.children.isNotEmpty) {
      out.addAll(_flattenVisible(g.children, expanded, depth + 1));
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Widget
// ---------------------------------------------------------------------------

class OlideskAddressBook extends StatefulWidget {
  const OlideskAddressBook({Key? key}) : super(key: key);

  @override
  State<OlideskAddressBook> createState() => _OlideskAddressBookState();
}

class _OlideskAddressBookState extends State<OlideskAddressBook> {
  final _groups = <_AbGroup>[].obs;
  final _clients = <_AbClient>[].obs;
  final _selectedGroupId = Rx<int?>(null);
  final _loading = false.obs;
  final _error = ''.obs;
  // Set when the stored token 401s on the address book itself but still
  // works against /api/admin/devices -- i.e. it's the old shared token,
  // now break-glass-only. See _load and _migrateThisDevice.
  final _needsMigration = false.obs;

  // Expansion state for the tree view (not reactive — toggled via _treeVer).
  final Set<int> _expanded = {};
  // Bump to force Obx tree rebuild after expanding/collapsing.
  final _treeVer = 0.obs;

  // Captured pointer position for context menu.
  RelativeRect _menuPos = RelativeRect.fromLTRB(0, 0, 0, 0);

  // Online state by Olidesk id, fed by the `_kCbQueryOnlines` callback. An id
  // missing from the map has not been answered for yet and reads as offline.
  final _online = <String, bool>{}.obs;
  Timer? _onlineTimer;

  // ---------------------------------------------------------------------------
  // Config accessors
  // ---------------------------------------------------------------------------

  String get _apiUrl {
    final v = bind.mainGetLocalOption(key: _kApiUrlKey);
    return v.isNotEmpty ? v : _kDefaultApiUrl;
  }

  String get _token => bind.mainGetLocalOption(key: _kTokenKey);

  bool get _isConfigured => _token.isNotEmpty;

  Map<String, String> get _headers => {
        'Authorization': 'Bearer $_token',
        'Content-Type': 'application/json',
      };

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    _onlineTimer?.cancel();
    platformFFI.unregisterEventHandler(_kCbQueryOnlines, _kOnlineHandlerName);
    super.dispose();
  }

  // Migrate before the first load, so it is the new URL that gets fetched.
  Future<void> _init() async {
    await _migrateLegacyApiUrl();
    // Listen before loading, so the first list's replies are not missed.
    await _startCheckOnlines();
    if (_isConfigured) _load();
  }

  // ---------------------------------------------------------------------------
  // Online status
  // ---------------------------------------------------------------------------

  Future<void> _startCheckOnlines() async {
    platformFFI.registerEventHandler(
      _kCbQueryOnlines,
      _kOnlineHandlerName,
      (evt) async => _updateOnlineState(evt),
      replace: true,
    );
    // Match the recent connections view: back off on the public server, poll
    // freely against a self-hosted one.
    final interval = (await bind.mainIsUsingPublicServer())
        ? const Duration(seconds: 20)
        : const Duration(seconds: 6);
    _queryOnlines();
    _onlineTimer?.cancel();
    _onlineTimer = Timer.periodic(interval, (_) => _queryOnlines());
  }

  void _queryOnlines() {
    final ids = _clients
        .map((c) => _normalizeId(c.olideskId))
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList();
    if (ids.isEmpty) return;
    bind.queryOnlines(ids: ids);
  }

  void _updateOnlineState(Map<String, dynamic> evt) {
    final next = <String, bool>{};
    for (final id in (evt['onlines'] as String? ?? '').split(',')) {
      if (id.isNotEmpty) next[id] = true;
    }
    for (final id in (evt['offlines'] as String? ?? '').split(',')) {
      if (id.isNotEmpty) next[id] = false;
    }
    if (next.isNotEmpty) _online.addAll(next);
  }

  // Ids arrive from the API however they were stored; the query and its reply
  // both use the bare digits.
  String _normalizeId(String id) => id.replaceAll(RegExp(r'\s+'), '');

  Future<void> _migrateLegacyApiUrl() async {
    final saved = bind.mainGetLocalOption(key: _kApiUrlKey);
    if (saved.isEmpty) return;
    final normalized = saved.trim().replaceAll(RegExp(r'/+$'), '');
    if (_kLegacyApiUrls.contains(normalized)) {
      await bind.mainSetLocalOption(key: _kApiUrlKey, value: _kDefaultApiUrl);
    }
  }

  // ---------------------------------------------------------------------------
  // API
  // ---------------------------------------------------------------------------

  Future<void> _load() async {
    _loading.value = true;
    _error.value = '';
    _needsMigration.value = false;
    try {
      await Future.wait([_fetchGroups(), _fetchClients()]);
    } catch (e) {
      if (e.toString().contains('Unauthorized') && await _probeMigration()) {
        _needsMigration.value = true;
      } else {
        _error.value = _friendlyError(e);
      }
    } finally {
      _loading.value = false;
    }
  }

  // True if the stored token doesn't work for the address book but does
  // work for /api/admin/devices -- the signature of the old shared token,
  // still valid as break-glass, no longer valid here.
  Future<bool> _probeMigration() async {
    if (_token.isEmpty) return false;
    try {
      final resp = await http_svc
          .get(Uri.parse('$_apiUrl/api/admin/devices'), headers: _headers)
          .timeout(const Duration(seconds: 8));
      return resp.statusCode >= 200 && resp.statusCode < 300;
    } catch (_) {
      return false;
    }
  }

  Future<void> _migrateThisDevice(BuildContext context) async {
    final nameCtrl = TextEditingController(text: _hostname());
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Register This Device'),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Device name',
            border: OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(ctx),
            child: Text(translate('Cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, nameCtrl.text.trim()),
            child: const Text('Register'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;

    try {
      final myId = await bind.mainGetMyId();
      // The old token authenticates this call as break-glass -- that's
      // exactly the case require_admin_devices_auth exists for.
      final resp = await http_svc
          .post(
            Uri.parse('$_apiUrl/api/admin/devices'),
            headers: _headers,
            body: jsonEncode({
              'name': name,
              if (myId.isNotEmpty) 'olidesk_id': myId,
            }),
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode >= 400) {
        String message = 'Request failed (${resp.statusCode})';
        try {
          final body = jsonDecode(resp.body);
          if (body is Map && body['error'] != null) message = body['error'].toString();
        } catch (_) {}
        throw Exception(message);
      }
      final created = jsonDecode(resp.body) as Map<String, dynamic>;
      final newToken = created['token'] as String? ?? '';
      if (newToken.isEmpty) throw Exception('Server did not return a token');
      // Overwrites the old shared token, which is never used again by this
      // device -- it stays valid server-side as break-glass regardless.
      await bind.mainSetLocalOption(key: _kTokenKey, value: newToken);
      _needsMigration.value = false;
      _load();
    } catch (e) {
      _error.value = _friendlyError(e);
      _needsMigration.value = false;
    }
  }

  String _hostname() {
    try {
      return Platform.localHostname;
    } catch (_) {
      return '';
    }
  }

  Future<void> _fetchGroups() async {
    try {
      final resp = await http_svc
          .get(Uri.parse('$_apiUrl/api/groups'), headers: _headers)
          .timeout(const Duration(seconds: 10),
              onTimeout: () =>
                  throw TimeoutException('Request timed out after 10 s'));
      _handleStatus(resp.statusCode);
      final data = jsonDecode(resp.body) as List;
      _groups.value =
          data.map((g) => _AbGroup.fromJson(g as Map<String, dynamic>)).toList();
      // Auto-expand top-level groups on first load.
      if (_expanded.isEmpty) {
        for (final g in _groups) {
          _expanded.add(g.id);
        }
      }
      _treeVer.value++;
    } catch (e) {
      _error.value = _friendlyError(e);
      rethrow;
    }
  }

  Future<void> _fetchClients({int? groupId}) async {
    try {
      final url = groupId != null
          ? '$_apiUrl/api/clients?group_id=$groupId'
          : '$_apiUrl/api/clients';
      final resp = await http_svc
          .get(Uri.parse(url), headers: _headers)
          .timeout(const Duration(seconds: 10),
              onTimeout: () =>
                  throw TimeoutException('Request timed out after 10 s'));
      _handleStatus(resp.statusCode);
      final data = jsonDecode(resp.body) as List;
      _clients.value = data
          .map((c) => _AbClient.fromJson(c as Map<String, dynamic>))
          .toList();
      setOlideskAbNames({for (final c in _clients) c.olideskId: c.name},
          complete: groupId == null);
      // Ask about the ids we just learned about rather than waiting for the
      // next tick, so a freshly loaded list is not briefly all-offline.
      _queryOnlines();
    } catch (e) {
      _error.value = _friendlyError(e);
      rethrow;
    }
  }

  Future<void> _apiDeleteClient(int id) async {
    await http_svc.delete(Uri.parse('$_apiUrl/api/clients/$id'),
        headers: _headers);
    await _fetchClients(groupId: _selectedGroupId.value);
  }

  Future<void> _apiDeleteGroup(int id) async {
    await http_svc
        .delete(Uri.parse('$_apiUrl/api/groups/$id'), headers: _headers)
        .timeout(const Duration(seconds: 10),
            onTimeout: () =>
                throw TimeoutException('Request timed out after 10 s'));
    if (_selectedGroupId.value == id) _selectedGroupId.value = null;
    await _fetchGroups();
    await _fetchClients(groupId: _selectedGroupId.value);
  }

  Future<void> _apiUpdateClient(int id, Map<String, dynamic> body) async {
    final resp = await http_svc
        .put(Uri.parse('$_apiUrl/api/clients/$id'),
            headers: _headers, body: jsonEncode(body))
        .timeout(const Duration(seconds: 10),
            onTimeout: () =>
                throw TimeoutException('Request timed out after 10 s'));
    _handleStatus(resp.statusCode);
  }

  Future<void> _apiUpdateGroup(int id, String name, int? parentId) async {
    final resp = await http_svc
        .put(Uri.parse('$_apiUrl/api/groups/$id'),
            headers: _headers,
            body: jsonEncode({'name': name, 'parent_id': parentId}))
        .timeout(const Duration(seconds: 10),
            onTimeout: () =>
                throw TimeoutException('Request timed out after 10 s'));
    _handleStatus(resp.statusCode);
    await _fetchGroups();
  }

  // A group cannot be reparented onto itself or one of its own descendants,
  // which would detach the subtree from the tree entirely.
  Set<int> _subtreeIds(_AbGroup g) {
    final ids = <int>{g.id};
    for (final c in g.children) {
      ids.addAll(_subtreeIds(c));
    }
    return ids;
  }

  Future<void> _apiMoveClient(int id, int? groupId) async {
    await http_svc.post(
      Uri.parse('$_apiUrl/api/clients/$id/move'),
      headers: _headers,
      body: jsonEncode({'group_id': groupId}),
    );
    await _fetchClients(groupId: _selectedGroupId.value);
  }

  // Returns whether the server's Telegram alert for the reset went out.
  Future<bool> _apiResetClient2fa(int id) async {
    final resp = await http_svc
        .post(Uri.parse('$_apiUrl/api/clients/$id/reset-2fa'),
            headers: _headers)
        .timeout(const Duration(seconds: 10),
            onTimeout: () =>
                throw TimeoutException('Request timed out after 10 s'));
    if (resp.statusCode == 503) {
      throw Exception('2FA reset is not configured on the server '
          '(config.json needs reset_signing_key)');
    }
    _handleStatus(resp.statusCode);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['alert_sent'] ==
        true;
  }

  void _handleStatus(int code) {
    if (code == 401) throw Exception('Unauthorized — check API token');
    if (code == 403) throw Exception('Forbidden');
    if (code == 404) {
      throw Exception('Not found (404) — no such record, or the API does not '
          'implement this endpoint');
    }
    if (code == 405) {
      throw Exception('Not allowed (405) — the API does not support this '
          'operation on that endpoint');
    }
    if (code >= 500) throw Exception('Server error ($code)');
    if (code >= 400) throw Exception('Request rejected ($code)');
  }

  String _friendlyError(Object e) {
    final msg = e.toString();
    if (e is TimeoutException || msg.contains('timed out')) {
      return 'Connection timed out.\nCheck that the API server is running and reachable.';
    }
    if (msg.contains('Connection refused') ||
        msg.contains('SocketException') ||
        msg.contains('Failed host')) {
      return 'Cannot reach API server.\nCheck URL in address book settings.';
    }
    return msg.replaceFirst('Exception: ', '');
  }

  // Reactive to both the group selection and the shared search box in the
  // peer tab toolbar (same box the Recent/Favorites/Discovered tabs use;
  // `Obx` picks up `peerSearchText` because it's read here, inside the
  // builder callback this getter is invoked from).
  List<_AbClient> get _visibleClients {
    final gid = _selectedGroupId.value;
    Iterable<_AbClient> list =
        gid == null ? _clients : _clients.where((c) => c.groupId == gid);

    final query = peerSearchText.value.trim().toLowerCase();
    if (query.isNotEmpty) {
      list = list.where((c) =>
          c.olideskId.toLowerCase().contains(query) ||
          c.name.toLowerCase().contains(query) ||
          (c.hostname ?? '').toLowerCase().contains(query));
    }
    return list.toList();
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  // Below this, a fixed 210px group panel plus the divider leaves so little
  // width for the client list that Flutter's line breaker wraps client
  // names one character per line -- there's no room for a permanent side
  // panel on a phone. The group tree moves into a bottom sheet instead,
  // opened from the toolbar's group button.
  static const _kNarrowWidthThreshold = 500.0;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final narrow = constraints.maxWidth < _kNarrowWidthThreshold;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildToolbar(context, narrow: narrow),
          const Divider(height: 1),
          Expanded(
            child: Obx(() {
              if (!_isConfigured) return _buildUnconfigured(context);
              if (_needsMigration.value) return _buildMigrationPrompt(context);
              if (_error.value.isNotEmpty) {
                return _buildError(context);
              }
              if (narrow) return _buildClientPanel(context);
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(width: 210, child: _buildGroupPanel(context)),
                  const VerticalDivider(width: 1),
                  Expanded(child: _buildClientPanel(context)),
                ],
              );
            }),
          ),
        ],
      );
    });
  }

  void _showGroupPickerSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.7,
        child: Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: Theme.of(ctx).hintColor.withOpacity(0.4),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(child: _buildGroupPanel(ctx)),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Toolbar
  // ---------------------------------------------------------------------------

  Widget _buildToolbar(BuildContext context, {required bool narrow}) {
    final iconColor = Theme.of(context).textTheme.bodyMedium?.color;
    return SizedBox(
      height: 36,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            Obx(() => _loading.value
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : _toolbarBtn(
                    icon: Icons.refresh,
                    tooltip: translate('Refresh'),
                    onTap: _load,
                    color: iconColor,
                  )),
            if (narrow && _isConfigured) ...[
              const SizedBox(width: 6),
              _toolbarBtn(
                icon: Icons.folder_outlined,
                tooltip: 'Groups',
                onTap: () => _showGroupPickerSheet(context),
                color: iconColor,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Obx(() => Text(
                      _selectedGroupId.value == null
                          ? translate('All')
                          : _groupNameById(_selectedGroupId.value!),
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12, color: Theme.of(context).hintColor),
                    )),
              ),
            ],
            const SizedBox(width: 6),
            // Text labels are the toolbar's biggest space cost -- the only
            // thing worth dropping on a narrow phone screen, since the icons
            // alone (with tooltips) still say what each button does.
            narrow
                ? _toolbarBtn(
                    icon: Icons.create_new_folder_outlined,
                    tooltip: 'Add Group',
                    onTap: () {
                      if (!_isConfigured) {
                        _showSettingsDialog(context);
                      } else {
                        _showAddGroupDialog(context);
                      }
                    },
                    color: iconColor,
                  )
                : _toolbarTextBtn(
                    icon: Icons.create_new_folder_outlined,
                    label: 'Add Group',
                    onTap: () {
                      if (!_isConfigured) {
                        _showSettingsDialog(context);
                      } else {
                        _showAddGroupDialog(context);
                      }
                    },
                  ),
            const SizedBox(width: 4),
            narrow
                ? _toolbarBtn(
                    icon: Icons.person_add_alt_1_outlined,
                    tooltip: 'Add Client',
                    onTap: () {
                      if (!_isConfigured) {
                        _showSettingsDialog(context);
                      } else {
                        _showAddClientDialog(context);
                      }
                    },
                    color: iconColor,
                  )
                : _toolbarTextBtn(
                    icon: Icons.person_add_alt_1_outlined,
                    label: 'Add Client',
                    onTap: () {
                      if (!_isConfigured) {
                        _showSettingsDialog(context);
                      } else {
                        _showAddClientDialog(context);
                      }
                    },
                  ),
            const Spacer(),
            _toolbarBtn(
              icon: Icons.settings_outlined,
              tooltip: 'Address Book Settings',
              onTap: () => _showSettingsDialog(context),
              color: iconColor,
            ),
          ],
        ),
      ),
    );
  }

  Widget _toolbarBtn({
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    Color? color,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(icon, size: 18, color: color),
        ),
      ),
    );
  }

  Widget _toolbarTextBtn({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return TextButton.icon(
      icon: Icon(icon, size: 15),
      label: Text(label, style: const TextStyle(fontSize: 12)),
      onPressed: onTap,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // States: unconfigured / error
  // ---------------------------------------------------------------------------

  Widget _buildUnconfigured(BuildContext context) {
    return Container(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.settings_ethernet,
                size: 52, color: Theme.of(context).hintColor),
            const SizedBox(height: 14),
            Text('Address book not configured.',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text('Click Configure to enter your API URL and bearer token.',
                style: TextStyle(
                    fontSize: 12, color: Theme.of(context).hintColor)),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              icon: const Icon(Icons.settings_outlined, size: 16),
              label: const Text('Configure'),
              onPressed: () => _showSettingsDialog(context),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMigrationPrompt(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.settings_ethernet,
                size: 48, color: Theme.of(context).hintColor),
            const SizedBox(height: 14),
            Text('This device is using an old shared admin token.',
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(
              'Register this device to get its own credential. The old '
              'token keeps working elsewhere until you retire it.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
            ),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              icon: const Icon(Icons.person_add_alt_1_outlined, size: 16),
              label: const Text('Register this device'),
              onPressed: () => _migrateThisDevice(context),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildError(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.cloud_off, size: 48, color: Colors.redAccent),
          const SizedBox(height: 12),
          Obx(() => Text(
                _error.value,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13),
              )),
          const SizedBox(height: 16),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ElevatedButton(
                onPressed: _load,
                child: Text(translate('Retry')),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.settings_outlined, size: 16),
                label: const Text('Settings'),
                onPressed: () => _showSettingsDialog(context),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Group tree panel (left)
  // ---------------------------------------------------------------------------

  Widget _buildGroupPanel(BuildContext context) {
    return Obx(() {
      _treeVer.value; // dependency — rebuilt on expand/collapse
      final flat = _flattenVisible(_groups, _expanded);
      return ListView(
        children: [
          _buildGroupTile(
            context,
            icon: Icons.people_outline,
            label: translate('All'),
            isSelected: _selectedGroupId.value == null,
            depth: 0,
            onTap: () {
              _selectedGroupId.value = null;
              _fetchClients();
            },
          ),
          const Divider(height: 1, indent: 8, endIndent: 8),
          ...flat.map((fg) => _buildGroupTreeTile(context, fg)),
        ],
      );
    });
  }

  Widget _buildGroupTreeTile(BuildContext context, _FlatGroup fg) {
    final g = fg.group;
    final hasChildren = g.children.isNotEmpty;
    final isExpanded = _expanded.contains(g.id);
    final hover = false.obs;

    void doTap() {
      if (hasChildren) {
        if (_expanded.contains(g.id)) {
          _expanded.remove(g.id);
        } else {
          _expanded.add(g.id);
        }
        _treeVer.value++;
      }
      _selectedGroupId.value = g.id;
      _fetchClients(groupId: g.id);
    }

    void showGroupMenu() {
      final RenderBox box = context.findRenderObject() as RenderBox;
      final offset = box.localToGlobal(Offset.zero);
      showMenu<String>(
        context: context,
        position: RelativeRect.fromLTRB(
            _menuPos.left, _menuPos.top, _menuPos.right, _menuPos.bottom),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        items: [
          PopupMenuItem(
            value: 'edit',
            child: _menuItem(Icons.edit_outlined, translate('Edit')),
          ),
          const PopupMenuDivider(height: 4),
          PopupMenuItem(
            value: 'delete',
            child: _menuItem(Icons.delete_outline, translate('Delete'),
                color: Colors.redAccent),
          ),
        ],
        elevation: 6,
      ).then((action) {
        if (!mounted || action == null) return;
        if (action == 'edit') _showEditGroupDialog(context, g);
        if (action == 'delete') _confirmDeleteGroup(context, g);
      });
    }

    return Listener(
      onPointerDown: (e) {
        final x = e.position.dx;
        final y = e.position.dy;
        _menuPos = RelativeRect.fromLTRB(x, y, x, y);
      },
      child: MouseRegion(
        onEnter: (_) => hover.value = true,
        onExit: (_) => hover.value = false,
        child: GestureDetector(
          onSecondaryTap: showGroupMenu,
          child: _buildGroupTile(
            context,
            icon: hasChildren
                ? (isExpanded ? Icons.folder_open : Icons.folder)
                : Icons.folder_outlined,
            iconColor: MyTheme.accent,
            label: g.name,
            isSelected: _selectedGroupId.value == g.id,
            depth: fg.depth,
            trailing: Obx(() => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (hasChildren)
                      Icon(
                        isExpanded ? Icons.expand_less : Icons.expand_more,
                        size: 14,
                        color: Theme.of(context).hintColor,
                      ),
                    if (hover.value)
                      InkWell(
                        onTap: showGroupMenu,
                        borderRadius: BorderRadius.circular(4),
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: Icon(Icons.more_vert,
                              size: 14,
                              color: Theme.of(context).hintColor),
                        ),
                      ),
                  ],
                )),
            onTap: doTap,
          ),
        ),
      ),
    );
  }

  Widget _buildGroupTile(
    BuildContext context, {
    required IconData icon,
    Color? iconColor,
    required String label,
    required bool isSelected,
    required int depth,
    Widget? trailing,
    required VoidCallback onTap,
  }) {
    return Material(
      color: isSelected
          ? MyTheme.accent.withOpacity(0.12)
          : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.only(
            left: 12.0 + depth * 14.0,
            right: 8,
            top: 6,
            bottom: 6,
          ),
          child: Row(
            children: [
              Icon(icon, size: 16, color: iconColor),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight:
                        isSelected ? FontWeight.w600 : FontWeight.normal,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (trailing != null) trailing,
            ],
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Client list panel (right)
  // ---------------------------------------------------------------------------

  Widget _buildClientPanel(BuildContext context) {
    return Obx(() {
      final clients = _visibleClients;
      if (_loading.value && clients.isEmpty) {
        return const Center(child: CircularProgressIndicator(strokeWidth: 2));
      }
      if (clients.isEmpty) {
        return Center(
          child: Text(
            translate('No clients'),
            style: TextStyle(color: Theme.of(context).hintColor, fontSize: 13),
          ),
        );
      }
      return ListView.separated(
        itemCount: clients.length,
        separatorBuilder: (_, __) =>
            const Divider(height: 1, indent: 52, endIndent: 8),
        itemBuilder: (ctx, i) => _buildClientRow(ctx, clients[i]),
      );
    });
  }

  Widget _buildClientRow(BuildContext context, _AbClient client) {
    return Listener(
      onPointerDown: (e) {
        final x = e.position.dx;
        final y = e.position.dy;
        _menuPos = RelativeRect.fromLTRB(x, y, x, y);
      },
      child: GestureDetector(
        onDoubleTap: () => _connect(context, client),
        onSecondaryTap: () => _showContextMenu(context, client),
        child: ListTile(
          leading: _platformIcon(client.platform),
          title: Obx(
            () => Row(
              children: [
                getOnline(8, _online[_normalizeId(client.olideskId)] ?? false),
                Flexible(
                  child: Text(
                    client.name,
                    style: const TextStyle(
                        fontSize: 14, fontWeight: FontWeight.w500),
                  ),
                ),
              ],
            ),
          ),
          // Wraps onto a second line on phones.
          subtitle: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                client.olideskId,
                style: TextStyle(
                  fontSize: 12,
                  color: MyTheme.accent,
                  fontFamily: 'monospace',
                ),
              ),
              if (client.macAddress.isNotEmpty)
                Text(
                  '  ·  ${client.macAddress}',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).hintColor,
                    fontFamily: 'monospace',
                  ),
                ),
              if (client.macAddress.isNotEmpty && client.macIsWifi)
                const Tooltip(
                  message: _kWifiMacTip,
                  child: Text(
                    ' (Wi-Fi)',
                    style: TextStyle(fontSize: 12, color: Colors.orange),
                  ),
                ),
              if (client.hostname != null && client.hostname!.isNotEmpty)
                Text(
                  '  ·  ${client.hostname}',
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).hintColor,
                  ),
                ),
            ],
          ),
          trailing: IconButton(
            icon: Icon(Icons.more_vert,
                size: 18, color: Theme.of(context).hintColor),
            onPressed: () => _showContextMenu(context, client),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
          ),
          onTap: () {},
        ),
      ),
    );
  }

  Widget _platformIcon(String? platform) {
    final p = (platform ?? '').toLowerCase();
    if (p.contains('windows')) {
      return const Icon(Icons.computer, size: 26, color: Colors.blueAccent);
    } else if (p.contains('mac') || p.contains('osx')) {
      return const Icon(Icons.laptop_mac, size: 26, color: Colors.grey);
    } else if (p.contains('android')) {
      return const Icon(Icons.phone_android, size: 26, color: Colors.green);
    } else if (p.contains('linux')) {
      return const Icon(Icons.terminal, size: 26, color: Colors.orange);
    } else if (p.contains('ios')) {
      return const Icon(Icons.phone_iphone, size: 26, color: Colors.blueGrey);
    }
    return const Icon(Icons.devices_other, size: 26, color: Colors.grey);
  }

  // ---------------------------------------------------------------------------
  // Connect
  // ---------------------------------------------------------------------------

  void _connect(BuildContext context, _AbClient client) {
    if (client.olideskId.isEmpty) return;
    connect(context, client.olideskId);
  }

  // ---------------------------------------------------------------------------
  // Context menu
  // ---------------------------------------------------------------------------

  void _showContextMenu(BuildContext context, _AbClient client) {
    // Same per-peer option as the toggle on the Recent connections cards.
    final peerId = _normalizeId(client.olideskId);
    final alwaysRelay = isPeerAlwaysRelaySync(peerId);
    showMenu<String>(
      context: context,
      position: _menuPos,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      items: [
        PopupMenuItem(
          value: 'connect',
          child: _menuItem(Icons.play_circle_outline, translate('Connect')),
        ),
        if (peerId.isNotEmpty)
          PopupMenuItem(
            value: 'relay',
            child: _menuItem(
                alwaysRelay ? Icons.check_box : Icons.check_box_outline_blank,
                translate('Always connect via relay')),
          ),
        PopupMenuItem(
          value: 'edit',
          child: _menuItem(Icons.edit_outlined, translate('Edit')),
        ),
        PopupMenuItem(
          value: 'move',
          child: _menuItem(Icons.drive_file_move_outlined, 'Move to Group'),
        ),
        PopupMenuItem(
          value: 'reset2fa',
          child: _menuItem(Icons.lock_reset, 'Reset 2FA'),
        ),
        const PopupMenuDivider(height: 4),
        PopupMenuItem(
          value: 'delete',
          child: _menuItem(Icons.delete_outline, translate('Delete'),
              color: Colors.redAccent),
        ),
      ],
      elevation: 6,
    ).then((action) async {
      if (!mounted || action == null) return;
      switch (action) {
        case 'connect':
          _connect(context, client);
          break;
        case 'relay':
          await bind.mainSetPeerOption(
              id: peerId,
              key: kOptionForceAlwaysRelay,
              value: bool2option(kOptionForceAlwaysRelay, !alwaysRelay));
          showToast(translate('Successful'));
          break;
        case 'edit':
          _showEditClientDialog(context, client);
          break;
        case 'move':
          _showMoveDialog(context, client);
          break;
        case 'reset2fa':
          _confirmReset2fa(context, client);
          break;
        case 'delete':
          _confirmDelete(context, client);
          break;
      }
    });
  }

  Widget _menuItem(IconData icon, String label, {Color? color}) {
    return Row(
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 10),
        Text(label, style: TextStyle(fontSize: 13, color: color)),
      ],
    );
  }

  void _confirmDelete(BuildContext context, _AbClient client) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(translate('Delete')),
        content: Text(
            'Delete "${client.name}"? This removes it from the address book. '
            'This cannot be undone.'),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(ctx),
            child: Text(translate('Cancel')),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                await _apiDeleteClient(client.id);
              } catch (e) {
                _error.value = _friendlyError(e);
              }
            },
            child: Text(translate('Delete')),
          ),
        ],
      ),
    );
  }

  // The server signs the reset and the client's service picks it up on its
  // next poll (a couple of minutes if online, else at next service start) --
  // see reset_client_2fa in olidesk-api/app.py and src/auth_2fa.rs.
  void _confirmReset2fa(BuildContext context, _AbClient client) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Reset 2FA'),
        content: Text(
            'Reset two-factor authentication on "${client.name}" '
            '(${client.olideskId})?\n\n'
            'Within a few minutes, if it is online, the machine drops its 2FA '
            'secret and trusted devices. Until 2FA is set up again it is '
            'protected by its password only. Its setup window then reopens '
            'on its screen with a new QR code.\n\n'
            'This is logged with this admin device\'s name and sent as a '
            'Telegram alert.'),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(ctx),
            child: Text(translate('Cancel')),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                final alertSent = await _apiResetClient2fa(client.id);
                showToast(alertSent
                    ? '2FA reset queued for ${client.name}'
                    : '2FA reset queued for ${client.name} '
                        '(Telegram alert failed to send)');
              } catch (e) {
                _error.value = _friendlyError(e);
              }
            },
            child: const Text('Reset 2FA'),
          ),
        ],
      ),
    );
  }

  // The API's delete_group reparents subgroups and clients to the deleted
  // group's parent rather than deleting them (see olidesk-api/app.py) --
  // this message and the counts below need to stay accurate to that.
  String _groupNameById(int id) {
    for (final fg in _flattenAll(_groups)) {
      if (fg.group.id == id) return fg.group.name;
    }
    return '';
  }

  void _confirmDeleteGroup(BuildContext context, _AbGroup group) {
    final subtreeIds = _subtreeIds(group);
    final subgroupCount = subtreeIds.length - 1;
    final clientCount = _clients
        .where((c) => c.groupId != null && subtreeIds.contains(c.groupId))
        .length;
    final destination = group.parentId == null
        ? 'the top level'
        : '"${_groupNameById(group.parentId!)}"';

    String message;
    if (subgroupCount == 0 && clientCount == 0) {
      message = 'Delete "${group.name}"? This cannot be undone.';
    } else {
      final parts = <String>[
        if (clientCount > 0) '$clientCount client${clientCount == 1 ? '' : 's'}',
        if (subgroupCount > 0)
          '$subgroupCount subgroup${subgroupCount == 1 ? '' : 's'}',
      ];
      message = 'Delete "${group.name}"? ${parts.join(' and ')} inside it '
          'will be moved to $destination. This cannot be undone.';
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(translate('Delete')),
        content: Text(message),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(ctx),
            child: Text(translate('Cancel')),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                await _apiDeleteGroup(group.id);
              } catch (e) {
                _error.value = _friendlyError(e);
              }
            },
            child: Text(translate('Delete')),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Dialogs
  // ---------------------------------------------------------------------------

  void _showSettingsDialog(BuildContext context) {
    final urlCtrl = TextEditingController(text: _apiUrl);
    final tokenCtrl = TextEditingController(text: _token);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Address Book API Settings'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: urlCtrl,
                decoration: const InputDecoration(
                  labelText: 'API URL',
                  hintText: _kDefaultApiUrl,
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: tokenCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Bearer Token',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  icon: const Icon(Icons.devices_other, size: 16),
                  label: const Text('Manage admin devices'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    showOlideskAdminDevicesDialog(context);
                  },
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  icon: const Icon(Icons.vpn_key, size: 16),
                  label: const Text('Manage enrollment codes'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    showOlideskEnrollmentCodesDialog(context);
                  },
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  icon: const Icon(Icons.history, size: 16),
                  label: const Text('Session log'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    showOlideskSessionLogDialog(context);
                  },
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(translate('Cancel')),
          ),
          ElevatedButton(
            onPressed: () async {
              await bind.mainSetLocalOption(
                  key: _kApiUrlKey, value: urlCtrl.text.trim());
              await bind.mainSetLocalOption(
                  key: _kTokenKey, value: tokenCtrl.text.trim());
              if (ctx.mounted) Navigator.pop(ctx);
              _load();
            },
            child: Text(translate('Save')),
          ),
        ],
      ),
    );
  }

  void _showAddGroupDialog(BuildContext context) {
    final nameCtrl = TextEditingController();
    int? parentId;
    final allFlat = _flattenAll(_groups);
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Add Group'),
          content: SizedBox(
            width: 340,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: translate('Name'),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 14),
                DropdownButtonFormField<int?>(
                  value: parentId,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Parent group (optional)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: [
                    const DropdownMenuItem(
                        value: null, child: Text('None (top level)')),
                    ...allFlat.map((fg) => DropdownMenuItem(
                          value: fg.group.id,
                          child: Text(
                            '${'  ' * fg.depth}${fg.group.name}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        )),
                  ],
                  onChanged: (v) => setDlg(() => parentId = v),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(translate('Cancel')),
            ),
            ElevatedButton(
              onPressed: () async {
                final name = nameCtrl.text.trim();
                if (name.isEmpty) return;
                Navigator.pop(ctx);
                try {
                  await http_svc.post(
                    Uri.parse('$_apiUrl/api/groups'),
                    headers: _headers,
                    body: jsonEncode({'name': name, 'parent_id': parentId}),
                  );
                  await _fetchGroups();
                } catch (e) {
                  _error.value = _friendlyError(e);
                }
              },
              child: const Text('Add'),
            ),
          ],
        ),
      ),
    );
  }

  void _showAddClientDialog(BuildContext context) {
    final idCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final hostnameCtrl = TextEditingController();
    final notesCtrl = TextEditingController();
    int? groupId = _selectedGroupId.value;
    String? platform;
    final allFlat = _flattenAll(_groups);
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Add Client'),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: idCtrl,
                    autofocus: true,
                    decoration: const InputDecoration(
                      labelText: 'Olidesk ID *',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: nameCtrl,
                    decoration: InputDecoration(
                      labelText: '${translate('Name')} *',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: hostnameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Hostname',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String?>(
                    value: platform,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Platform',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: [
                      const DropdownMenuItem(
                          value: null, child: Text('Unknown')),
                      ...['Windows', 'macOS', 'Linux', 'Android', 'iOS']
                          .map((p) =>
                              DropdownMenuItem(value: p, child: Text(p))),
                    ],
                    onChanged: (v) => setDlg(() => platform = v),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<int?>(
                    value: groupId,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Group',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: [
                      const DropdownMenuItem(
                          value: null, child: Text('No group')),
                      ...allFlat.map((fg) => DropdownMenuItem(
                            value: fg.group.id,
                            child: Text(
                              '${'  ' * fg.depth}${fg.group.name}',
                              overflow: TextOverflow.ellipsis,
                            ),
                          )),
                    ],
                    onChanged: (v) => setDlg(() => groupId = v),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: notesCtrl,
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText: translate('Notes'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(translate('Cancel')),
            ),
            ElevatedButton(
              onPressed: () async {
                final id = idCtrl.text.trim();
                final name = nameCtrl.text.trim();
                if (id.isEmpty || name.isEmpty) return;
                Navigator.pop(ctx);
                try {
                  await http_svc.post(
                    Uri.parse('$_apiUrl/api/clients'),
                    headers: _headers,
                    body: jsonEncode({
                      'olidesk_id': id,
                      'name': name,
                      'group_id': groupId,
                      if (hostnameCtrl.text.trim().isNotEmpty)
                        'hostname': hostnameCtrl.text.trim(),
                      if (platform != null) 'platform': platform,
                      if (notesCtrl.text.trim().isNotEmpty)
                        'notes': notesCtrl.text.trim(),
                    }),
                  );
                  await _fetchClients(groupId: _selectedGroupId.value);
                } catch (e) {
                  _error.value = _friendlyError(e);
                }
              },
              child: const Text('Add'),
            ),
          ],
        ),
      ),
    );
  }

  void _showEditGroupDialog(BuildContext context, _AbGroup group) {
    final nameCtrl = TextEditingController(text: group.name);
    int? parentId = group.parentId;
    // Its own subtree would be an invalid parent, so keep it out of the list.
    final blocked = _subtreeIds(group);
    final allFlat =
        _flattenAll(_groups).where((fg) => !blocked.contains(fg.group.id));
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(translate('Edit')),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: translate('Name'),
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<int?>(
                  value: parentId,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Parent group (optional)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: [
                    const DropdownMenuItem(
                        value: null, child: Text('None (top level)')),
                    ...allFlat.map((fg) => DropdownMenuItem(
                          value: fg.group.id,
                          child: Text(
                            '${'  ' * fg.depth}${fg.group.name}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        )),
                  ],
                  onChanged: (v) => setDlg(() => parentId = v),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(translate('Cancel')),
            ),
            ElevatedButton(
              onPressed: () async {
                final name = nameCtrl.text.trim();
                if (name.isEmpty) return;
                Navigator.pop(ctx);
                try {
                  await _apiUpdateGroup(group.id, name, parentId);
                } catch (e) {
                  _error.value = _friendlyError(e);
                }
              },
              child: Text(translate('Save')),
            ),
          ],
        ),
      ),
    );
  }

  void _showEditClientDialog(BuildContext context, _AbClient client) {
    final idCtrl = TextEditingController(text: client.olideskId);
    final nameCtrl = TextEditingController(text: client.name);
    final hostnameCtrl = TextEditingController(text: client.hostname ?? '');
    final macCtrl = TextEditingController(text: client.macAddress);
    String? macError;
    final notesCtrl = TextEditingController(text: client.notes ?? '');
    String? platform = client.platform;
    int? groupId = client.groupId;
    final allFlat = _flattenAll(_groups);
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: Text(translate('Edit')),
          content: SizedBox(
            width: 360,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: idCtrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Olidesk ID',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: nameCtrl,
                    autofocus: true,
                    decoration: InputDecoration(
                      labelText: translate('Name'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<int?>(
                    value: groupId,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Group',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: [
                      const DropdownMenuItem(
                          value: null, child: Text('None (ungrouped)')),
                      ...allFlat.map((fg) => DropdownMenuItem(
                            value: fg.group.id,
                            child: Text(
                              '${'  ' * fg.depth}${fg.group.name}',
                              overflow: TextOverflow.ellipsis,
                            ),
                          )),
                    ],
                    onChanged: (v) => setDlg(() => groupId = v),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: hostnameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Hostname',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: macCtrl,
                    decoration: InputDecoration(
                      labelText: 'MAC address',
                      hintText: 'AA:BB:CC:DD:EE:FF',
                      helperText: client.macIsWifi ? _kWifiMacTip : null,
                      errorText: macError,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String?>(
                    value: platform,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Platform',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: [
                      const DropdownMenuItem(
                          value: null, child: Text('Unknown')),
                      ...['Windows', 'macOS', 'Linux', 'Android', 'iOS']
                          .map((p) =>
                              DropdownMenuItem(value: p, child: Text(p))),
                    ],
                    onChanged: (v) => setDlg(() => platform = v),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: notesCtrl,
                    maxLines: 2,
                    decoration: InputDecoration(
                      labelText: translate('Notes'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(translate('Cancel')),
            ),
            ElevatedButton(
              onPressed: () async {
                final name = nameCtrl.text.trim();
                final olideskId = _normalizeId(idCtrl.text);
                if (name.isEmpty || olideskId.isEmpty) return;
                final macText = macCtrl.text.trim();
                final mac = _normalizeMac(macText);
                if (macText.isNotEmpty && mac == null) {
                  setDlg(() => macError = 'Not a valid MAC address');
                  return;
                }
                Navigator.pop(ctx);
                try {
                  await _apiUpdateClient(client.id, {
                    'olidesk_id': olideskId,
                    'name': name,
                    'hostname': hostnameCtrl.text.trim().isEmpty
                        ? null
                        : hostnameCtrl.text.trim(),
                    'platform': platform,
                    'notes': notesCtrl.text.trim().isEmpty
                        ? null
                        : notesCtrl.text.trim(),
                    // Only when edited: saving it marks it as not Wi-Fi.
                    if ((mac ?? '') != client.macAddress) 'mac_address': mac,
                  });
                  // The group has its own endpoint, so only call it when the
                  // selection actually changed.
                  if (groupId != client.groupId) {
                    await _apiMoveClient(client.id, groupId);
                  }
                  await _fetchClients(groupId: _selectedGroupId.value);
                } catch (e) {
                  _error.value = _friendlyError(e);
                }
              },
              child: Text(translate('Save')),
            ),
          ],
        ),
      ),
    );
  }

  void _showMoveDialog(BuildContext context, _AbClient client) {
    int? targetGroupId = client.groupId;
    final allFlat = _flattenAll(_groups);
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Move to Group'),
          content: SizedBox(
            width: 320,
            child: DropdownButtonFormField<int?>(
              value: targetGroupId,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Target group',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              items: [
                const DropdownMenuItem(value: null, child: Text('No group')),
                ...allFlat.map((fg) => DropdownMenuItem(
                      value: fg.group.id,
                      child: Text(
                        '${'  ' * fg.depth}${fg.group.name}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    )),
              ],
              onChanged: (v) => setDlg(() => targetGroupId = v),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(translate('Cancel')),
            ),
            ElevatedButton(
              onPressed: () async {
                Navigator.pop(ctx);
                try {
                  await _apiMoveClient(client.id, targetGroupId);
                } catch (e) {
                  _error.value = _friendlyError(e);
                }
              },
              child: const Text('Move'),
            ),
          ],
        ),
      ),
    );
  }
}
