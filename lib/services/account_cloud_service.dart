import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/app_database.dart';
import '../providers/workspace_provider.dart';
import '../services/linked_device_credentials.dart';
import '../services/linked_devices_service.dart';
import '../services/workspace_service.dart';

class AccountWorkspaceActivation {
  const AccountWorkspaceActivation({required this.switchedWorkspace});
  final bool switchedWorkspace;
}

/// Associates a verified Supabase account with the app's existing linked-sync
/// workspace. Ledger records continue to use the established bd_sync RPC and
/// local-first conflict handling; this service only provisions account access.
class AccountCloudService {
  AccountCloudService({LinkedDeviceCredentials? credentials})
    : _credentials = credentials ?? LinkedDeviceCredentials();

  final LinkedDeviceCredentials _credentials;
  final LinkedWorkspaceConfigStore _configs = LinkedWorkspaceConfigStore();

  Future<AccountWorkspaceActivation> activateForUser(
    String userId,
    WorkspaceProvider workspaceProvider,
  ) async {
    var activeLocalId = WorkspaceService.instance.activeWorkspaceId;
    var activeWorkspace = WorkspaceService.instance.activeWorkspace;
    var config = await _configs.read(activeLocalId);
    var switchedWorkspace = false;
    final localOwners = WorkspaceService.instance.accountOwnersForWorkspace(activeLocalId);
    if (config != null && localOwners.contains(userId)) {
      // A previously established account workspace remains usable offline;
      // the existing sync provider will retry cloud traffic in the background.
      return const AccountWorkspaceActivation(switchedWorkspace: false);
    }
    final account = _asMap(
      await Supabase.instance.client.rpc('bd_account_get_workspace'),
    );
    if (localOwners.isNotEmpty && !localOwners.contains(userId) && account == null) {
      // Keep data private when a different account is used on this install.
      activeLocalId = 'account_$userId';
      await workspaceProvider.addWorkspaceWithId(
        activeLocalId,
        'My Account Workspace',
      );
      final didSwitch = await workspaceProvider.switchWorkspace(activeLocalId);
      if (!didSwitch) {
        throw const AccountCloudException('Could not open your private account workspace.');
      }
      switchedWorkspace = true;
      activeWorkspace = WorkspaceService.instance.activeWorkspace;
      config = await _configs.read(activeLocalId);
    }
    String targetLocalId;

    if (account != null) {
      final cloudId = account['workspace_id']?.toString();
      final cloudName = account['workspace_name']?.toString();
      if (cloudId == null || cloudId.isEmpty || cloudName == null || cloudName.isEmpty) {
        throw const AccountCloudException('Your account workspace could not be loaded.');
      }
      if (config?.cloudWorkspaceId == cloudId) {
        targetLocalId = activeLocalId;
      } else {
        final recovered = await _recoverPendingOwnerWorkspace(
          localWorkspaceId: activeLocalId,
          cloudWorkspaceId: cloudId,
        );
        if (recovered != null) {
          targetLocalId = activeLocalId;
          config = recovered;
        } else {
          targetLocalId = 'linked_$cloudId';
          config = await _registerAccountDevice(
            localWorkspaceId: targetLocalId,
            cloudWorkspaceId: cloudId,
          );
        }
      }
      await WorkspaceService.instance.addWorkspaceWithId(targetLocalId, cloudName);
      await _configs.write(config!);
    } else if (config != null && config.isOwner) {
      final token = await _credentials.readToken(activeLocalId);
      if (token == null || token.length < 40) {
        throw const AccountCloudException(
          'This device is linked but its secure device credential is missing. Re-link it from the workspace owner device.',
        );
      }
      final linked = _asMap(await Supabase.instance.client.rpc(
        'bd_account_attach_workspace',
        params: <String, Object?>{
          'p_workspace_id': config.cloudWorkspaceId,
          'p_device_id': config.deviceId,
          'p_device_token': token,
        },
      ));
      if (linked == null) {
        throw const AccountCloudException('The linked workspace could not be attached to this account.');
      }
      targetLocalId = activeLocalId;
    } else if (config != null) {
      // Existing invited devices keep using their original capabilities and
      // permission model; an invitee cannot turn a linked workspace into an
      // account-owned workspace or bypass its owner.
      targetLocalId = activeLocalId;
    } else {
      targetLocalId = activeLocalId;
      config = await _createAccountWorkspace(
        localWorkspaceId: targetLocalId,
        workspaceName: activeWorkspace.name,
      );
      account = <String, dynamic>{
        'workspace_id': config.cloudWorkspaceId,
        'workspace_name': activeWorkspace.name,
      };
    }

    await WorkspaceService.instance.bindWorkspaceToAccount(targetLocalId, userId);

    final switched = switchedWorkspace ||
        targetLocalId != WorkspaceService.instance.activeWorkspaceId;
    if (targetLocalId != WorkspaceService.instance.activeWorkspaceId) {
      final didSwitch = await workspaceProvider.switchWorkspace(targetLocalId);
      if (!didSwitch) {
        throw const AccountCloudException('Could not open your account workspace.');
      }
      // AccountAuthGate installs a database-switch callback before activating
      // the session, because AppShell is not mounted yet.
    }
    return AccountWorkspaceActivation(switchedWorkspace: switched);
  }

  Future<LinkedWorkspaceConfig?> _recoverPendingOwnerWorkspace({
    required String localWorkspaceId,
    required String cloudWorkspaceId,
  }) async {
    final pending = await _credentials.readPendingOwnerToken(localWorkspaceId);
    if (pending == null || pending.length < 40) return null;
    final deviceId = await _credentials.getOrCreateDeviceId(localWorkspaceId);
    try {
      final result = _asMap(await Supabase.instance.client.rpc(
        'bd_account_attach_workspace',
        params: <String, Object?>{
          'p_workspace_id': cloudWorkspaceId,
          'p_device_id': deviceId,
          'p_device_token': pending,
        },
      ));
      if (result == null || result['workspace_id']?.toString() != cloudWorkspaceId) {
        return null;
      }
      await _credentials.writeToken(localWorkspaceId, pending);
      await _credentials.deletePendingOwnerToken(localWorkspaceId);
      final config = LinkedWorkspaceConfig(
        localWorkspaceId: localWorkspaceId,
        cloudWorkspaceId: cloudWorkspaceId,
        deviceId: deviceId,
        role: 'owner',
        permission: 'edit',
        cursor: 0,
      );
      await _configs.write(config);
      return config;
    } catch (_) {
      return null;
    }
  }

  Future<LinkedWorkspaceConfig> _createAccountWorkspace({
    required String localWorkspaceId,
    required String workspaceName,
  }) async {
    final deviceId = await _credentials.getOrCreateDeviceId(localWorkspaceId);
    final savedToken = await _credentials.readPendingOwnerToken(localWorkspaceId);
    final token = savedToken != null && savedToken.length >= 40
        ? savedToken
        : LinkedDeviceCredentials.newSecret();
    await _credentials.writePendingOwnerToken(localWorkspaceId, token);
    // A new cloud workspace must start at revision zero, not inherit cursors
    // from an earlier link that was stopped on this local database.
    final db = await AppDatabase.instance.database;
    await db.transaction((txn) async {
      await txn.delete('sync_shadow');
      await txn.delete('sync_conflicts');
      await txn.delete('sync_state');
    });
    final identity = await LinkedDevicesService.currentDevice();
    final response = _asMap(await Supabase.instance.client.rpc(
      'bd_account_create_workspace',
      params: <String, Object?>{
        'p_name': workspaceName.trim().isEmpty ? 'Main Workspace' : workspaceName.trim(),
        'p_device_id': deviceId,
        'p_device_token': token,
        'p_device_name': identity.$1,
        'p_platform': identity.$2,
      },
    ));
    if (response == null) {
      throw const AccountCloudException('The cloud did not create your workspace.');
    }
    final cloudId = response['workspace_id']?.toString();
    if (cloudId == null || cloudId.isEmpty) {
      throw const AccountCloudException('The cloud did not return a workspace ID.');
    }
    await _credentials.writeToken(localWorkspaceId, token);
    await _credentials.deletePendingOwnerToken(localWorkspaceId);
    final config = LinkedWorkspaceConfig(
      localWorkspaceId: localWorkspaceId,
      cloudWorkspaceId: cloudId,
      deviceId: response['device_id']?.toString() ?? deviceId,
      role: response['role']?.toString() ?? 'owner',
      permission: response['permission']?.toString() ?? 'edit',
      cursor: 0,
    );
    await _configs.write(config);
    return config;
  }

  Future<LinkedWorkspaceConfig> _registerAccountDevice({
    required String localWorkspaceId,
    required String cloudWorkspaceId,
  }) async {
    final deviceId = await _credentials.getOrCreateDeviceId(localWorkspaceId);
    final existingToken = await _credentials.readToken(localWorkspaceId);
    final token = existingToken != null && existingToken.length >= 40
        ? existingToken
        : LinkedDeviceCredentials.newSecret();
    await _credentials.writeToken(localWorkspaceId, token);
    final identity = await LinkedDevicesService.currentDevice();
    final response = _asMap(await Supabase.instance.client.rpc(
      'bd_account_register_device',
      params: <String, Object?>{
        'p_device_id': deviceId,
        'p_device_token': token,
        'p_device_name': identity.$1,
        'p_platform': identity.$2,
      },
    ));
    if (response == null || response['workspace_id']?.toString() != cloudWorkspaceId) {
      throw const AccountCloudException('This device could not join your account workspace.');
    }
    final actualId = response['device_id']?.toString() ?? deviceId;
    await _credentials.writeDeviceId(localWorkspaceId, actualId);
    return LinkedWorkspaceConfig(
      localWorkspaceId: localWorkspaceId,
      cloudWorkspaceId: cloudWorkspaceId,
      deviceId: actualId,
      role: response['role']?.toString() ?? 'linked',
      permission: response['permission']?.toString() ?? 'edit',
      cursor: 0,
    );
  }

  static Map<String, dynamic>? _asMap(dynamic value) {
    if (value == null) return null;
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    throw const AccountCloudException('Unexpected response from the secure cloud service.');
  }
}

class AccountCloudException implements Exception {
  const AccountCloudException(this.message);
  final String message;
  @override
  String toString() => message;
}
