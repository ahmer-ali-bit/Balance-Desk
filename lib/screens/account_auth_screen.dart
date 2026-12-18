import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../database/app_database.dart';
import '../providers/customer_provider.dart';
import '../providers/ledger_provider_cache.dart';
import '../providers/ledger_year_provider.dart';
import '../providers/linked_devices_provider.dart';
import '../providers/workspace_provider.dart';
import '../services/account_cloud_service.dart';
import '../services/workspace_service.dart';

/// Sign-in and account creation using Supabase Auth (email/password and Google).
class AccountAuthScreen extends StatefulWidget {
  const AccountAuthScreen({super.key});

  @override
  State<AccountAuthScreen> createState() => _AccountAuthScreenState();
}

class _AccountAuthScreenState extends State<AccountAuthScreen> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _confirmPasswordController = TextEditingController();
  bool _createAccount = false;
  bool _busy = false;
  bool _obscurePassword = true;
  String? _notice;
  String? _error;

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    _confirmPasswordController.dispose();
    super.dispose();
  }

  Future<void> _submitEmail() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    await _run(() async {
      final client = Supabase.instance.client.auth;
      if (_createAccount) {
        final response = await client.signUp(
          email: _emailController.text.trim(),
          password: _passwordController.text,
          emailRedirectTo: 'io.supabase.flutter://login-callback',
        );
        if (response.session == null && mounted) {
          setState(() {
            _notice = 'Check your email to verify your address, then sign in.';
          });
        }
      } else {
        await client.signInWithPassword(
          email: _emailController.text.trim(),
          password: _passwordController.text,
        );
      }
    });
  }

  Future<void> _signInWithGoogle() async {
    await _run(() async {
      await Supabase.instance.client.auth.signInWithOAuth(
        OAuthProvider.google,
        redirectTo: 'io.supabase.flutter://login-callback',
      );
    });
  }

  Future<void> _sendPasswordReset() async {
    final email = _emailController.text.trim();
    if (email.isEmpty || !email.contains('@')) {
      setState(() => _error = 'Enter your email address first.');
      return;
    }
    await _run(() async {
      await Supabase.instance.client.auth.resetPasswordForEmail(
        email,
        redirectTo: 'io.supabase.flutter://login-callback',
      );
      if (mounted) {
        setState(() => _notice = 'If the account exists, a reset email is on its way.');
      }
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await action();
    } on AuthException catch (error) {
      if (!mounted) return;
      setState(() => _error = _friendlyAuthError(error));
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Could not complete sign-in. Check your connection and try again.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _friendlyAuthError(AuthException error) {
    final message = error.message.toLowerCase();
    if (message.contains('invalid login credentials')) {
      return 'Email or password is incorrect.';
    }
    if (message.contains('user already registered')) {
      return 'An account already uses this email. Sign in instead.';
    }
    if (message.contains('email not confirmed')) {
      return 'Verify your email using the link we sent, then sign in.';
    }
    if (message.contains('phone')) {
      return 'Phone sign-in is not ready or the number/code is invalid. Check the number and try again.';
    }
    return error.message;
  }

  String? _validateEmail(String? value) {
    final email = (value ?? '').trim();
    if (email.isEmpty || !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)) {
      return 'Enter a valid email address.';
    }
    return null;
  }

  String? _validatePassword(String? value) {
    if (value == null || value.isEmpty) return 'Enter your password.';
    if (_createAccount && value.length < 8) {
      return 'Use at least 8 characters.';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final desktop = width >= 980;
    final scheme = Theme.of(context).colorScheme;
    final card = _buildFormCard(context);

    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SafeArea(
        child: desktop
            ? Row(
                children: <Widget>[
                  Expanded(
                    child: Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: <Color>[Color(0xFF12402E), Color(0xFF081F16)],
                        ),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 56, vertical: 48),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          _brandMark(context, light: true),
                          const Spacer(),
                          Text(
                            'Your ledger,\nwhere you need it.',
                            style: Theme.of(context).textTheme.headlineLarge?.copyWith(
                              color: Colors.white,
                              fontSize: 38,
                              height: 1.15,
                            ),
                          ),
                          const SizedBox(height: 18),
                          Text(
                            'Sign in securely to keep your workspace available across your devices.',
                            style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                              color: Colors.white.withValues(alpha: 0.78),
                            ),
                          ),
                          const Spacer(),
                          Text(
                            'PRIVATE ACCOUNT  ·  SECURE CLOUD SYNC',
                            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: Colors.white.withValues(alpha: 0.7),
                              letterSpacing: 1.2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Expanded(
                    child: Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(36),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 440),
                          child: card,
                        ),
                      ),
                    ),
                  ),
                ],
              )
            : Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(22, 32, 22, 28),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Column(
                      children: <Widget>[
                        _brandMark(context, light: scheme.brightness == Brightness.dark),
                        const SizedBox(height: 28),
                        card,
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _brandMark(BuildContext context, {required bool light}) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.asset('assets/logo.png', width: 42, height: 42, fit: BoxFit.cover),
        ),
        const SizedBox(width: 12),
        Text(
          'LEDGER PRO',
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
            color: light ? Colors.white : scheme.onSurface,
            fontWeight: FontWeight.w900,
            letterSpacing: 1.5,
          ),
        ),
      ],
    );
  }

  Widget _buildFormCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final title = _createAccount ? 'Create your account' : 'Welcome back';

    return Card(
      elevation: 0,
      color: scheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(title, style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 7),
              Text(
                'Your ledger saves on this device first, then syncs to your account when online.',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 24),
              ..._emailFields(context),
              if (_error != null) ...<Widget>[
                const SizedBox(height: 14),
                _message(context, _error!, isError: true),
              ],
              if (_notice != null) ...<Widget>[
                const SizedBox(height: 14),
                _message(context, _notice!, isError: false),
              ],
              const SizedBox(height: 18),
              FilledButton(
                onPressed: _busy ? null : _submitEmail,
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                child: _busy
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(_createAccount ? 'Create account' : 'Sign in'),
              ),
              if (!_createAccount) ...<Widget>[
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _busy ? null : _sendPasswordReset,
                    child: const Text('Forgot password?'),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Row(children: <Widget>[
                Expanded(child: Divider(color: scheme.outlineVariant)),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Text('OR', style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
                ),
                Expanded(child: Divider(color: scheme.outlineVariant)),
              ]),
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: _busy ? null : _signInWithGoogle,
                icon: const Icon(Icons.g_mobiledata_rounded, size: 25),
                label: const Text('Continue with Google'),
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              ),
              const SizedBox(height: 8),
              ...<Widget>[
                const SizedBox(height: 4),
                Wrap(
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      _createAccount ? 'Already have an account?' : 'New to Ledger Pro?',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                    TextButton(
                      onPressed: _busy ? null : () => setState(() {
                        _createAccount = !_createAccount;
                        _error = null;
                        _notice = null;
                      }),
                      child: Text(_createAccount ? 'Sign in' : 'Create account'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _emailFields(BuildContext context) => <Widget>[
    TextFormField(
      controller: _emailController,
      keyboardType: TextInputType.emailAddress,
      textInputAction: TextInputAction.next,
      autofillHints: const <String>[AutofillHints.email],
      validator: _validateEmail,
      decoration: const InputDecoration(labelText: 'Email address', prefixIcon: Icon(Icons.email_outlined)),
    ),
    const SizedBox(height: 14),
    TextFormField(
      controller: _passwordController,
      obscureText: _obscurePassword,
      textInputAction: _createAccount ? TextInputAction.next : TextInputAction.done,
      autofillHints: _createAccount ? const <String>[AutofillHints.newPassword] : const <String>[AutofillHints.password],
      validator: _validatePassword,
      onFieldSubmitted: (_) { if (!_createAccount) _submitEmail(); },
      decoration: InputDecoration(
        labelText: 'Password',
        prefixIcon: const Icon(Icons.lock_outline_rounded),
        suffixIcon: IconButton(
          tooltip: _obscurePassword ? 'Show password' : 'Hide password',
          onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
          icon: Icon(_obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined),
        ),
      ),
    ),
    if (_createAccount) ...<Widget>[
      const SizedBox(height: 14),
      TextFormField(
        controller: _confirmPasswordController,
        obscureText: true,
        textInputAction: TextInputAction.done,
        validator: (value) => value != _passwordController.text ? 'Passwords do not match.' : null,
        onFieldSubmitted: (_) => _submitEmail(),
        decoration: const InputDecoration(labelText: 'Confirm password', prefixIcon: Icon(Icons.lock_reset_rounded)),
      ),
    ],
  ];

  Widget _message(BuildContext context, String text, {required bool isError}) {
    final scheme = Theme.of(context).colorScheme;
    final color = isError ? scheme.error : scheme.primary;
    // Keep frequently replaced auth feedback in its own paint layer. On macOS,
    // repainting this paragraph inside the changing form/card layer can leave
    // stale glyph fragments on screen while async auth state is updating.
    return RepaintBoundary(
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Color.alphaBlend(
            color.withValues(alpha: 0.08),
            scheme.surface,
          ),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          text,
          key: ValueKey<String>('auth-feedback:$text'),
          textDirection: TextDirection.ltr,
          softWrap: true,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: color),
        ),
      ),
    );
  }
}

/// The ledger is shown only after authentication and cloud workspace setup.
class AccountAuthGate extends StatefulWidget {
  const AccountAuthGate({super.key, required this.child});
  final Widget child;

  @override
  State<AccountAuthGate> createState() => _AccountAuthGateState();
}

class _AccountAuthGateState extends State<AccountAuthGate> {
  StreamSubscription<AuthState>? _authSubscription;
  User? _user;
  bool _loading = true;
  String? _readyUserId;
  String? _preparingUserId;
  String? _setupError;
  bool _passwordRecovery = false;

  @override
  void initState() {
    super.initState();
    final auth = Supabase.instance.client.auth;
    _user = auth.currentUser;
    _authSubscription = auth.onAuthStateChange.listen((state) {
      if (!mounted) return;
      final nextUser = state.session?.user;
      if (nextUser?.id != _user?.id) {
        context.read<WorkspaceProvider>().setAuthenticatedUser(null);
      }
      setState(() {
        if (nextUser?.id != _user?.id) {
          _readyUserId = null;
          _preparingUserId = null;
          _setupError = null;
        }
        _user = nextUser;
        _passwordRecovery = state.event == AuthChangeEvent.passwordRecovery;
        _loading = false;
      });
    });
    _loading = false;
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }

  Future<void> _prepareAccount(String userId) async {
    try {
      final workspaceProvider = context.read<WorkspaceProvider>();
      final linked = context.read<LinkedDevicesProvider>();
      final ledgerYearProvider = context.read<LedgerYearProvider>();
      final customerProvider = context.read<CustomerProvider>();
      workspaceProvider.onWorkspaceSwitch = (_) =>
          AppDatabase.instance.switchDatabase();
      final activation = await AccountCloudService().activateForUser(
        userId,
        workspaceProvider,
      );
      workspaceProvider.setAuthenticatedUser(userId);
      await linked.setActiveWorkspace(
        WorkspaceService.instance.activeWorkspaceId,
      );
      if (activation.switchedWorkspace) {
        LedgerProviderCache.instance.disposeAll();
        await ledgerYearProvider.loadYears();
        await customerProvider.loadCustomers();
      }
      if (!mounted || _user?.id != userId) return;
      setState(() {
        _readyUserId = userId;
        _preparingUserId = null;
        _setupError = null;
      });
    } catch (error) {
      if (!mounted || _user?.id != userId) return;
      setState(() {
        _preparingUserId = null;
        _setupError = error is AccountCloudException
            ? error.message
            : 'Account setup could not reach the secure cloud. Check your connection and retry.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final user = _user;
    if (user == null) return const AccountAuthScreen();
    if (_passwordRecovery) {
      return AccountPasswordRecoveryScreen(
        onComplete: () => setState(() => _passwordRecovery = false),
      );
    }
    if (_readyUserId == user.id) return widget.child;
    if (_setupError != null) {
      return Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.cloud_off_rounded, size: 42, color: Theme.of(context).colorScheme.error),
                  const SizedBox(height: 16),
                  Text('Cloud setup needed', style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 10),
                  Text(_setupError!, textAlign: TextAlign.center),
                  const SizedBox(height: 18),
                  FilledButton(
                    onPressed: () => setState(() {
                      _setupError = null;
                      _preparingUserId = null;
                    }),
                    child: const Text('Retry'),
                  ),
                  TextButton(
                    onPressed: () => Supabase.instance.client.auth.signOut(),
                    child: const Text('Sign out'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    if (_preparingUserId != user.id) {
      _preparingUserId = user.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _user?.id == user.id) _prepareAccount(user.id);
      });
    }
    return const Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('Preparing your secure workspace…'),
          ],
        ),
      ),
    );
  }
}

class AccountPasswordRecoveryScreen extends StatefulWidget {
  const AccountPasswordRecoveryScreen({super.key, required this.onComplete});
  final VoidCallback onComplete;

  @override
  State<AccountPasswordRecoveryScreen> createState() =>
      _AccountPasswordRecoveryScreenState();
}

class _AccountPasswordRecoveryScreenState
    extends State<AccountPasswordRecoveryScreen> {
  final _password = TextEditingController();
  final _confirmation = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_password.text.length < 8) {
      setState(() => _error = 'Use at least 8 characters.');
      return;
    }
    if (_password.text != _confirmation.text) {
      setState(() => _error = 'Passwords do not match.');
      return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      await Supabase.instance.client.auth.updateUser(
        UserAttributes(password: _password.text),
      );
      widget.onComplete();
    } on AuthException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 430),
          child: Card(
            margin: const EdgeInsets.all(24),
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text('Choose a new password', style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 18),
                  TextField(controller: _password, obscureText: true, decoration: const InputDecoration(labelText: 'New password')),
                  const SizedBox(height: 12),
                  TextField(controller: _confirmation, obscureText: true, decoration: const InputDecoration(labelText: 'Confirm password')),
                  if (_error != null) ...<Widget>[
                    const SizedBox(height: 12),
                    Text(_error!, style: TextStyle(color: scheme.error)),
                  ],
                  const SizedBox(height: 18),
                  FilledButton(
                    onPressed: _busy ? null : _save,
                    child: _busy ? const CircularProgressIndicator() : const Text('Save password'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Account menu reachable from the existing sidebar.
class AccountSessionPanel extends StatefulWidget {
  const AccountSessionPanel({super.key});

  @override
  State<AccountSessionPanel> createState() => _AccountSessionPanelState();
}

class _AccountSessionPanelState extends State<AccountSessionPanel> {
  bool _busy = false;
  String? _message;
  String? _error;

  User? get _user => Supabase.instance.client.auth.currentUser;

  Future<void> _linkGoogle() async {
    setState(() { _busy = true; _error = null; _message = null; });
    try {
      final launched = await Supabase.instance.client.auth.linkIdentity(
        OAuthProvider.google,
        redirectTo: 'io.supabase.flutter://login-callback',
      );
      if (mounted) {
        setState(() => _message = launched
            ? 'Finish linking in the browser, then return to Ledger Pro.'
            : 'Google sign-in could not be opened.');
      }
    } on AuthException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Google account linking is not enabled yet.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _linkEmailPassword() async {
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _EmailPasswordLinkDialog(existingEmail: _user?.email),
    );
    if (result == null) return;
    setState(() { _busy = true; _error = null; _message = null; });
    try {
      await Supabase.instance.client.auth.updateUser(
        UserAttributes(
          email: _user?.email == null ? result.$1 : null,
          password: result.$2,
        ),
        emailRedirectTo: 'io.supabase.flutter://login-callback',
      );
      if (mounted) {
        setState(() => _message = _user?.email == null
            ? 'Confirm the email link to finish adding email/password sign-in.'
            : 'Password added to this account.');
      }
    } on AuthException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _signOut() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        icon: Icon(
          Icons.logout_rounded,
          color: Theme.of(dialogContext).colorScheme.primary,
        ),
        title: const Text('Sign out of your account?'),
        content: const Text(
          'Cloud sync will pause until you sign in again. Your ledger stays '
          'saved on this device.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Sign out'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    Navigator.of(context).pop();
    await Supabase.instance.client.auth.signOut();
  }

  @override
  Widget build(BuildContext context) {
    final user = _user;
    final scheme = Theme.of(context).colorScheme;
    final identity = user?.email ?? user?.phone ?? 'Signed in';
    return AlertDialog(
      icon: Icon(Icons.verified_user_outlined, color: scheme.primary),
      title: const Text('Your account'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(identity, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            Consumer<LinkedDevicesProvider>(
              builder: (context, linked, _) {
                final hasError = linked.error != null;
                final color = hasError ? scheme.error : scheme.primary;
                final lastSync = linked.lastSyncAt;
                final lastSyncText = lastSync == null
                    ? null
                    : TimeOfDay.fromDateTime(lastSync).format(context);
                final status = linked.isLinked
                    ? linked.syncLabel
                    : 'Cloud sync is not connected';
                return Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(
                            hasError ? Icons.cloud_off_rounded : Icons.cloud_done_rounded,
                            color: color,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              status,
                              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                                color: color,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        linked.conflictCount > 0
                            ? '${linked.conflictCount} change conflict(s) need review. Other records continue syncing.'
                            : hasError
                                ? '${linked.error} Local data remains on this device; cloud sync will retry.'
                                : lastSyncText == null
                                    ? 'Changes save locally first and sync when online.'
                                    : 'Last successful sync: $lastSyncText. Changes save locally first.',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 18),
            if (user?.email == null)
              OutlinedButton.icon(
                onPressed: _busy ? null : _linkEmailPassword,
                icon: const Icon(Icons.email_outlined),
                label: const Text('Add email and password'),
              ),
            OutlinedButton.icon(
              onPressed: _busy ? null : _linkGoogle,
              icon: const Icon(Icons.g_mobiledata_rounded),
              label: const Text('Link Google account'),
            ),
            if (_busy) const Padding(
              padding: EdgeInsets.all(10),
              child: Center(child: CircularProgressIndicator()),
            ),
            if (_message != null) Text(_message!, style: TextStyle(color: scheme.primary)),
            if (_error != null) Text(_error!, style: TextStyle(color: scheme.error)),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        FilledButton.tonal(onPressed: _signOut, child: const Text('Sign out')),
      ],
    );
  }
}

class _EmailPasswordLinkDialog extends StatefulWidget {
  const _EmailPasswordLinkDialog({required this.existingEmail});
  final String? existingEmail;

  @override
  State<_EmailPasswordLinkDialog> createState() => _EmailPasswordLinkDialogState();
}

class _EmailPasswordLinkDialogState extends State<_EmailPasswordLinkDialog> {
  late final TextEditingController _email;
  final _password = TextEditingController();
  String? _error;

  @override
  void initState() {
    super.initState();
    _email = TextEditingController(text: widget.existingEmail);
  }

  @override
  void dispose() { _email.dispose(); _password.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Add email and password'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (widget.existingEmail == null) TextField(controller: _email, keyboardType: TextInputType.emailAddress, decoration: const InputDecoration(labelText: 'Email')),
        TextField(controller: _password, obscureText: true, decoration: const InputDecoration(labelText: 'Password (8+ characters)')),
        if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ],
    ),
    actions: <Widget>[
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(
        onPressed: () {
          final email = _email.text.trim();
          if (widget.existingEmail == null &&
              !RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)) {
            setState(() => _error = 'Enter a valid email.');
            return;
          }
          if (_password.text.length < 8) {
            setState(() => _error = 'Use at least 8 characters.');
            return;
          }
          Navigator.pop(context, (email, _password.text));
        },
        child: const Text('Continue'),
      ),
    ],
  );
}
