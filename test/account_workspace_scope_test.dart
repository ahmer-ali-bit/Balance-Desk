import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ledger_pro/services/workspace_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('account-bound local workspaces stay hidden from other accounts', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final service = WorkspaceService.instance;
    await service.initialize();
    await service.addWorkspaceWithId('private_user_a', 'Private A');
    await service.bindWorkspaceToAccount('private_user_a', 'user-a');

    expect(
      service.workspacesForAccount('user-a').map((workspace) => workspace.id),
      contains('private_user_a'),
    );
    expect(
      service.workspacesForAccount('user-b').map((workspace) => workspace.id),
      isNot(contains('private_user_a')),
    );

    await service.bindWorkspaceToAccount('private_user_a', 'user-b');
    expect(
      service.workspacesForAccount('user-b').map((workspace) => workspace.id),
      contains('private_user_a'),
    );
  });
}
