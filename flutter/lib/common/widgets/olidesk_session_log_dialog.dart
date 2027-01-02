import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../../common.dart';
import '../olidesk_session_log.dart';

Future<void> showOlideskSessionLogDialog(BuildContext context) {
  return showDialog(
    context: context,
    builder: (_) => const _SessionLogDialog(),
  );
}

class _SessionLogDialog extends StatefulWidget {
  const _SessionLogDialog();

  @override
  State<_SessionLogDialog> createState() => _SessionLogDialogState();
}

class _SessionLogDialogState extends State<_SessionLogDialog> {
  static const _allGroups = '';
  static const _noGroup = '(no group)';

  late DateTime _month; // its first day
  String _group = _allGroups;
  List<OlideskSession>? _sessions;
  String _error = '';

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _month = DateTime(now.year, now.month);
    _load();
  }

  Future<void> _load() async {
    final month = _month;
    setState(() {
      _sessions = null;
      _error = '';
    });
    List<OlideskSession>? sessions;
    var error = '';
    try {
      sessions = await fetchOlideskSessions(
          month, DateTime(month.year, month.month + 1));
    } catch (e) {
      error = e.toString().replaceFirst('Exception: ', '');
    }
    if (!mounted || month != _month) return;
    setState(() {
      _sessions = sessions;
      _error = error;
      if (!_groups.contains(_group)) _group = _allGroups;
    });
  }

  void _changeMonth(int by) {
    _month = DateTime(_month.year, _month.month + by);
    _load();
  }

  String _groupOf(OlideskSession s) => s.group.isEmpty ? _noGroup : s.group;

  List<String> get _groups => [
        _allGroups,
        ...({for (final s in _sessions ?? <OlideskSession>[]) _groupOf(s)}
            .toList()
          ..sort())
      ];

  List<OlideskSession> get _shown => [
        for (final s in _sessions ?? <OlideskSession>[])
          if (_group == _allGroups || _groupOf(s) == _group) s
      ];

  String get _monthLabel => _month.toString().substring(0, 7);

  String _duration(int seconds) {
    final minutes = (seconds / 60).round();
    return '${minutes ~/ 60}:${(minutes % 60).toString().padLeft(2, '0')}';
  }

  Future<void> _export() async {
    final csv = olideskSessionsCsv(_shown);
    try {
      if (!isDesktop) {
        await Clipboard.setData(ClipboardData(text: csv));
        showToast(translate('Copied'));
        return;
      }
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Export session log',
        fileName: 'olidesk-sessions-$_monthLabel.csv',
        allowedExtensions: ['csv'],
        type: FileType.custom,
      );
      if (path == null) return;
      await File(path.toLowerCase().endsWith('.csv') ? path : '$path.csv')
          .writeAsString(csv, flush: true);
      showToast(translate('Successful'));
    } catch (e) {
      // Typically because the file is open in Excel.
      showToast('Could not save the file: $e');
    }
  }

  Widget _list(List<OlideskSession> sessions) {
    if (_error.isNotEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            ElevatedButton(onPressed: _load, child: Text(translate('Retry'))),
          ],
        ),
      );
    }
    if (_sessions == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (sessions.isEmpty) {
      return const Center(child: Text('No sessions in this month.'));
    }
    return ListView.separated(
      itemCount: sessions.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (_, i) {
        final s = sessions[sessions.length - 1 - i]; // newest first
        final start = s.start.toString().substring(0, 16);
        final end = s.end.toString().substring(11, 16);
        return ListTile(
          dense: true,
          title: Text(s.name.isEmpty ? s.olideskId : s.name),
          subtitle: Text([
            '$start – $end',
            s.typeLabel,
            s.adminDevice,
            if (s.group.isNotEmpty) s.group,
          ].join(' · ')),
          trailing: Text(_duration(s.connectedSeconds)),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final sessions = _shown;
    final total = sessions.fold<int>(0, (sum, s) => sum + s.connectedSeconds);
    return AlertDialog(
      title: const Text('Session log'),
      content: SizedBox(
        width: 560,
        height: 420,
        child: Column(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  icon: const Icon(Icons.chevron_left),
                  onPressed: () => _changeMonth(-1),
                ),
                Text(_monthLabel),
                IconButton(
                  icon: const Icon(Icons.chevron_right),
                  onPressed: () => _changeMonth(1),
                ),
              ],
            ),
            DropdownButton<String>(
              // The chosen group isn't known while another month loads.
              value: _groups.contains(_group) ? _group : _allGroups,
              isExpanded: true,
              items: [
                for (final g in _groups)
                  DropdownMenuItem(
                    value: g,
                    child: Text(g == _allGroups ? 'All groups' : g,
                        overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (g) => setState(() => _group = g ?? _allGroups),
            ),
            Expanded(child: _list(sessions)),
            const SizedBox(height: 8),
            Text('${sessions.length} sessions, '
                '${_duration(total)} connected (h:mm)'),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(translate('Close')),
        ),
        ElevatedButton(
          onPressed: sessions.isEmpty ? null : _export,
          child: Text(isDesktop ? 'Export CSV' : 'Copy as CSV'),
        ),
      ],
    );
  }
}
