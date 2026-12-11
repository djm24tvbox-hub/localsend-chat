import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:common/model/dto/chat_message_dto.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/model/chat_message.dart';
import 'package:localsend_app/model/chat_conversation.dart';
import 'package:localsend_app/model/chat_group.dart';
import 'package:localsend_app/provider/persistence_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:uuid/uuid.dart';
import 'package:window_manager/window_manager.dart';
import 'package:windows_taskbar/windows_taskbar.dart';

final _logger = Logger('ChatProvider');
const _uuid = Uuid();

Future<void> _notifyIncomingMessage() async {
  try {
    await SystemSound.play(SystemSoundType.alert);
    if (Platform.isWindows) {
      await WindowsTaskbar.setFlashTaskbarAppIcon(
        mode: TaskbarFlashMode.all | TaskbarFlashMode.timernofg,
        timeout: const Duration(milliseconds: 500),
      );
      final isMinimized = await windowManager.isMinimized();
      if (isMinimized) {
        await windowManager.restore();
      }
      await windowManager.show();
      await windowManager.focus();
    }
  } catch (e) {
    _logger.warning('Failed to trigger notification', e);
  }
}

Future<String?> _saveIncomingFile(String? customDestination, String? fileName, String? fileData) async {
  if (fileName == null || fileData == null || fileData.isEmpty) {
    return null;
  }
  try {
    Directory? targetDir;
    if (customDestination != null && customDestination.isNotEmpty) {
      final dir = Directory(customDestination);
      if (await dir.exists()) {
        targetDir = dir;
      }
    }
    targetDir ??= await getDownloadsDirectory();
    if (targetDir == null) return null;

    var base64Str = fileData;
    if (base64Str.contains(',')) {
      base64Str = base64Str.split(',').last;
    }

    final bytes = base64Decode(base64Str);
    var filePath = '${targetDir.path}${Platform.pathSeparator}$fileName';
    var file = File(filePath);

    int counter = 1;
    final dotIndex = fileName.lastIndexOf('.');
    final nameWithoutExt = dotIndex != -1 ? fileName.substring(0, dotIndex) : fileName;
    final ext = dotIndex != -1 ? fileName.substring(dotIndex) : '';

    while (await file.exists()) {
      filePath = '${targetDir.path}${Platform.pathSeparator}$nameWithoutExt ($counter)$ext';
      file = File(filePath);
      counter++;
    }

    await file.writeAsBytes(bytes);
    _logger.info('Saved incoming chat file to: $filePath');
    return filePath;
  } catch (e) {
    _logger.warning('Failed to save incoming chat file', e);
    return null;
  }
}

final chatProvider = ReduxProvider<ChatService, List<ChatConversation>>(
  (ref) => ChatService(
    ref.read(persistenceProvider),
    () => ref.read(settingsProvider).destination,
  ),
);

final chatGroupProvider = ReduxProvider<ChatGroupService, List<ChatGroup>>(
  (ref) => ChatGroupService(
    ref.read(persistenceProvider),
    () => ref.read(settingsProvider).destination,
  ),
);

class ChatService extends ReduxNotifier<List<ChatConversation>> {
  final PersistenceService _persistence;
  final String? Function() _getDestination;
  ChatService(this._persistence, this._getDestination);

  @override
  List<ChatConversation> init() => _persistence.getChatHistory();
}

class ChatGroupService extends ReduxNotifier<List<ChatGroup>> {
  final PersistenceService _persistence;
  final String? Function() _getDestination;
  ChatGroupService(this._persistence, this._getDestination);

  @override
  List<ChatGroup> init() => _persistence.getChatGroupHistory();
}

/// Send a 1:1 chat message.
class SendChatMessageAction extends AsyncReduxAction<ChatService, List<ChatConversation>> {
  final String deviceFingerprint, deviceAlias, deviceIp, message;
  final int devicePort;
  final bool deviceHttps;
  final String? fileName, fileType;
  final int? fileSize;
  final String? fileData;

  SendChatMessageAction({
    required this.deviceFingerprint, required this.deviceAlias, required this.deviceIp,
    required this.devicePort, required this.deviceHttps, required this.message,
    this.fileName, this.fileSize, this.fileType, this.fileData,
  });

  @override
  Future<List<ChatConversation>> reduce() async {
    final conv = state.firstWhereOrNull((c) => c.deviceFingerprint == deviceFingerprint);
    final msg = ChatMessage(
      id: _uuid.v4(), message: message, isFromMe: true, timestamp: DateTime.now(),
      senderAlias: '', fileName: fileName, fileSize: fileSize, fileType: fileType,
      fileData: fileData,
    );
    final updated = <ChatConversation>[];
    if (conv != null) {
      updated.add(conv.copyWith(messages: [...conv.messages, msg], lastActivity: msg.timestamp,
        deviceAlias: deviceAlias, deviceIp: deviceIp, devicePort: devicePort, deviceHttps: deviceHttps));
    } else {
      updated.add(ChatConversation(
        deviceFingerprint: deviceFingerprint, deviceAlias: deviceAlias, deviceIp: deviceIp,
        devicePort: devicePort, deviceHttps: deviceHttps, messages: [msg], lastActivity: msg.timestamp));
    }
    for (final c in state) { if (c.deviceFingerprint != deviceFingerprint) updated.add(c); }
    final result = List<ChatConversation>.unmodifiable(updated);
    notifier._persistence.setChatHistory(result); // ignore: discarded_futures
    return result;
  }
}

/// Receive a chat message (1:1 or group).
class ReceiveChatMessageAction extends AsyncReduxAction<ChatService, List<ChatConversation>> {
  final ChatMessageDto dto;
  final String senderIp;

  ReceiveChatMessageAction({required this.dto, required this.senderIp});

  @override
  Future<List<ChatConversation>> reduce() async {
    if (dto.groupId != null) {
      return state;
    }

    final savedPath = await _saveIncomingFile(notifier._getDestination(), dto.fileName, dto.fileData);

    final conv = state.firstWhereOrNull((c) => c.deviceFingerprint == dto.senderFingerprint);
    final msg = ChatMessage(
      id: _uuid.v4(), message: dto.message, isFromMe: false,
      timestamp: DateTime.fromMillisecondsSinceEpoch(dto.timestamp),
      senderAlias: dto.senderAlias, fileName: dto.fileName, fileSize: dto.fileSize,
      fileType: dto.fileType, fileData: dto.fileData,
      filePath: savedPath, fileDownloaded: savedPath != null,
    );
    final updated = <ChatConversation>[];
    if (conv != null) {
      updated.add(conv.copyWith(messages: [...conv.messages, msg], lastActivity: msg.timestamp, deviceAlias: dto.senderAlias, deviceIp: senderIp));
    } else {
      updated.add(ChatConversation(
        deviceFingerprint: dto.senderFingerprint, deviceAlias: dto.senderAlias, deviceIp: senderIp,
        devicePort: 53317, deviceHttps: false, messages: [msg], lastActivity: msg.timestamp));
    }
    for (final c in state) { if (c.deviceFingerprint != dto.senderFingerprint) updated.add(c); }
    final result = List<ChatConversation>.unmodifiable(updated);
    await notifier._persistence.setChatHistory(result);
    await _notifyIncomingMessage();
    return result;
  }
}

class DeleteConversationAction extends AsyncReduxAction<ChatService, List<ChatConversation>> {
  final String deviceFingerprint;
  DeleteConversationAction(this.deviceFingerprint);
  @override
  Future<List<ChatConversation>> reduce() async {
    final updated = state.where((c) => c.deviceFingerprint != deviceFingerprint).toList();
    await notifier._persistence.setChatHistory(updated);
    return updated;
  }
}

// ---- Group Chat Actions ----

class CreateGroupAction extends AsyncReduxAction<ChatGroupService, List<ChatGroup>> {
  final String name;
  final String adminFingerprint;
  final String adminAlias;
  final String adminIp;
  final int adminPort;
  final bool adminHttps;
  final List<ChatGroupMember> members;

  CreateGroupAction({
    required this.name, required this.adminFingerprint, required this.adminAlias,
    required this.adminIp, required this.adminPort, required this.adminHttps,
    required this.members,
  });

  @override
  Future<List<ChatGroup>> reduce() async {
    final group = ChatGroup(
      id: _uuid.v4(), name: name, adminFingerprint: adminFingerprint,
      members: members, messages: const [], createdAt: DateTime.now(), lastActivity: DateTime.now(),
    );
    final updated = [...state, group];
    await notifier._persistence.setChatGroupHistory(updated);
    return updated;
  }
}

class SendGroupMessageAction extends AsyncReduxAction<ChatGroupService, List<ChatGroup>> {
  final String groupId, message;
  final String? fileName, fileType;
  final int? fileSize;
  final String? fileData;

  SendGroupMessageAction({
    required this.groupId, required this.message,
    this.fileName, this.fileSize, this.fileType, this.fileData,
  });

  @override
  Future<List<ChatGroup>> reduce() async {
    final idx = state.indexWhere((g) => g.id == groupId);
    if (idx == -1) return state;

    final msg = ChatMessage(
      id: _uuid.v4(), message: message, isFromMe: true, timestamp: DateTime.now(),
      senderAlias: '', groupId: groupId,
      fileName: fileName, fileSize: fileSize, fileType: fileType, fileData: fileData,
    );

    final updated = List<ChatGroup>.from(state);
    updated[idx] = updated[idx].copyWith(
      messages: [...updated[idx].messages, msg],
      lastActivity: msg.timestamp,
    );
    await notifier._persistence.setChatGroupHistory(updated);
    return updated;
  }
}

class ReceiveGroupMessageAction extends AsyncReduxAction<ChatGroupService, List<ChatGroup>> {
  final ChatMessageDto dto;
  final String senderIp;
  ReceiveGroupMessageAction({required this.dto, required this.senderIp});

  @override
  Future<List<ChatGroup>> reduce() async {
    var idx = state.indexWhere((g) => g.id == dto.groupId);
    final updated = List<ChatGroup>.from(state);

    if (idx == -1) {
      final newGroup = ChatGroup(
        id: dto.groupId!, name: 'Group (${dto.senderAlias})',
        adminFingerprint: dto.senderFingerprint,
        members: [ChatGroupMember(fingerprint: dto.senderFingerprint, alias: dto.senderAlias, ip: senderIp, port: 53317, https: false)],
        messages: const [], createdAt: DateTime.now(), lastActivity: DateTime.now(),
      );
      updated.add(newGroup);
      idx = updated.length - 1;
    }

    final savedPath = await _saveIncomingFile(notifier._getDestination(), dto.fileName, dto.fileData);

    final msg = ChatMessage(
      id: _uuid.v4(), message: dto.message, isFromMe: false,
      timestamp: DateTime.fromMillisecondsSinceEpoch(dto.timestamp),
      senderAlias: dto.senderAlias, groupId: dto.groupId,
      fileName: dto.fileName, fileSize: dto.fileSize, fileType: dto.fileType,
      fileData: dto.fileData,
      filePath: savedPath, fileDownloaded: savedPath != null,
    );

    updated[idx] = updated[idx].copyWith(
      messages: [...updated[idx].messages, msg],
      lastActivity: msg.timestamp,
    );
    await notifier._persistence.setChatGroupHistory(updated);
    await _notifyIncomingMessage();
    return updated;
  }
}

class AddGroupMembersAction extends AsyncReduxAction<ChatGroupService, List<ChatGroup>> {
  final String groupId;
  final List<ChatGroupMember> newMembers;

  AddGroupMembersAction({required this.groupId, required this.newMembers});

  @override
  Future<List<ChatGroup>> reduce() async {
    final idx = state.indexWhere((g) => g.id == groupId);
    if (idx == -1) return state;
    final existing = state[idx];
    final updatedMembers = [...existing.members];
    for (final m in newMembers) {
      if (!updatedMembers.any((em) => em.fingerprint == m.fingerprint)) {
        updatedMembers.add(m);
      }
    }
    final updated = List<ChatGroup>.from(state);
    updated[idx] = updated[idx].copyWith(members: updatedMembers);
    await notifier._persistence.setChatGroupHistory(updated);
    return updated;
  }
}

class RemoveGroupMemberAction extends AsyncReduxAction<ChatGroupService, List<ChatGroup>> {
  final String groupId;
  final String memberFingerprint;

  RemoveGroupMemberAction({required this.groupId, required this.memberFingerprint});

  @override
  Future<List<ChatGroup>> reduce() async {
    final idx = state.indexWhere((g) => g.id == groupId);
    if (idx == -1) return state;
    final updated = List<ChatGroup>.from(state);
    updated[idx] = updated[idx].copyWith(
      members: updated[idx].members.where((m) => m.fingerprint != memberFingerprint).toList(),
    );
    await notifier._persistence.setChatGroupHistory(updated);
    return updated;
  }
}

class DeleteGroupAction extends AsyncReduxAction<ChatGroupService, List<ChatGroup>> {
  final String groupId;
  DeleteGroupAction(this.groupId);
  @override
  Future<List<ChatGroup>> reduce() async {
    final updated = state.where((g) => g.id != groupId).toList();
    await notifier._persistence.setChatGroupHistory(updated);
    return updated;
  }
}

class MarkFileDownloadedAction extends AsyncReduxAction<ChatGroupService, List<ChatGroup>> {
  final String groupId;
  final String messageId;
  final String filePath;

  MarkFileDownloadedAction({required this.groupId, required this.messageId, required this.filePath});

  @override
  Future<List<ChatGroup>> reduce() async {
    final gIdx = state.indexWhere((g) => g.id == groupId);
    if (gIdx == -1) return state;
    final group = state[gIdx];
    final mIdx = group.messages.indexWhere((m) => m.id == messageId);
    if (mIdx == -1) return state;
    final updatedMessages = List<ChatMessage>.from(group.messages);
    updatedMessages[mIdx] = updatedMessages[mIdx].copyWith(filePath: filePath, fileDownloaded: true);
    final updated = List<ChatGroup>.from(state);
    updated[gIdx] = updated[gIdx].copyWith(messages: updatedMessages);
    await notifier._persistence.setChatGroupHistory(updated);
    return updated;
  }
}
