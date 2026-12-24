import 'dart:async';
import 'dart:io';

import 'package:bluebubbles/database/database.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/ui/ui_helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:telephony_plus/telephony_plus.dart' as telephony;
import 'package:telephony_plus/src/models/attachment.dart' as telephony_att;

final localSms = LocalSmsService();

class LocalSmsService with WidgetsBindingObserver {
  final _telephony = telephony.TelephonyPlus();
  static final _phoneNumber = RegExp(r'^\+?[0-9]+$');

  bool _started = false;
  StreamSubscription<void>? _changes;
  Timer? _debounce;
  DateTime? _lastQueryAt;
  Future<void> _sync = Future.value();

  bool get available => !kIsWeb && Platform.isAndroid;

  Future<void> start() async {
    if (!available || ls.isBubble) return;
    if (!_started) {
      _started = true;
      WidgetsBinding.instance.addObserver(this);
    }
    await _refresh(full: true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refresh(full: true));
    }
  }

  Future<bool> _hasPermission({bool forSending = false}) async =>
      await mcs.invokeMethod(forSending ? 'can-send-local-sms' : 'can-read-local-sms') == true;

  Future<bool> ensureAccess({bool forSending = false}) async {
    if (!available) return false;
    final alreadyGranted = await _hasPermission(forSending: forSending);
    if (!alreadyGranted) {
      // The permission plugin returns one status for SMS, MMS and WAP together.
      await _telephony.requestPermissions();
      if (!await _hasPermission(forSending: forSending)) return false;
    }
    if (forSending) return true;
    if (!_started && !ls.isBubble) {
      await start();
    } else if (!alreadyGranted || _lastQueryAt == null) {
      await _refresh(full: true);
    }
    return true;
  }

  Future<Chat> startConversation(String address, {bool allowExistingSender = false}) async {
    if (!await ensureAccess()) {
      throw StateError('Allow SMS permission to send messages and read SMS history.');
    }
    final normalized = (await _telephony.normalizeSmsAddress(address)).trim();
    Chat? chat;
    if (_phoneNumber.hasMatch(normalized)) {
      chat = _chatForAddress(normalized);
    } else if (allowExistingSender) {
      // Notifications from alphanumeric senders open their read-only history.
      await _refresh();
      chat = Chat.findOne(guid: _guidForAddress(normalized));
    }
    if (chat == null) throw ArgumentError('SMS requires one phone number.');
    if (chat.dateDeleted != null) {
      chat.dateDeleted = null;
      chat.save(updateDateDeleted: true);
    }
    await _showChat(chat);
    return chat;
  }

  Future<Chat> startGroupConversation(List<String> rawAddresses) async {
    if (!await ensureAccess()) {
      throw StateError('Allow SMS permission to send messages and read SMS history.');
    }
    final normalized = <String>[];
    for (final raw in rawAddresses) {
      final n = (await _telephony.normalizeSmsAddress(raw)).trim();
      if (_phoneNumber.hasMatch(n) && !normalized.contains(n)) {
        normalized.add(n);
      }
    }
    if (normalized.isEmpty) throw ArgumentError('SMS requires at least one phone number.');
    final chat = normalized.length == 1 ? _chatForAddress(normalized.single) : _chatForAddresses(normalized);
    if (chat.dateDeleted != null) {
      chat.dateDeleted = null;
      chat.save(updateDateDeleted: true);
    }
    await _showChat(chat);
    return chat;
  }

  Future<void> send(Chat chat, String text, {List<PlatformFile> attachments = const []}) async {
    if (!chat.isLocalSms || chat.participants.isEmpty || (text.trim().isEmpty && attachments.isEmpty)) {
      throw ArgumentError('SMS requires text or attachments and at least one phone number.');
    }
    final addresses = chat.participants.map((p) => p.address).toList();
    if (addresses.any((a) => !_phoneNumber.hasMatch(a))) {
      throw ArgumentError('One or more recipients cannot receive SMS/MMS replies.');
    }
    final address = addresses.first;
    if (!await ensureAccess(forSending: true)) {
      throw StateError('Allow SMS permission to send messages.');
    }
    if (attachments.isNotEmpty || addresses.length > 1) {
      final mmsAttachments = <telephony_att.Attachment>[];
      for (final file in attachments) {
        final bytes = file.bytes ?? (file.path != null ? await File(file.path!).readAsBytes() : null);
        if (bytes == null || bytes.isEmpty) continue;
        final lower = file.name.toLowerCase();
        final mime = lower.endsWith('.png')
            ? 'image/png'
            : lower.endsWith('.gif')
                ? 'image/gif'
                : lower.endsWith('.webp')
                    ? 'image/webp'
                    : lower.endsWith('.mp4')
                        ? 'video/mp4'
                        : 'image/jpeg';
        mmsAttachments.add(telephony_att.Attachment(bytes: bytes, mimeType: mime, filename: file.name));
      }
      final status = await _telephony.sendMMS(
        addresses: addresses,
        message: text.trim().isEmpty ? null : text,
        attachments: mmsAttachments,
      );
      if (status != -1 && status != 0) {
        if (status == 99999999) {
          throw StateError('Android did not confirm the MMS send. Check the conversation before retrying.');
        }
        throw StateError('Android could not send the MMS (status $status).');
      }
      final now = DateTime.now();
      final msgGuid = 'local-sms-mms-out:${now.millisecondsSinceEpoch}';
      final body = text.trim();
      final (savedChat, savedMsg) = Database.runInTransaction(TxMode.write, () {
        final msg = Message(
          guid: msgGuid,
          dateCreated: now,
          isFromMe: true,
          hasAttachments: mmsAttachments.isNotEmpty,
          text: body.isEmpty ? null : body,
          attributedBody: body.isEmpty ? [] : [AttributedBody.raw(body)],
        );
        msg.chat.target = chat;
        Database.messages.put(msg);

        final savedAttachments = <Attachment>[];
        for (var i = 0; i < mmsAttachments.length; i++) {
          final item = mmsAttachments[i];
          final att = Attachment(
            guid: '$msgGuid:$i',
            mimeType: item.mimeType,
            transferName: item.filename,
            totalBytes: item.bytes.length,
            isOutgoing: true,
            bytes: item.bytes,
          );
          att.save(msg);
          savedAttachments.add(att);
          final outFile = File(att.path);
          outFile.parent.createSync(recursive: true);
          outFile.writeAsBytesSync(item.bytes);
        }
        msg.attachments = savedAttachments;

        chat.latestMessage = msg;
        chat.dateDeleted = null;
        chat.save(updateDateDeleted: true);
        return (chat, msg);
      });
      await _showChat(savedChat);
return;
    }
    final status = await _telephony.sendSMS(
      address: address,
      message: text,
      onHistorySaveFailed: () => showSnackbar('SMS sent', 'Android could not update this conversationâ€™s sent history.'),
    );
    if (status != -1) {
      if (status == 99999999) {
        throw StateError('Android did not confirm the SMS send. Check the conversation before retrying.');
      }
      throw StateError('Android could not send the SMS (status $status).');
    }
    await _refresh();
  }

  Future<void> markRead(Message through) => _updateRead(through);

  Future<void> markMessageRead(Message message, {required bool read}) => _updateRead(message, messageRead: read);

  Future<void> _updateRead(Message message, {bool? messageRead}) async {
    const prefix = 'local-sms-message:';
    final guid = message.guid;
    if (!available || guid == null || !guid.startsWith(prefix)) return;
    final id = int.tryParse(guid.substring(prefix.length));
    if (id == null) return;
    try {
      await mcs.invokeMethod('mark-local-sms-read', {'id': id, if (messageRead != null) 'read': messageRead});
    } catch (error, stack) {
      Logger.warn('Could not update Android SMS read state', error: error, trace: stack);
    }
  }

  bool _isVisible(Chat chat) =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed && cm.isChatActive(chat.guid);

  Future<void> _refresh({bool full = false}) {
    _sync = _sync.then((_) async {
      if (!await _hasPermission()) {
        await _changes?.cancel();
        _changes = null;
        _lastQueryAt = null;
        return;
      }

      _changes ??= _telephony.smsChanges.listen((_) {
        _debounce?.cancel();
        _debounce = Timer(const Duration(milliseconds: 250), () => unawaited(_refresh()));
      }, onError: (Object error, StackTrace stack) {
        Logger.warn('Could not watch Android SMS changes', error: error, trace: stack);
      });

      final queriedAt = DateTime.now();
      // A row already in the provider can change from outbox to sent.
      final since = full ? null : _lastQueryAt?.subtract(const Duration(minutes: 5));
      final rows = await _telephony.querySmsMessages(since: since);
      await _import(rows);
      await _importMms(notify: !full, since: full ? null : _lastQueryAt?.subtract(const Duration(minutes: 2)));
      _lastQueryAt = queriedAt;

      if (full) {
        await _restoreListMembership();
      }
    }).catchError((Object error, StackTrace stack) {
      Logger.warn('Could not read Android SMS history', error: error, trace: stack);
    });
    return _sync;
  }

  String _guidForAddress(String address) => '${Chat.localSmsGuidPrefix}${Uri.encodeComponent(address)}';

  int _localHandleRowId(String address) {
    var hash = 0x811c9dc5;
    for (final unit in address.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return -((hash & 0x3fffffff) + 1);
  }

  Handle _localHandle(String address) {
    final rowId = _localHandleRowId(address);
    final existing = Handle.findOne(originalROWID: rowId);
    if (existing != null) return existing;
    return Handle(address: address, service: 'SMS', originalROWID: rowId).save();
  }

  Chat _chatForAddress(String address) {
    final guid = _guidForAddress(address);
    return Chat.findOne(guid: guid) ??
        Chat(
          guid: guid,
          participants: [_localHandle(address)],
        ).save();
  }

  String _normalizeMmsAddr(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('+')) return trimmed;
    final digits = trimmed.replaceAll(RegExp(r'\D'), '');
    if (digits.length == 10) return '+1$digits';
    if (digits.length == 11 && digits.startsWith('1')) return '+$digits';
    return trimmed;
  }

  Chat _chatForAddresses(List<String> addresses) {
    final sorted = addresses.map(_normalizeMmsAddr).toSet().toList()..sort();
    if (sorted.length == 1) return _chatForAddress(sorted.single);
    final guid = '${Chat.localSmsGuidPrefix}group:${Uri.encodeComponent(sorted.join(','))}';
    return Chat.findOne(guid: guid) ??
        Chat(
          guid: guid,
          participants: sorted.map(_localHandle).toList(),
        ).save();
  }



  Future<void> _showChat(Chat chat) async {
    if (chat.dateDeleted == null && !chats.updateChat(chat, shouldSort: true)) {
      await chats.addChat(chat);
    }
  }

  Future<void> _restoreListMembership() async {
    final query = Database.chats
        .query(Chat_.guid.startsWith(Chat.localSmsGuidPrefix).and(Chat_.dateDeleted.isNull()))
        .build();
    try {
      final listed = chats.chats.map((chat) => chat.guid).toSet();
      // The main chat loader can replace the displayed list during startup.
      for (final chat in query.find()) {
        if (!listed.contains(chat.guid)) {
          await _showChat(chat);
        }
      }
    } finally {
      query.close();
    }
  }

  Future<void> _import(List<telephony.SmsMessage> rows) async {
    const batchSize = 500;
    for (var offset = 0; offset < rows.length; offset += batchSize) {
      final group = rows.skip(offset).take(batchSize);
      final changed = Database.runInTransaction(TxMode.write, () {
        final candidates = <String, telephony.SmsMessage>{
          for (final row in group)
            if ((row.normalizedAddress ?? '').isNotEmpty && row.body != null && row.date != null)
              'local-sms-message:${row.id}': row,
        };
        if (candidates.isEmpty) return <Chat>[];

        final query = Database.messages.query(Message_.guid.oneOf(candidates.keys.toList())).build();
        try {
          for (final existing in query.find()) {
            candidates.remove(existing.guid);
          }
        } finally {
          query.close();
        }

        final byAddress = <String, List<Message>>{};
        final unreadByAddress = <String, bool>{};
        for (final entry in candidates.entries) {
          final row = entry.value;
          final address = row.normalizedAddress!;
          final fromMe = row.type == telephony.MessageType.sent;
          final body = row.body!;
          byAddress.putIfAbsent(address, () => []).add(
                Message(
                  guid: entry.key,
                  dateCreated: row.date,
                  isFromMe: fromMe,
                  text: body,
                  attributedBody: [AttributedBody.raw(body)],
                ),
              );
          unreadByAddress[address] = !fromMe && !row.read;
        }

        final changed = <Chat>[];
        for (final entry in byAddress.entries) {
          final chat = _chatForAddress(entry.key);
          final previous = chat.latestMessage;
          final newest = entry.value.last;
          final isNewest = !newest.dateCreated!.isBefore(previous.dateCreated!);
          for (final message in entry.value) {
            message.chat.target = chat;
          }
          Database.messages.putMany(entry.value);
          final visible = _isVisible(chat);
          final newerMessages = entry.value.where((m) => !m.dateCreated!.isBefore(previous.dateCreated!));
          final updateUnread = isNewest && (visible || !chat.keepsLocalReadMark(newerMessages));
          if (isNewest) {
            chat.latestMessage = newest;
            if (updateUnread) chat.hasUnreadMessage = unreadByAddress[entry.key]! && !visible;
            chat.dateDeleted = null;
          }
          chat.save(updateHasUnreadMessage: updateUnread, updateDateDeleted: isNewest);
          changed.add(chat);
        }
        return changed;
      });

      for (final chat in changed) {
        await _showChat(chat);
        if (_isVisible(chat)) await markRead(chat.latestMessage);
      }
    }
  }

  Future<void> _importMms({bool notify = false, DateTime? since}) async {
    final messages = await _telephony.queryMessages(getMmsData: true, getMmsAddress: true, mmsOnly: true, since: since);
    final mmsRows = messages.whereType<telephony.MmsMessage>().toList();
    if (mmsRows.isEmpty) return;

    final changed = Database.runInTransaction(TxMode.write, () {
      final candidates = <String, telephony.MmsMessage>{
        for (final row in mmsRows)
          if (row.id != null && row.date != null) 'local-sms-mms:${row.id}': row,
      };
      if (candidates.isEmpty) return <(Chat, Message)>[];

      final query = Database.messages.query(Message_.guid.oneOf(candidates.keys.toList())).build();
      try {
        final toBackfill = <Message>[];
        for (final existing in query.find()) {
          final row = candidates.remove(existing.guid);
          if (row != null && !(existing.isFromMe ?? false) && (existing.handleId == null || existing.handleId == 0)) {
            final rawSender = (row.address ?? '').trim();
            if (rawSender.isNotEmpty) {
              final h = _localHandle(_normalizeMmsAddr(rawSender));
              existing.handle = h;
              existing.handleId = h.originalROWID;
              toBackfill.add(existing);
            }
          }
        }
        if (toBackfill.isNotEmpty) {
          Database.messages.putMany(toBackfill);
        }
      } finally {
        query.close();
      }

      final byKey = <String, List<Message>>{};
      final participantsByKey = <String, List<String>>{};
      final senderByMsg = <Message, String>{};
      final unreadByKey = <String, bool>{};
      final pendingParts = <Message, List<telephony.MmsData>>{};

      for (final entry in candidates.entries) {
        final row = entry.value;
        final rawList = row.addresses.isNotEmpty
            ? row.addresses
            : ((row.address ?? '').trim().isNotEmpty ? [row.address!.trim()] : <String>[]);
        if (rawList.isEmpty) continue;
        final participants = rawList.map(_normalizeMmsAddr).toSet().toList()..sort();
        final key = participants.join(',');
        participantsByKey[key] = participants;
        final fromMe = row.type == telephony.MessageType.sent;
        final senderAddr = (row.address ?? '').trim().isNotEmpty ? _normalizeMmsAddr(row.address!) : participants.first;
        final textParts = row.data
            .where((part) => (part.contentType ?? '').startsWith('text/') && (part.text ?? '').isNotEmpty)
            .map((part) => part.text!.trim())
            .join('\n');
        final body = textParts.isNotEmpty ? textParts : (row.subject ?? '');
        final mediaParts = row.data
            .where((part) => !(part.contentType ?? '').startsWith('text/') && part.contentLocation != null)
            .toList();
        final msg = Message(
          guid: entry.key,
          dateCreated: row.date,
          isFromMe: fromMe,
          hasAttachments: mediaParts.isNotEmpty,
          text: body.isEmpty ? null : body,
          attributedBody: body.isEmpty ? [] : [AttributedBody.raw(body)],
        );
        if (!fromMe) senderByMsg[msg] = senderAddr;
        byKey.putIfAbsent(key, () => []).add(msg);
        unreadByKey[key] = !fromMe && !row.read;
        pendingParts[msg] = mediaParts;
      }

      final changed = <(Chat, Message)>[];
      for (final entry in byKey.entries) {
        final chat = _chatForAddresses(participantsByKey[entry.key]!);
        final previous = chat.latestMessage;
        final newest = entry.value.last;
        final isNewest = previous.dateCreated == null || !newest.dateCreated!.isBefore(previous.dateCreated!);
        for (final message in entry.value) {
          message.chat.target = chat;
          final senderAddr = senderByMsg[message];
          if (senderAddr != null) {
            final h = _localHandle(senderAddr);
            message.handle = h;
            message.handleId = h.originalROWID;
          }
        }
        Database.messages.putMany(entry.value);

        for (final message in entry.value) {
          final parts = pendingParts[message] ?? const [];
          for (var i = 0; i < parts.length; i++) {
            final part = parts[i];
            final srcFile = File(part.contentLocation!);
            if (!srcFile.existsSync()) continue;
            final bytes = srcFile.readAsBytesSync();
            final ct = part.contentType ?? 'application/octet-stream';
            final ext = ct.contains('jpeg') || ct.contains('jpg') ? 'jpg' : (ct.split('/').lastOrNull ?? 'bin');
            final att = Attachment(
              guid: '${message.guid}:$i',
              mimeType: ct,
              transferName: 'mms_${(message.guid ?? '').split(':').last}_$i.$ext',
              totalBytes: bytes.length,
              isOutgoing: message.isFromMe ?? false,
              bytes: bytes,
            );
            att.save(message);
            final outFile = File(att.path);
            outFile.parent.createSync(recursive: true);
            outFile.writeAsBytesSync(bytes);
          }
        }

        final visible = _isVisible(chat);
        final newerMessages = entry.value.where((m) => previous.dateCreated == null || !m.dateCreated!.isBefore(previous.dateCreated!));
        final updateUnread = isNewest && (visible || !chat.keepsLocalReadMark(newerMessages));
        if (isNewest) {
          chat.latestMessage = newest;
          if (updateUnread) chat.hasUnreadMessage = unreadByKey[entry.key]! && !visible;
          chat.dateDeleted = null;
        }
        chat.save(updateHasUnreadMessage: updateUnread, updateDateDeleted: isNewest);
        changed.add((chat, newest));
      }
      return changed;
    });

    for (final (chat, newest) in changed) {
      await _showChat(chat);
      if (_isVisible(chat)) await markRead(chat.latestMessage);
    }
  }
}






















