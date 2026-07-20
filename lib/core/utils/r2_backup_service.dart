import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import '../database/database_helper.dart';

/// Handles daily automatic and manual DB backup uploads to Cloudflare R2.
///
/// Scheduling logic (no native scheduler needed):
///   • On every app open / foreground resume, call [checkAndRunScheduledBackup].
///   • It runs a backup if all of these are true:
///       1. R2 credentials are configured.
///       2. No backup has been completed today.
///       3. The current local time is 17:00 (5 PM) or later.
///   • This "catch-up" design means even if the device was off at 5 PM, the
///     backup will execute the next time the app is opened that same day after
///     5 PM — or on the next app open if the day has already rolled over.
class R2BackupService {
  R2BackupService._();
  static final R2BackupService instance = R2BackupService._();

  // ── Settings keys ──────────────────────────────────────────────────────────
  static const String keyLastBackupDate   = 'r2_last_backup_date';
  static const String keyLastBackupTime   = 'r2_last_backup_time';
  static const String keyAutoBackup       = 'r2_auto_backup_enabled';

  /// Default backup filename stored in R2 (overwritten daily).
  static const String backupFileName = 'javillo_pos_backup.db';

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Call this on every app resume / login.
  /// Returns a result map: { 'ran': bool, 'success': bool, 'message': String }
  Future<Map<String, dynamic>> checkAndRunScheduledBackup() async {
    // Check if auto-backup is enabled (default true if not set)
    final autoVal = await DatabaseHelper.instance.getSetting(keyAutoBackup);
    if (autoVal == 'false') {
      return {'ran': false, 'success': false, 'message': 'Auto-backup is disabled.'};
    }

    // Check credentials
    final configured = await _isConfigured();
    if (!configured) {
      return {'ran': false, 'success': false, 'message': 'R2 not configured.'};
    }

    // Check: has today's backup already run?
    final today = _todayString();
    final lastDate = await DatabaseHelper.instance.getSetting(keyLastBackupDate);
    if (lastDate == today) {
      return {'ran': false, 'success': true, 'message': 'Backup already completed today.'};
    }

    // Check: is it 5 PM or later?
    final now = DateTime.now();
    if (now.hour < 17) {
      return {
        'ran': false,
        'success': false,
        'message': 'Scheduled backup runs at or after 5:00 PM. '
            'Current time: ${now.hour.toString().padLeft(2, '0')}:'
            '${now.minute.toString().padLeft(2, '0')}.',
      };
    }

    // All conditions met — run backup
    return _runBackup(isManual: false);
  }

  /// Manual backup — always runs immediately regardless of time or last date.
  Future<Map<String, dynamic>> runManualBackup() {
    return _runBackup(isManual: true);
  }

  // ── Internal ───────────────────────────────────────────────────────────────

  Future<bool> _isConfigured() async {
    final accountId  = await DatabaseHelper.instance.getSetting('r2_account_id');
    final accessKey  = await DatabaseHelper.instance.getSetting('r2_access_key_id');
    final secretKey  = await DatabaseHelper.instance.getSetting('r2_secret_access_key');
    return accountId  != null && accountId.trim().isNotEmpty &&
           accessKey  != null && accessKey.trim().isNotEmpty &&
           secretKey  != null && secretKey.trim().isNotEmpty;
  }

  String _todayString() {
    final now = DateTime.now();
    return '${now.year}-'
        '${now.month.toString().padLeft(2, '0')}-'
        '${now.day.toString().padLeft(2, '0')}';
  }

  Future<Map<String, dynamic>> _runBackup({required bool isManual}) async {
    try {
      // ── Fetch credentials ────────────────────────────────────────────────────
      final accountId = (await DatabaseHelper.instance.getSetting('r2_account_id'))?.trim() ?? '';
      final accessKey = (await DatabaseHelper.instance.getSetting('r2_access_key_id'))?.trim() ?? '';
      final secretKey = (await DatabaseHelper.instance.getSetting('r2_secret_access_key'))?.trim() ?? '';

      final bucketVal = await DatabaseHelper.instance.getSetting('r2_bucket_name');
      final bucket    = (bucketVal != null && bucketVal.trim().isNotEmpty)
          ? bucketVal.trim()
          : 'javillopos';

      if (accountId.isEmpty || accessKey.isEmpty || secretKey.isEmpty) {
        return {'ran': true, 'success': false, 'message': 'R2 credentials are not configured.'};
      }

      // ── Read local database ──────────────────────────────────────────────────
      final dbPath       = await getDatabasesPath();
      final sourceFile   = File(p.join(dbPath, 'javillo_pos.db'));

      if (!await sourceFile.exists()) {
        return {'ran': true, 'success': false, 'message': 'Local database file not found.'};
      }

      final fileBytes     = await sourceFile.readAsBytes();
      final contentLength = fileBytes.length;
      final sizeKb        = (contentLength / 1024).toStringAsFixed(1);

      // ── Build timestamp for this run (local PH time) ─────────────────────────
      final localNow   = DateTime.now();
      final tsDate     = '${localNow.year}'
                        '${localNow.month.toString().padLeft(2, '0')}'
                        '${localNow.day.toString().padLeft(2, '0')}';
      final tsTime     = '${localNow.hour.toString().padLeft(2, '0')}'
                        '${localNow.minute.toString().padLeft(2, '0')}'
                        '${localNow.second.toString().padLeft(2, '0')}';

      // Object keys (R2 uses "/" as folder separator via key prefix)
      //  • Root "latest" — always overwritten
      final latestKey  = '$bucket/javillo_pos_latest.db';
      //  • Timestamped archive inside backups/ folder
      final archiveKey = '$bucket/backups/javillo_pos_${tsDate}_$tsTime.db';

      // ── Upload latest ────────────────────────────────────────────────────────
      final latestResult = await _putToR2(
        accountId : accountId,
        accessKey : accessKey,
        secretKey : secretKey,
        objectKey : '/$latestKey',
        fileBytes : fileBytes,
      );
      if (!latestResult) {
        return {'ran': true, 'success': false, 'message': 'Failed to upload latest backup to R2.'};
      }

      // ── Upload timestamped archive ───────────────────────────────────────────
      final archiveResult = await _putToR2(
        accountId : accountId,
        accessKey : accessKey,
        secretKey : secretKey,
        objectKey : '/$archiveKey',
        fileBytes : fileBytes,
      );
      if (!archiveResult) {
        return {
          'ran': true,
          'success': false,
          'message': 'Latest uploaded but archive copy failed.',
        };
      }

      // ── Persist state ────────────────────────────────────────────────────────
      final today  = _todayString();
      final nowStr = localNow.toIso8601String();
      await DatabaseHelper.instance.setSetting(keyLastBackupDate, today);
      await DatabaseHelper.instance.setSetting(keyLastBackupTime, nowStr);

      await DatabaseHelper.instance.logAction(
        'R2_BACKUP',
        details: '${isManual ? 'Manual' : 'Scheduled'} backup → '
            '$latestKey + backups/javillo_pos_${tsDate}_$tsTime.db ($sizeKb KB)',
      );

      return {
        'ran'    : true,
        'success': true,
        'message': '${isManual ? 'Manual' : 'Scheduled'} backup done! '
            '($sizeKb KB → latest + backups/javillo_pos_${tsDate}_$tsTime.db)',
      };
    } catch (e) {
      return {'ran': true, 'success': false, 'message': 'Backup failed: $e'};
    }
  }

  /// Performs a single SigV4-signed PUT upload to Cloudflare R2.
  /// [objectKey] must start with "/" e.g. "/bucketname/path/to/file.db"
  /// Returns true on HTTP 200/204, false otherwise.
  Future<bool> _putToR2({
    required String accountId,
    required String accessKey,
    required String secretKey,
    required String objectKey,   // e.g. "/javillopos/backups/javillo_pos_20260720_170000.db"
    required List<int> fileBytes,
  }) async {
    final host          = '$accountId.r2.cloudflarestorage.com';
    final contentLength = fileBytes.length;
    const contentType   = 'application/x-sqlite3';

    // AWS date strings (UTC)
    final utcNow    = DateTime.now().toUtc();
    final dateStr   = '${utcNow.year}'
                     '${utcNow.month.toString().padLeft(2, '0')}'
                     '${utcNow.day.toString().padLeft(2, '0')}'
                     'T'
                     '${utcNow.hour.toString().padLeft(2, '0')}'
                     '${utcNow.minute.toString().padLeft(2, '0')}'
                     '${utcNow.second.toString().padLeft(2, '0')}'
                     'Z';
    final dateShort = dateStr.substring(0, 8);

    final payloadHash = sha256.convert(fileBytes).toString();

    final canonicalHeaders =
        'content-length:$contentLength\n'
        'content-type:$contentType\n'
        'host:$host\n'
        'x-amz-content-sha256:$payloadHash\n'
        'x-amz-date:$dateStr\n';
    const signedHeaders =
        'content-length;content-type;host;x-amz-content-sha256;x-amz-date';

    final canonicalRequest = [
      'PUT',
      objectKey,
      '',
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].join('\n');

    final canonicalHash = sha256.convert(utf8.encode(canonicalRequest)).toString();

    const region    = 'auto';
    const service   = 's3';
    final credScope = '$dateShort/$region/$service/aws4_request';

    final stringToSign = [
      'AWS4-HMAC-SHA256',
      dateStr,
      credScope,
      canonicalHash,
    ].join('\n');

    List<int> hmac(List<int> key, List<int> data) =>
        Hmac(sha256, key).convert(data).bytes;

    final kDate    = hmac(utf8.encode('AWS4$secretKey'), utf8.encode(dateShort));
    final kRegion  = hmac(kDate, utf8.encode(region));
    final kService = hmac(kRegion, utf8.encode(service));
    final kSigning = hmac(kService, utf8.encode('aws4_request'));
    final sig      = hmac(kSigning, utf8.encode(stringToSign))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join('');

    final authHeader =
        'AWS4-HMAC-SHA256 Credential=$accessKey/$credScope, '
        'SignedHeaders=$signedHeaders, Signature=$sig';

    final response = await http.put(
      Uri.parse('https://$host$objectKey'),
      headers: {
        'Host'                : host,
        'Content-Type'        : contentType,
        'Content-Length'      : '$contentLength',
        'X-Amz-Date'          : dateStr,
        'X-Amz-Content-Sha256': payloadHash,
        'Authorization'       : authHeader,
      },
      body: fileBytes,
    ).timeout(const Duration(seconds: 60));

    return response.statusCode == 200 || response.statusCode == 204;
  }
}

