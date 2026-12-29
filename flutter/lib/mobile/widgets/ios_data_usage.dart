import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

class DailyDataUsage {
  const DailyDataUsage({
    required this.date,
    required this.cellularBytes,
    required this.wifiBytes,
  });

  final String date;
  final int cellularBytes;
  final int wifiBytes;

  int get totalBytes => cellularBytes + wifiBytes;
}

class PeerDataUsage {
  const PeerDataUsage({
    required this.peerId,
    required this.cellularBytes,
    required this.wifiBytes,
  });

  final String peerId;
  final int cellularBytes;
  final int wifiBytes;

  int get totalBytes => cellularBytes + wifiBytes;
}

/// Tracks estimated inbound remote-control data usage (cellular & Wi-Fi)
/// backed by sqflite for 7/30-day history.
class IosDataUsageStore {
  IosDataUsageStore._();

  static final IosDataUsageStore instance = IosDataUsageStore._();

  Database? _db;
  bool _opening = false;
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  int _sessionCellularBytes = 0;
  int _sessionWifiBytes = 0;
  int _todayCellularBytes = 0;
  int _todayWifiBytes = 0;
  String _todayKey = _dateKey(DateTime.now());
  int _pendingCellBytes = 0;
  int _pendingWifiBytes = 0;
  String _pendingPeerId = '';
  DateTime _lastFlushAt = DateTime.now();

  int get sessionCellularBytes => _sessionCellularBytes;
  int get sessionWifiBytes => _sessionWifiBytes;
  int get todayCellularBytes => _todayCellularBytes;
  int get todayWifiBytes => _todayWifiBytes;

  static String _dateKey(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0.0 MB';
    final mb = bytes / (1000 * 1000);
    if (mb < 1000) return '${mb.toStringAsFixed(mb < 10 ? 2 : 1)} MB';
    return '${(mb / 1000).toStringAsFixed(2)} GB';
  }

  static int parseSpeedBytesPerSec(String? speed) {
    if (speed == null || speed.isEmpty) return 0;
    final match =
        RegExp(r'^([0-9]+(?:\.[0-9]+)?)\s*Mbps$', caseSensitive: false)
            .firstMatch(speed.trim());
    if (match == null) return 0;
    final mbps = double.tryParse(match.group(1) ?? '');
    if (mbps == null || mbps <= 0) return 0;
    return (mbps * 1000000.0 / 8.0).round();
  }

  Future<Database?> _ensureDb() async {
    if (_db != null) return _db;
    if (_opening) return null;
    _opening = true;
    try {
      final dbDir = await getDatabasesPath();
      final dbPath = p.join(dbDir, 'ios_data_usage.db');
      final db = await openDatabase(
        dbPath,
        version: 1,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE usage_daily (
              date TEXT NOT NULL,
              peer_id TEXT NOT NULL,
              cellular_bytes INTEGER NOT NULL DEFAULT 0,
              wifi_bytes INTEGER NOT NULL DEFAULT 0,
              PRIMARY KEY (date, peer_id)
            )
          ''');
        },
      );
      _db = db;
      await _reloadToday();
      return db;
    } catch (e) {
      debugPrint('IosDataUsageStore open failed: $e');
      return null;
    } finally {
      _opening = false;
    }
  }

  Future<void> _reloadToday() async {
    final db = _db;
    if (db == null) return;
    final key = _dateKey(DateTime.now());
    _todayKey = key;
    final rows = await db.rawQuery(
      'SELECT COALESCE(SUM(cellular_bytes), 0) AS c, COALESCE(SUM(wifi_bytes), 0) AS w FROM usage_daily WHERE date = ?',
      [key],
    );
    if (rows.isNotEmpty) {
      _todayCellularBytes = (rows.first['c'] as num?)?.toInt() ?? 0;
      _todayWifiBytes = (rows.first['w'] as num?)?.toInt() ?? 0;
      revision.value++;
    }
  }

  void startSession() {
    _sessionCellularBytes = 0;
    _sessionWifiBytes = 0;
    unawaited(_ensureDb());
    revision.value++;
  }

  void recordOneSecondSample({
    required String peerId,
    required String? speedStr,
    required bool isCellular,
  }) {
    final bytes = parseSpeedBytesPerSec(speedStr);
    if (bytes <= 0) return;
    final now = DateTime.now();
    final key = _dateKey(now);
    if (key != _todayKey) {
      unawaited(flush());
      _todayKey = key;
      _todayCellularBytes = 0;
      _todayWifiBytes = 0;
    }
    if (isCellular) {
      _sessionCellularBytes += bytes;
      _todayCellularBytes += bytes;
      _pendingCellBytes += bytes;
    } else {
      _sessionWifiBytes += bytes;
      _todayWifiBytes += bytes;
      _pendingWifiBytes += bytes;
    }
    _pendingPeerId = peerId;
    revision.value++;
    if (now.difference(_lastFlushAt) >= const Duration(seconds: 10)) {
      unawaited(flush());
    }
  }

  Future<void> flush() async {
    final cell = _pendingCellBytes;
    final wifi = _pendingWifiBytes;
    final peerId = _pendingPeerId;
    if (cell <= 0 && wifi <= 0) return;
    _pendingCellBytes = 0;
    _pendingWifiBytes = 0;
    _lastFlushAt = DateTime.now();
    final db = await _ensureDb();
    if (db == null) return;
    final key = _dateKey(DateTime.now());
    try {
      await db.transaction((txn) async {
        await txn.rawInsert(
          '''
          INSERT INTO usage_daily (date, peer_id, cellular_bytes, wifi_bytes)
          VALUES (?, ?, ?, ?)
          ON CONFLICT(date, peer_id) DO UPDATE SET
            cellular_bytes = cellular_bytes + excluded.cellular_bytes,
            wifi_bytes = wifi_bytes + excluded.wifi_bytes
          ''',
          [key, peerId.isEmpty ? 'unknown' : peerId, cell, wifi],
        );
      });
    } catch (e) {
      debugPrint('IosDataUsageStore flush failed: $e');
    }
  }

  Future<(List<DailyDataUsage>, List<PeerDataUsage>)> loadHistory({
    required int days,
  }) async {
    await flush();
    final db = await _ensureDb();
    if (db == null) return (const <DailyDataUsage>[], const <PeerDataUsage>[]);
    final cutoff = _dateKey(
      DateTime.now().subtract(Duration(days: days - 1)),
    );
    final dailyRows = await db.rawQuery(
      '''
      SELECT date, COALESCE(SUM(cellular_bytes), 0) AS c, COALESCE(SUM(wifi_bytes), 0) AS w
      FROM usage_daily
      WHERE date >= ?
      GROUP BY date
      ORDER BY date DESC
      ''',
      [cutoff],
    );
    final peerRows = await db.rawQuery(
      '''
      SELECT peer_id, COALESCE(SUM(cellular_bytes), 0) AS c, COALESCE(SUM(wifi_bytes), 0) AS w
      FROM usage_daily
      WHERE date >= ?
      GROUP BY peer_id
      ORDER BY (c + w) DESC
      LIMIT 20
      ''',
      [cutoff],
    );
    return (
      dailyRows
          .map((r) => DailyDataUsage(
                date: r['date'].toString(),
                cellularBytes: (r['c'] as num?)?.toInt() ?? 0,
                wifiBytes: (r['w'] as num?)?.toInt() ?? 0,
              ))
          .toList(),
      peerRows
          .map((r) => PeerDataUsage(
                peerId: r['peer_id'].toString(),
                cellularBytes: (r['c'] as num?)?.toInt() ?? 0,
                wifiBytes: (r['w'] as num?)?.toInt() ?? 0,
              ))
          .toList(),
    );
  }
}

class IosDataUsageHistoryPage extends StatefulWidget {
  const IosDataUsageHistoryPage({super.key});

  @override
  State<IosDataUsageHistoryPage> createState() =>
      _IosDataUsageHistoryPageState();
}

class _IosDataUsageHistoryPageState extends State<IosDataUsageHistoryPage> {
  int _days = 7;
  bool _loading = true;
  List<DailyDataUsage> _daily = const [];
  List<PeerDataUsage> _peers = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final (daily, peers) =
        await IosDataUsageStore.instance.loadHistory(days: _days);
    if (!mounted) return;
    setState(() {
      _daily = daily;
      _peers = peers;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final totalCell =
        _daily.fold<int>(0, (sum, item) => sum + item.cellularBytes);
    final totalWifi = _daily.fold<int>(0, (sum, item) => sum + item.wifiBytes);
    final maxDaily = _daily.fold<int>(
        1, (m, item) => item.totalBytes > m ? item.totalBytes : m);

    return Scaffold(
      appBar: AppBar(
        title: const Text('流量统计与历史'),
        centerTitle: true,
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Row(
                  children: [
                    _summaryCard(
                      '蜂窝（近$_days天）',
                      IosDataUsageStore.formatBytes(totalCell),
                      Colors.orangeAccent,
                    ),
                    const SizedBox(width: 12),
                    _summaryCard(
                      'Wi-Fi（近$_days天）',
                      IosDataUsageStore.formatBytes(totalWifi),
                      Colors.blueAccent,
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 7, label: Text('最近 7 天')),
                    ButtonSegment(value: 30, label: Text('最近 30 天')),
                  ],
                  selected: {_days},
                  onSelectionChanged: (v) {
                    setState(() => _days = v.first);
                    _load();
                  },
                ),
                const SizedBox(height: 18),
                Text(
                  '按日统计（估算入站视频流量）',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
                if (_daily.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 20),
                    child: Center(child: Text('暂无记录')),
                  )
                else
                  ..._daily.map((d) => Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Theme.of(context).cardColor,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(d.date,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.w600)),
                                Text(
                                  '蜂窝 ${IosDataUsageStore.formatBytes(d.cellularBytes)} · Wi-Fi ${IosDataUsageStore.formatBytes(d.wifiBytes)}',
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: LinearProgressIndicator(
                                value: d.totalBytes / maxDaily,
                                minHeight: 5,
                              ),
                            ),
                          ],
                        ),
                      )),
                const SizedBox(height: 16),
                Text(
                  '按主机统计',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 8),
                ..._peers.map((item) => Card(
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                      child: ListTile(
                        dense: true,
                        leading: const Icon(Icons.computer_rounded),
                        title: Text(item.peerId),
                        subtitle: Text(
                          '蜂窝 ${IosDataUsageStore.formatBytes(item.cellularBytes)} · Wi-Fi ${IosDataUsageStore.formatBytes(item.wifiBytes)}',
                        ),
                      ),
                    )),
              ],
            ),
    );
  }

  Widget _summaryCard(String label, String value, Color accent) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Theme.of(context).cardColor,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: accent.withOpacity(0.28), width: 0.8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(fontSize: 12, color: accent)),
            const SizedBox(height: 4),
            Text(
              value,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
          ],
        ),
      ),
    );
  }
}
