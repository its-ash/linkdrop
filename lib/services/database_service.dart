import 'dart:async';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/download_item.dart';

class DatabaseService {
  DatabaseService._();

  static final DatabaseService instance = DatabaseService._();

  static const int schemaVersion = 2;

  Future<Database>? _dbFuture;
  Future<void> _writeChain = Future<void>.value();

  Future<Database> get _database => _dbFuture ??= _open();

  Future<Database> _open() async {
    final dbPath = await getDatabasesPath();
    final path = p.join(dbPath, 'linkdrop.db');
    return openDatabase(
      path,
      version: schemaVersion,
      onCreate: (db, version) => db.execute('''
        CREATE TABLE downloads (
          id TEXT PRIMARY KEY,
          url TEXT NOT NULL,
          fileName TEXT NOT NULL,
          filePath TEXT NOT NULL,
          status TEXT NOT NULL,
          createdAt TEXT NOT NULL,
          mimeType TEXT,
          totalBytes INTEGER NOT NULL DEFAULT 0,
          receivedBytes INTEGER NOT NULL DEFAULT 0,
          errorMessage TEXT,
          platform TEXT,
          title TEXT,
          thumbnailUrl TEXT,
          qualityLabel TEXT,
          resolvedUrl TEXT,
          audioUrl TEXT,
          headersJson TEXT,
          contentUri TEXT,
          isHls INTEGER NOT NULL DEFAULT 0,
          maxConnections INTEGER,
          completedAt TEXT
        )
      '''),
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          const newColumns = [
            'platform TEXT',
            'title TEXT',
            'thumbnailUrl TEXT',
            'qualityLabel TEXT',
            'resolvedUrl TEXT',
            'audioUrl TEXT',
            'headersJson TEXT',
            'contentUri TEXT',
            'isHls INTEGER NOT NULL DEFAULT 0',
            'maxConnections INTEGER',
            'completedAt TEXT',
          ];
          for (final col in newColumns) {
            try {
              await db.execute('ALTER TABLE downloads ADD COLUMN $col');
            } catch (_) {
              // Column already exists on partial migration.
            }
          }
        }
      },
    );
  }

  /// Serializes writes in exact FIFO order so out-of-order upserts/deletes
  /// can never clobber newer item state.
  Future<void> _enqueueWrite(Future<void> Function(Database db) action) {
    final next = _writeChain.then((_) async {
      final db = await _database;
      await action(db);
    });
    _writeChain = next.catchError((_) {});
    return next;
  }

  Future<void> upsert(DownloadItem item) => _enqueueWrite(
    (db) => db.insert(
      'downloads',
      item.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    ),
  );

  Future<void> delete(String id) => _enqueueWrite(
    (db) => db.delete('downloads', where: 'id = ?', whereArgs: [id]),
  );

  Future<void> deleteWhereStatus(List<DownloadStatus> statuses) {
    if (statuses.isEmpty) return Future<void>.value();
    final placeholders = List.filled(statuses.length, '?').join(', ');
    final args = statuses.map((s) => s.name).toList();
    return _enqueueWrite(
      (db) => db.delete('downloads', where: 'status IN ($placeholders)', whereArgs: args),
    );
  }

  Future<List<DownloadItem>> all() async {
    await _writeChain;
    final db = await _database;
    final rows = await db.query('downloads', orderBy: 'createdAt DESC');
    return rows.map(DownloadItem.fromMap).toList();
  }
}
