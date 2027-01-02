import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/platform_model.dart';
import '../utils/http_service.dart' as http_svc;
import 'widgets/olidesk_address_book.dart' show olideskAbApi;

// The log of sessions made by all admin devices, in olidesk-api's
// /api/sessions. src/session_log.rs keeps this device's part until it has
// been sent from here; widgets/olidesk_session_log_dialog.dart shows it.

/// Sends this device's sessions now and on every change. Main window only.
void startOlideskSessionLog() {
  platformFFI.registerEventHandler(
      'olidesk_session_log', 'olidesk_session_log', (_) => _sendSessionLog());
  _sendSessionLog();
}

bool _sending = false;
bool _sendAgain = false;

Future<void> _sendSessionLog() async {
  _sendAgain = true;
  if (_sending) return;
  _sending = true;
  try {
    while (_sendAgain) {
      _sendAgain = false;
      final api = olideskAbApi();
      if (api == null) return;
      final unsent = await bind.mainGetCommon(key: 'session-log-unsent');
      final count = (jsonDecode(unsent) as List).length;
      if (count == 0) return;
      final resp = await http_svc
          .post(Uri.parse('${api.url}/api/sessions'),
              headers: {
                'Authorization': 'Bearer ${api.token}',
                'Content-Type': 'application/json',
              },
              body: '{"sessions": $unsent}')
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        debugPrint('Session log not sent: HTTP ${resp.statusCode}');
        return;
      }
      await bind.mainSetCommon(key: 'session-log-sent', value: unsent);
      if (count >= 200) _sendAgain = true; // there may be more
    }
  } catch (e) {
    debugPrint('Session log not sent: $e');
  } finally {
    _sending = false;
  }
}

class OlideskSession {
  final String olideskId;
  final String name;
  final String group;
  final String adminDevice;
  final String connType;
  final DateTime start;
  final DateTime end;
  final int connectedSeconds;

  OlideskSession.fromJson(Map<String, dynamic> j)
      : olideskId = j['olidesk_id'] as String,
        name = j['name'] as String? ?? '',
        group = j['group_name'] as String? ?? '',
        adminDevice = j['admin_device'] as String,
        connType = j['conn_type'] as String,
        start = DateTime.parse(j['started_at'] as String).toLocal(),
        end = DateTime.parse(j['ended_at'] as String).toLocal(),
        connectedSeconds = j['connected_seconds'] as int;

  String get typeLabel => switch (connType) {
        'remote' => 'Remote control',
        'file-transfer' => 'File transfer',
        'view-camera' => 'Camera',
        'terminal' => 'Terminal',
        'port-forward' => 'Port forward',
        'rdp' => 'RDP',
        _ => connType,
      };
}

/// Sessions that started from [from] up to but not including [to].
Future<List<OlideskSession>> fetchOlideskSessions(
    DateTime from, DateTime to) async {
  final api = olideskAbApi();
  if (api == null) throw Exception('This device has no API token');
  final uri = Uri.parse('${api.url}/api/sessions').replace(queryParameters: {
    'from': from.toUtc().toIso8601String(),
    'to': to.toUtc().toIso8601String(),
  });
  final resp = await http_svc.get(uri, headers: {
    'Authorization': 'Bearer ${api.token}'
  }).timeout(const Duration(seconds: 30));
  if (resp.statusCode == 404 || resp.statusCode == 405) {
    throw Exception('The server needs to be updated first');
  }
  if (resp.statusCode != 200) {
    throw Exception('Request failed (${resp.statusCode})');
  }
  return [
    for (final j in jsonDecode(resp.body) as List)
      OlideskSession.fromJson(j as Map<String, dynamic>)
  ];
}

/// [sessions] for a spreadsheet, in this device's time zone.
String olideskSessionsCsv(List<OlideskSession> sessions) {
  String cell(String s) {
    // A spreadsheet would run these as formulas.
    if (s.startsWith(RegExp(r'[=+\-@\t\r]'))) s = "'$s";
    return s.contains(RegExp('[",\r\n]')) ? '"${s.replaceAll('"', '""')}"' : s;
  }

  String date(DateTime t) => t.toString().substring(0, 10);
  String time(DateTime t) => t.toString().substring(11, 19);
  final rows = [
    [
      'Start date',
      'Start time',
      'End date',
      'End time',
      'Connected minutes',
      'Group',
      'Machine',
      'Olidesk ID',
      'Type',
      'Admin device',
    ],
    for (final s in sessions)
      [
        date(s.start),
        time(s.start),
        date(s.end),
        time(s.end),
        (s.connectedSeconds / 60).toStringAsFixed(2),
        s.group,
        s.name,
        s.olideskId,
        s.typeLabel,
        s.adminDevice,
      ],
  ];
  // The mark at the start makes Excel read names as UTF-8.
  return '\uFEFF${rows.map((r) => '${r.map(cell).join(',')}\r\n').join()}';
}
