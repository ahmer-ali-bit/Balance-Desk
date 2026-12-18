import 'package:shared_preferences/shared_preferences.dart';

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

class AppPinService {
  static const String _pinHashKey = 'appPinHash';
  static const String _pinSaltKey = 'appPinSalt';
  static const String _pinKey = 'appPin';
  static const String _setupDismissedKey = 'appPinSetupDismissed';

  /// PBKDF2 hashing parameters for the local PIN gate.
  static const String _hashVersion = 'v2';
  static const int _pbkdf2Iterations = 60000;

  Future<SharedPreferences> get _prefs =>
      SharedPreferences.getInstance();

  Future<bool> hasPin() async {
    final prefs = await _prefs;
    final hash = prefs.getString(_pinHashKey);
    if (hash != null && hash.trim().isNotEmpty) {
      return true;
    }
    final legacyPin = prefs.getString(_pinKey);
    return (legacyPin?.trim().isNotEmpty ?? false);
  }

  Future<bool> shouldShowSetupPrompt() async {
    if (await hasPin()) {
      return false;
    }
    return !await isSetupPromptDismissed();
  }

  Future<bool> isSetupPromptDismissed() async {
    final prefs = await _prefs;
    return prefs.getString(_setupDismissedKey) == 'true';
  }

  Future<void> dismissSetupPrompt() async {
    final prefs = await _prefs;
    await prefs.setString(_setupDismissedKey, 'true');
  }

  Future<void> savePin(String pin) async {
    final normalizedPin = pin.trim();
    final salt = _generateSalt();
    final prefs = await _prefs;
    await prefs.setString(_pinHashKey, _deriveHash(normalizedPin, salt));
    await prefs.setString(_pinSaltKey, salt);
    await prefs.setString(_pinKey, '');
    await prefs.setString(_setupDismissedKey, 'true');
  }

  Future<bool> verifyPin(String pin) async {
    final normalizedPin = pin.trim();
    final prefs = await _prefs;
    final hash = prefs.getString(_pinHashKey) ?? '';
    final salt = prefs.getString(_pinSaltKey) ?? '';

    // Current format: "v2$sha256$<iterations>$<salt>$<derivedKey>".
    if (hash.startsWith('$_hashVersion\$')) {
      final parts = hash.split(r'$');
      if (parts.length == 5) {
        final iterations = int.tryParse(parts[2]) ?? _pbkdf2Iterations;
        final derived = _pbkdf2(normalizedPin, parts[3], iterations);
        return _constantTimeEquals(derived, parts[4]);
      }
    }

    // Legacy single-round SHA-256; re-store as PBKDF2 on a successful match.
    if (hash.isNotEmpty && salt.isNotEmpty) {
      if (_legacyHash(normalizedPin, salt) == hash) {
        await savePin(normalizedPin);
        return true;
      }
      return false;
    }

    final legacyPin = prefs.getString(_pinKey);
    final matches =
        (legacyPin?.trim().isNotEmpty ?? false) && legacyPin == normalizedPin;
    if (matches) {
      await savePin(normalizedPin);
    }
    return matches;
  }

  Future<bool> changePin({
    required String currentPin,
    required String newPin,
  }) async {
    final matches = await verifyPin(currentPin);
    if (!matches) {
      return false;
    }
    await savePin(newPin);
    return true;
  }

  Future<bool> disablePin(String currentPin) async {
    final matches = await verifyPin(currentPin);
    if (!matches) {
      return false;
    }
    final prefs = await _prefs;
    await prefs.setString(_pinKey, '');
    await prefs.setString(_pinHashKey, '');
    await prefs.setString(_pinSaltKey, '');
    await prefs.setString(_setupDismissedKey, 'true');
    return true;
  }

  static String? validatePin(String? value) {
    final pin = value?.trim() ?? '';
    if (pin.isEmpty) {
      return 'PIN is required.';
    }
    if (!RegExp(r'^\d+$').hasMatch(pin)) {
      return 'PIN must contain digits only.';
    }
    if (pin.length < 4 || pin.length > 6) {
      return 'Use a 4 to 6 digit PIN.';
    }
    return null;
  }

  String _generateSalt() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64Url.encode(bytes);
  }

  /// PBKDF2-HMAC-SHA256 key derivation, encoded as a self-describing string
  /// so the iteration count and salt travel with the hash.
  String _deriveHash(String pin, String salt) {
    final derived = _pbkdf2(pin, salt, _pbkdf2Iterations);
    return '$_hashVersion\$sha256\$$_pbkdf2Iterations\$$salt\$$derived';
  }

  String _pbkdf2(String pin, String salt, int iterations) {
    final hmac = Hmac(sha256, utf8.encode(pin));
    final saltBytes = utf8.encode(salt);
    // First block: U1 = HMAC(salt || INT(1)). 32-byte digest == one block.
    var u = hmac.convert(<int>[...saltBytes, 0, 0, 0, 1]).bytes;
    final result = List<int>.from(u);
    for (var i = 1; i < iterations; i++) {
      u = hmac.convert(u).bytes;
      for (var j = 0; j < result.length; j++) {
        result[j] ^= u[j];
      }
    }
    return base64Url.encode(result);
  }

  bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  /// Single-round SHA-256 kept only to migrate PINs stored by older builds.
  String _legacyHash(String pin, String salt) {
    final bytes = utf8.encode('$salt:$pin');
    return sha256.convert(bytes).toString();
  }
}
