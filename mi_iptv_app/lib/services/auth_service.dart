import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:firebase_core/firebase_core.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb_auth;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/user_model.dart';
import 'dvr_recording_service.dart';

enum AuthStatus {
  success,
  invalidCredentials,
  accountDisabled,
  subscriptionExpired,
  accountExpired,
  hardwareMismatch,
  adminDeviceUnauthorized,
  error,
}

class AuthResponse {
  final AuthStatus status;
  final UserModel? user;
  final String message;

  AuthResponse({
    required this.status,
    this.user,
    required this.message,
  });

  bool get isSuccess => status == AuthStatus.success;
}

class AuthService {
  static const String _usersCollection = 'users';
  static const String _pinsCollection = 'activation_pins';
  static const String _trialsCollection = 'claimed_trial_devices';
  static const String _kLocalUsersDbKey = 'local_mock_users_db_v2';
  static const String _kActivationPinsKey = 'ameycar_activation_pins_db_v1';
  static const String _kSessionUserKey = 'current_logged_user_id';
  static const String _kActiveProfileKey = 'current_active_profile_id';
  static const String _kAdminDeviceIdKey = 'authorized_superadmin_hwid';

  static const MethodChannel _deviceChannel = MethodChannel('ameycar.tv/device');
  static const String _cloudSyncBaseUrl = 'https://ameycar-tv-default-rtdb.firebaseio.com';

  static const String superAdminMasterKey = 'AMEYCAR-ROOT-2026';
  static const String masterRecoveryKey = 'AMEYCAR-ROOT-2026';

  static UserModel? _currentUser;
  static UserModel? _currentActiveProfile;
  static String? _cachedHardwareId;

  static UserModel? get currentUser => _currentUser;
  static UserModel? get currentActiveProfile => _currentActiveProfile ?? _currentUser;
  static bool get hasSavedActiveProfile => _currentActiveProfile != null;

  static final StreamController<List<UserModel>> _localUsersStreamController =
      StreamController<List<UserModel>>.broadcast();

  static final StreamController<List<ActivationPinModel>> _localPinsStreamController =
      StreamController<List<ActivationPinModel>>.broadcast();

  static bool get isFirebaseAvailable {
    try {
      return Firebase.apps.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  static bool get isLoggedIn => _currentUser != null;
  static bool get isAdmin => _currentUser?.isAdmin ?? false;

  static bool get isFamilyAdmin {
    if (_currentUser == null) return false;
    if (_currentUser!.isAdmin) return true;

    if (_currentActiveProfile != null) {
      return _currentActiveProfile!.isFamilyAdmin || _currentActiveProfile!.role == 'family_admin';
    }
    return _currentUser!.isFamilyGroupAdmin ?? false;
  }

  /// Normaliza cualquier texto a MAYÚSCULAS ESTRICTAS sin espacios ni acentos
  static String normalizeUppercaseUsername(String raw) {
    return raw
        .trim()
        .toUpperCase()
        .replaceAll('Á', 'A')
        .replaceAll('É', 'E')
        .replaceAll('Í', 'I')
        .replaceAll('Ó', 'O')
        .replaceAll('Ú', 'U')
        .replaceAll('Ñ', 'N')
        .replaceAll(RegExp(r'[^A-Z0-9_]'), '');
  }

  /// Verifica si un nombre de usuario ya existe (insensible a mayúsculas/minúsculas)
  static Future<bool> doesUsernameExist(String candidate) async {
    final targetUpper = normalizeUppercaseUsername(candidate);
    final targetLower = targetUpper.toLowerCase();
    if (targetUpper.isEmpty) return false;

    if (isFirebaseAvailable) {
      try {
        final snapUpper = await FirebaseFirestore.instance
            .collection(_usersCollection)
            .where('username', isEqualTo: targetUpper)
            .limit(1)
            .get()
            .timeout(const Duration(seconds: 4));
        if (snapUpper.docs.isNotEmpty) return true;

        final snapLower = await FirebaseFirestore.instance
            .collection(_usersCollection)
            .where('username', isEqualTo: targetLower)
            .limit(1)
            .get()
            .timeout(const Duration(seconds: 4));
        if (snapLower.docs.isNotEmpty) return true;
      } catch (_) {}
    }

    final localUsers = await _getLocalUsers();
    return localUsers.any((u) => u.username.trim().toUpperCase() == targetUpper);
  }

  /// Genera un usuario único en MAYÚSCULAS (Ej: PPEREZ -> PPEREZ1 -> PPEREZ2)
  static Future<String> generateUniqueUppercaseUsername(String rawBase) async {
    String base = normalizeUppercaseUsername(rawBase);
    if (base.isEmpty) base = 'USUARIO';

    String candidate = base;
    int counter = 0;

    while (await doesUsernameExist(candidate)) {
      counter++;
      candidate = '$base$counter';
    }
    return candidate;
  }

  /// Devuelve una lista de sugerencias disponibles en MAYÚSCULAS (Ej: PPEREZ1, PPEREZ2, PPEREZ3)
  static Future<List<String>> getAvailableUsernameSuggestions(String rawBase, {int count = 3}) async {
    String base = normalizeUppercaseUsername(rawBase);
    if (base.isEmpty) return [];

    final List<String> suggestions = [];
    int counter = 0;
    while (suggestions.length < count && counter < 50) {
      final candidate = counter == 0 ? base : '$base$counter';
      if (!await doesUsernameExist(candidate)) {
        suggestions.add(candidate);
      }
      counter++;
    }
    return suggestions;
  }

  static Future<void> setActiveProfile(UserModel profile) async {
    _currentActiveProfile = profile;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kActiveProfileKey, profile.id);
    unawaited(DvrRecordingService.reloadForActiveProfile());
  }

  static Future<void> clearActiveProfile() async {
    _currentActiveProfile = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kActiveProfileKey);
    unawaited(DvrRecordingService.reloadForActiveProfile());
  }

  /// Obtiene el Hardware ID persistente usando ANDROID_ID nativo (siempre es el mismo tras reinstalar)
  static Future<String> getDeviceHardwareId() async {
    if (_cachedHardwareId != null && _cachedHardwareId!.isNotEmpty) {
      return _cachedHardwareId!;
    }

    final prefs = await SharedPreferences.getInstance();

    if (!kIsWeb) {
      try {
        final String rawFingerprint = await _extractNativeHardwareFingerprint();
        if (rawFingerprint.isNotEmpty) {
          final deterministicId = 'AMEYCAR-TV-${_hashFingerprintToHex(rawFingerprint)}';
          _cachedHardwareId = deterministicId;
          await prefs.setString('device_unique_hw_id', deterministicId);
          return deterministicId;
        }
      } catch (_) {}
    }

    String? hwId = prefs.getString('device_unique_hw_id');
    if (hwId == null || hwId.isEmpty) {
      final random = Random.secure();
      final values = List<int>.generate(8, (i) => random.nextInt(256));
      final hex = values.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();
      hwId = 'AMEYCAR-TV-$hex';
      await prefs.setString('device_unique_hw_id', hwId);
    }
    _cachedHardwareId = hwId;
    return hwId;
  }

  /// Lee el Settings.Secure.ANDROID_ID + hardware desde MainActivity.kt (instantáneo y sin permisos)
  static Future<String> _extractNativeHardwareFingerprint() async {
    if (Platform.isAndroid) {
      try {
        final nativeResult = await _deviceChannel
            .invokeMethod('getPersistentDeviceId')
            .timeout(const Duration(seconds: 2));
        final nativeStr = (nativeResult ?? '').toString().trim();
        if (nativeStr.isNotEmpty) {
          return nativeStr;
        }
      } catch (e) {
        debugPrint('Aviso leyendo ANDROID_ID nativo: $e');
      }
    }

    final List<String> fallbackParts = [
      'os:${Platform.operatingSystem}',
      'host:${Platform.localHostname}',
      'version:${Platform.version}',
      'cores:${Platform.numberOfProcessors}',
    ];
    return fallbackParts.join('|').trim();
  }

  /// Convierte la huella física del dispositivo en un código hexadecimal fijo de 16 caracteres
  static String _hashFingerprintToHex(String input) {
    int hash1 = 0x811c9dc5;
    int hash2 = 0xcbf29ce4;
    final units = utf8.encode(input);
    for (var i = 0; i < units.length; i++) {
      final b = units[i];
      hash1 ^= b;
      hash1 = (hash1 * 0x01000193) & 0xFFFFFFFF;
      hash2 ^= (b + i);
      hash2 = (hash2 * 0x1000193B) & 0xFFFFFFFF;
    }
    final hex1 = hash1.toRadixString(16).padLeft(8, '0').toUpperCase();
    final hex2 = hash2.toRadixString(16).padLeft(8, '0').toUpperCase();
    return '$hex1$hex2';
  }

  static Future<bool> validateDeviceScreenLimit(String familyId, String deviceType) async {
    final members = await getFamilyMembers(familyId);

    int phonesCount = members.where((m) {
      final name = m.deviceName?.toLowerCase() ?? '';
      return name.contains('celular') || name.contains('phone');
    }).length;

    int tvsCount = members.where((m) {
      final name = m.deviceName?.toLowerCase() ?? '';
      return name.contains('tv') || name.contains('televisor');
    }).length;

    final reqType = deviceType.toLowerCase();
    if ((reqType.contains('phone') || reqType.contains('celular')) && phonesCount >= 1) {
      return false;
    }
    if ((reqType.contains('tv') || reqType.contains('televisor')) && tvsCount >= 1) {
      return false;
    }
    return true;
  }

  static Future<void> initializeAdminAccount() async {
    try {
      final hardwareId = await getDeviceHardwareId();
      final defaultAdmin = UserModel(
        id: 'admin_master',
        username: 'ADMIN',
        password: 'admin2026',
        role: 'admin',
        isActive: true,
        isVip: true,
        expirationDate: DateTime.now().add(const Duration(days: 3650)),
        registeredHardwareId: hardwareId,
        deviceName: 'Dispositivo Principal Admin',
        maxScreens: 5,
        createdAt: DateTime.now(),
        lastActiveAt: DateTime.now(),
      );

      if (isFirebaseAvailable) {
        final queryUpper = await FirebaseFirestore.instance
            .collection(_usersCollection)
            .where('username', isEqualTo: 'ADMIN')
            .limit(1)
            .get()
            .timeout(const Duration(seconds: 4));
        final queryLower = await FirebaseFirestore.instance
            .collection(_usersCollection)
            .where('username', isEqualTo: 'admin')
            .limit(1)
            .get()
            .timeout(const Duration(seconds: 4));

        if (queryUpper.docs.isEmpty && queryLower.docs.isEmpty) {
          await FirebaseFirestore.instance
              .collection(_usersCollection)
              .doc(defaultAdmin.id)
              .set(defaultAdmin.toMap());
        }
      } else {
        final localUsers = await _getLocalUsers();
        final exists = localUsers.any((u) => u.username.toUpperCase() == 'ADMIN');
        if (!exists) {
          localUsers.add(defaultAdmin);
          await _saveLocalUsers(localUsers);
        }
      }
    } catch (e) {
      debugPrint('⚠️ [AuthService] Error inicializando admin: $e');
    }
  }

  static Future<AuthResponse> login({
    required String username,
    required String password,
    String? masterKeyOverride,
  }) async {
    try {
      final cleanUpper = username.trim().toUpperCase();
      final cleanLower = username.trim().toLowerCase();
      final cleanPassword = password.trim();

      if (cleanUpper.isEmpty || cleanPassword.isEmpty) {
        return AuthResponse(
          status: AuthStatus.invalidCredentials,
          message: 'Por favor, ingresa tu usuario y contraseña.',
        );
      }

      final hardwareId = await getDeviceHardwareId();

      if (isFirebaseAvailable) {
        var snapshot = await FirebaseFirestore.instance
            .collection(_usersCollection)
            .where('username', isEqualTo: cleanUpper)
            .limit(1)
            .get()
            .timeout(const Duration(seconds: 6));

        if (snapshot.docs.isEmpty) {
          snapshot = await FirebaseFirestore.instance
              .collection(_usersCollection)
              .where('username', isEqualTo: cleanLower)
              .limit(1)
              .get()
              .timeout(const Duration(seconds: 6));
        }

        if (snapshot.docs.isEmpty) {
          if (cleanUpper == 'ADMIN' && (cleanPassword == 'admin2026' || cleanPassword == 'admin1234')) {
            await initializeAdminAccount();
            return login(username: username, password: password, masterKeyOverride: masterKeyOverride);
          }
          return AuthResponse(
            status: AuthStatus.invalidCredentials,
            message: 'El usuario no existe en la base de datos.',
          );
        }

        final doc = snapshot.docs.first;
        var user = UserModel.fromMap(doc.id, doc.data());

        if (user.username != user.username.toUpperCase() && !user.isAdmin) {
          final upperName = user.username.toUpperCase();
          await FirebaseFirestore.instance.collection(_usersCollection).doc(user.id).update({
            'username': upperName,
          });
          user = user.copyWith(username: upperName);
        }

        if (user.password != cleanPassword) {
          return AuthResponse(
            status: AuthStatus.invalidCredentials,
            message: 'Contraseña incorrecta. Inténtalo nuevamente.',
          );
        }

        if (!user.isActive) {
          return AuthResponse(
            status: AuthStatus.accountDisabled,
            message: 'Tu cuenta ha sido desactivada. Contacta al soporte.',
          );
        }

        if (!user.isAdmin && user.isExpired) {
          return AuthResponse(
            status: AuthStatus.subscriptionExpired,
            message: 'Tu suscripción ha vencido. Contacta al administrador para renovar.',
          );
        }

        if (user.isAdmin) {
          final prefs = await SharedPreferences.getInstance();
          final authorizedAdminHwId = prefs.getString(_kAdminDeviceIdKey);

          if (authorizedAdminHwId == null) {
            await prefs.setString(_kAdminDeviceIdKey, hardwareId);
          } else if (authorizedAdminHwId != hardwareId) {
            if (masterKeyOverride != null && masterKeyOverride.trim() == superAdminMasterKey) {
              await prefs.setString(_kAdminDeviceIdKey, hardwareId);
            } else {
              return AuthResponse(
                status: AuthStatus.adminDeviceUnauthorized,
                message: 'Este dispositivo no está autorizado para administrar el sistema.',
              );
            }
          }

          _currentUser = user;
          _currentActiveProfile = user;
          await _saveSession(user.id);
          unawaited(DvrRecordingService.reloadForActiveProfile());
          return AuthResponse(status: AuthStatus.success, user: user, message: 'Bienvenido Administrador');
        }

        final isDemoAccount = user.username.trim().toUpperCase() == 'DEMO';

        if (!isDemoAccount) {
          if (user.registeredHardwareId == null || user.registeredHardwareId!.isEmpty) {
            await FirebaseFirestore.instance.collection(_usersCollection).doc(user.id).update({
              'registeredHardwareId': hardwareId,
              'deviceName': user.deviceName ?? 'Dispositivo Vinculado',
              'lastActiveAt': FieldValue.serverTimestamp(),
            });
            _currentUser = user.copyWith(registeredHardwareId: hardwareId);
            _currentActiveProfile = _currentUser;
            await _saveSession(user.id);
            unawaited(DvrRecordingService.reloadForActiveProfile());
            return AuthResponse(status: AuthStatus.success, user: _currentUser, message: 'Dispositivo vinculado con éxito.');
          } else if (user.registeredHardwareId != hardwareId) {
            return AuthResponse(
              status: AuthStatus.hardwareMismatch,
              user: user,
              message: 'Tu cuenta ya está vinculada a otro dispositivo.',
            );
          }
        }

        await FirebaseFirestore.instance.collection(_usersCollection).doc(user.id).update({
          'lastActiveAt': FieldValue.serverTimestamp(),
        });
        _currentUser = user;
        _currentActiveProfile = user;
        await _saveSession(user.id);
        unawaited(DvrRecordingService.reloadForActiveProfile());
        return AuthResponse(status: AuthStatus.success, user: user, message: 'Acceso concedido.');
      }

      List<UserModel> localUsers = await _getLocalUsers();

      var matched = localUsers.where((u) => u.username.toUpperCase() == cleanUpper);
      if (matched.isEmpty) {
        final cloudUsers = await _fetchUsersFromCloud();
        if (cloudUsers.isNotEmpty) {
          localUsers = cloudUsers;
          await _saveLocalUsers(localUsers);
          matched = localUsers.where((u) => u.username.toUpperCase() == cleanUpper);
        }
      }

      if (localUsers.isEmpty) {
        await initializeAdminAccount();
        localUsers = await _getLocalUsers();
        matched = localUsers.where((u) => u.username.toUpperCase() == cleanUpper);
      }

      if (matched.isEmpty) {
        return AuthResponse(
          status: AuthStatus.invalidCredentials,
          message: 'El usuario no existe en la base de datos.',
        );
      }

      final user = matched.first;
      if (user.password != cleanPassword) {
        return AuthResponse(status: AuthStatus.invalidCredentials, message: 'Contraseña incorrecta.');
      }

      if (!user.isActive) {
        return AuthResponse(status: AuthStatus.accountDisabled, message: 'Tu cuenta está suspendida.');
      }

      if (!user.isAdmin && user.isExpired) {
        return AuthResponse(status: AuthStatus.subscriptionExpired, message: 'Tu cuenta ha vencido.');
      }

      if (user.isAdmin) {
        final prefs = await SharedPreferences.getInstance();
        final authorizedAdminHwId = prefs.getString(_kAdminDeviceIdKey);
        if (authorizedAdminHwId == null) {
          await prefs.setString(_kAdminDeviceIdKey, hardwareId);
        } else if (authorizedAdminHwId != hardwareId) {
          if (masterKeyOverride != null && masterKeyOverride.trim() == superAdminMasterKey) {
            await prefs.setString(_kAdminDeviceIdKey, hardwareId);
          } else {
            return AuthResponse(
              status: AuthStatus.adminDeviceUnauthorized,
              message: 'Dispositivo no autorizado para administrar.',
            );
          }
        }

        _currentUser = user;
        _currentActiveProfile = user;
        await _saveSession(user.id);
        unawaited(DvrRecordingService.reloadForActiveProfile());
        return AuthResponse(status: AuthStatus.success, user: user, message: 'Bienvenido Administrador');
      }

      final isDemoAccount = user.username.trim().toUpperCase() == 'DEMO';

      if (!isDemoAccount) {
        if (user.registeredHardwareId == null || user.registeredHardwareId!.isEmpty) {
          final updatedUser = user.copyWith(registeredHardwareId: hardwareId);
          await _saveLocalUser(updatedUser);
          _currentUser = updatedUser;
          _currentActiveProfile = updatedUser;
          await _saveSession(user.id);
          unawaited(DvrRecordingService.reloadForActiveProfile());
          return AuthResponse(status: AuthStatus.success, user: _currentUser, message: 'Dispositivo vinculado.');
        } else if (user.registeredHardwareId != hardwareId) {
          return AuthResponse(
            status: AuthStatus.hardwareMismatch,
            user: user,
            message: 'Esta cuenta ya está vinculada a otro dispositivo.',
          );
        }
      }

      _currentUser = user;
      _currentActiveProfile = user;
      await _saveSession(user.id);
      unawaited(DvrRecordingService.reloadForActiveProfile());
      return AuthResponse(status: AuthStatus.success, user: user, message: 'Acceso concedido.');
    } catch (e) {
      return AuthResponse(status: AuthStatus.error, message: 'Error al iniciar sesión: $e');
    }
  }

  /// Crea un Grupo Familiar garantizando usuario en MAYÚSCULAS y sin duplicados (PPEREZ, PPEREZ1...)
  static Future<String> createFamilyGroup({
    required String familyName,
    required String adminUsername,
    required String adminPassword,
    required bool isVip,
    required DateTime expirationDate,
  }) async {
    final familyId = 'FAM-${Random().nextInt(900000) + 100000}';
    final uniqueAdminUsername = await generateUniqueUppercaseUsername(adminUsername);
    final cleanFamilyName = familyName.trim().toUpperCase();

    final familyAdminUser = UserModel(
      id: isFirebaseAvailable ? FirebaseFirestore.instance.collection(_usersCollection).doc().id : 'user_${DateTime.now().millisecondsSinceEpoch}',
      username: uniqueAdminUsername,
      password: adminPassword.trim(),
      role: 'family_admin',
      isActive: true,
      isVip: isVip,
      expirationDate: expirationDate,
      registeredHardwareId: null,
      deviceName: 'FAMILIA $cleanFamilyName ($uniqueAdminUsername)',
      maxScreens: 5,
      familyId: familyId,
      isFamilyAdmin: true,
      familyPlan: isVip ? 'vip' : 'standard',
      familyAdminUsername: uniqueAdminUsername,
      avatarIndex: 0,
      createdAt: DateTime.now(),
      lastActiveAt: DateTime.now(),
    );

    if (isFirebaseAvailable) {
      await FirebaseFirestore.instance
          .collection(_usersCollection)
          .doc(familyAdminUser.id)
          .set(familyAdminUser.toMap());
    } else {
      final list = await _getLocalUsers();
      list.add(familyAdminUser);
      await _saveLocalUsers(list);
    }

    return uniqueAdminUsername;
  }

  /// Agrega un miembro familiar garantizando MAYÚSCULAS y auto-incremento si ya existe
  static Future<String> addFamilyMember({
    required String familyId,
    required String username,
    required String password,
    String? memberName,
    String? familyAdminUsername,
    bool? isVip,
    bool? overrideVip,
    DateTime? expirationDate,
    int avatarIndex = 1,
    String? pinCode,
  }) async {
    final currentMembers = await getFamilyMembers(familyId);
    if (currentMembers.length >= 5) {
      throw Exception('Límite alcanzado: Este grupo familiar ya tiene el cupo máximo de 5 pantallas activas.');
    }

    final familyAdmin = currentMembers.firstWhere(
      (u) => u.isFamilyAdmin,
      orElse: () => currentMembers.isNotEmpty ? currentMembers.first : _currentUser!,
    );

    final bool isMemberVip = overrideVip ?? isVip ?? familyAdmin.isVip;
    final expDate = expirationDate ?? familyAdmin.expirationDate;

    final uniqueMemberUsername = await generateUniqueUppercaseUsername(username);
    final cleanDeviceName = (memberName ?? uniqueMemberUsername).trim().toUpperCase();

    final memberUser = UserModel(
      id: isFirebaseAvailable
          ? FirebaseFirestore.instance.collection(_usersCollection).doc().id
          : 'member_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(999)}',
      username: uniqueMemberUsername,
      password: password.trim(),
      role: 'user',
      isActive: true,
      isVip: isMemberVip,
      expirationDate: expDate,
      registeredHardwareId: null,
      deviceName: cleanDeviceName,
      maxScreens: 1,
      familyId: familyId,
      isFamilyAdmin: false,
      familyPlan: familyAdmin.familyPlan ?? (isMemberVip ? 'vip' : 'standard'),
      familyAdminUsername: (familyAdminUsername ?? familyAdmin.username).toUpperCase(),
      avatarIndex: avatarIndex,
      pinCode: pinCode,
      createdAt: DateTime.now(),
      lastActiveAt: DateTime.now(),
    );

    await createClientUser(memberUser);
    return uniqueMemberUsername;
  }

  static Future<List<UserModel>> getFamilyMembers(String familyId) async {
    final cleanId = familyId.trim();
    if (isFirebaseAvailable) {
      try {
        final snap = await FirebaseFirestore.instance
            .collection(_usersCollection)
            .where('familyId', isEqualTo: cleanId)
            .get()
            .timeout(const Duration(seconds: 4));
        if (snap.docs.isNotEmpty) {
          return snap.docs.map((d) => UserModel.fromMap(d.id, d.data())).toList();
        }
      } catch (e) {
        debugPrint('Error en getFamilyMembers Firestore: $e');
      }
    }
    final all = await _getLocalUsers();
    final list = all.where((u) => u.effectiveFamilyId == cleanId || u.familyId == cleanId).toList();
    if (list.isEmpty && _currentUser != null && _currentUser!.effectiveFamilyId == cleanId) {
      list.add(_currentUser!);
    }
    return list;
  }

  static Stream<List<UserModel>> getFamilyMembersStream(String familyId) {
    final cleanId = familyId.trim();
    if (isFirebaseAvailable) {
      return FirebaseFirestore.instance
          .collection(_usersCollection)
          .where('familyId', isEqualTo: cleanId)
          .snapshots()
          .map((snap) => snap.docs.map((d) => UserModel.fromMap(d.id, d.data())).toList());
    } else {
      final controller = StreamController<List<UserModel>>.broadcast();
      getFamilyMembers(cleanId).then((initialList) {
        if (!controller.isClosed) controller.add(initialList);
      });
      final sub = _localUsersStreamController.stream.listen((allUsers) {
        if (!controller.isClosed) {
          final list = allUsers.where((u) => u.effectiveFamilyId == cleanId || u.familyId == cleanId).toList();
          if (list.isEmpty && _currentUser != null && _currentUser!.effectiveFamilyId == cleanId) {
            list.add(_currentUser!);
          }
          controller.add(list);
        }
      });
      controller.onCancel = () => sub.cancel();
      return controller.stream;
    }
  }

  static Future<void> renewFamilyGroup(String familyId, int additionalDays) async {
    if (isFirebaseAvailable) {
      final snap = await FirebaseFirestore.instance
          .collection(_usersCollection)
          .where('familyId', isEqualTo: familyId)
          .get();

      final batch = FirebaseFirestore.instance.batch();
      for (final doc in snap.docs) {
        final currentExp = UserModel.fromMap(doc.id, doc.data()).expirationDate;
        final base = currentExp.isAfter(DateTime.now()) ? currentExp : DateTime.now();
        final newExp = base.add(Duration(days: additionalDays));
        batch.update(doc.reference, {'expirationDate': newExp.toIso8601String()});
      }
      await batch.commit();
    } else {
      final list = await _getLocalUsers();
      for (int i = 0; i < list.length; i++) {
        if (list[i].familyId == familyId || list[i].effectiveFamilyId == familyId) {
          final base = list[i].expirationDate.isAfter(DateTime.now()) ? list[i].expirationDate : DateTime.now();
          list[i] = list[i].copyWith(expirationDate: base.add(Duration(days: additionalDays)));
        }
      }
      await _saveLocalUsers(list);
    }
  }

  static Future<AuthResponse> redeemActivationPin(
    String pinCode, {
    String? userId,
  }) async {
    try {
      final cleanCode = pinCode.trim().toUpperCase();
      if (cleanCode.isEmpty) {
        return AuthResponse(status: AuthStatus.error, message: 'Ingresa un código de PIN válido.');
      }

      final pins = await getActivationPins();
      final pinIdx = pins.indexWhere((p) => p.code == cleanCode);

      if (pinIdx == -1) {
        return AuthResponse(status: AuthStatus.error, message: 'El PIN ingresado no existe en el sistema.');
      }

      final pin = pins[pinIdx];
      if (pin.isUsed) {
        return AuthResponse(status: AuthStatus.error, message: 'Este PIN ya fue utilizado previamente.');
      }

      final targetUser = userId != null
          ? (await _getLocalUsers()).firstWhere((u) => u.id == userId, orElse: () => _currentUser!)
          : _currentUser;

      if (targetUser == null) {
        return AuthResponse(status: AuthStatus.error, message: 'No hay usuario autenticado para aplicar el PIN.');
      }

      final updatedPin = ActivationPinModel(
        code: pin.code,
        days: pin.days,
        isVip: pin.isVip,
        isUsed: true,
        usedBy: targetUser.username,
        usedAt: DateTime.now(),
        createdAt: pin.createdAt,
      );
      pins[pinIdx] = updatedPin;
      await _saveLocalPins(pins);

      final baseDate = targetUser.isExpired ? DateTime.now() : targetUser.expirationDate;
      final newExpiration = baseDate.add(Duration(days: pin.days));

      if (targetUser.isFamilyAdmin && targetUser.isPartOfFamily) {
        await renewFamilyGroup(targetUser.effectiveFamilyId, pin.days);
      } else {
        await updateClientUser(targetUser.id, {
          'expirationDate': newExpiration.toIso8601String(),
          'isActive': true,
          if (pin.isVip) 'isVip': true,
        });
      }

      if (_currentUser?.id == targetUser.id) {
        _currentUser = _currentUser?.copyWith(
          expirationDate: newExpiration,
          isActive: true,
          isVip: pin.isVip ? true : _currentUser?.isVip,
        );
      }
      if (_currentActiveProfile?.id == targetUser.id) {
        _currentActiveProfile = _currentActiveProfile?.copyWith(
          expirationDate: newExpiration,
          isActive: true,
          isVip: pin.isVip ? true : _currentActiveProfile?.isVip,
        );
      }

      return AuthResponse(
        status: AuthStatus.success,
        user: _currentUser,
        message: '¡Suscripción renovada exitosamente por +${pin.days} días!',
      );
    } catch (e) {
      return AuthResponse(status: AuthStatus.error, message: 'Error procesando PIN: $e');
    }
  }

  static Future<List<String>> generateActivationPins({
    required int count,
    required int days,
    bool isVip = true,
  }) async {
    final existingPins = await getActivationPins();
    final List<String> newCodes = [];
    final random = Random();

    for (int i = 0; i < count; i++) {
      final suffix = random.nextInt(9000) + 1000;
      final code = 'AMEY-${days}D-$suffix';
      final pin = ActivationPinModel(
        code: code,
        days: days,
        isVip: isVip,
        isUsed: false,
        createdAt: DateTime.now(),
      );
      existingPins.insert(0, pin);
      newCodes.add(code);
    }

    await _saveLocalPins(existingPins);
    return newCodes;
  }

  static Future<List<ActivationPinModel>> getActivationPins() async {
    if (isFirebaseAvailable) {
      try {
        final snap = await FirebaseFirestore.instance
            .collection(_pinsCollection)
            .orderBy('createdAt', descending: true)
            .get()
            .timeout(const Duration(seconds: 4));
        if (snap.docs.isNotEmpty) {
          return snap.docs.map((d) => ActivationPinModel.fromMap(d.data())).toList();
        }
      } catch (_) {}
    }
    final prefs = await SharedPreferences.getInstance();
    final jsonStr = prefs.getString(_kActivationPinsKey);
    if (jsonStr == null || jsonStr.isEmpty) {
      final cloudPins = await _fetchPinsFromCloud();
      if (cloudPins.isNotEmpty) {
        await _saveLocalPins(cloudPins);
        return cloudPins;
      }
      return [];
    }
    try {
      final list = jsonDecode(jsonStr) as List;
      return list.map((m) => ActivationPinModel.fromMap(Map<String, dynamic>.from(m))).toList();
    } catch (_) {
      return [];
    }
  }

  static Stream<List<ActivationPinModel>> getActivationPinsStream() {
    final controller = StreamController<List<ActivationPinModel>>.broadcast();
    getActivationPins().then((list) {
      if (!controller.isClosed) controller.add(list);
    });
    final sub = _localPinsStreamController.stream.listen((list) {
      if (!controller.isClosed) controller.add(list);
    });
    controller.onCancel = () => sub.cancel();
    return controller.stream;
  }

  static Future<void> _saveLocalPins(List<ActivationPinModel> pins) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode(pins.map((p) => p.toMap()).toList());
    await prefs.setString(_kActivationPinsKey, encoded);
    _localPinsStreamController.add(pins);
    _syncPinsToCloud(pins);

    if (isFirebaseAvailable) {
      try {
        for (final p in pins) {
          await FirebaseFirestore.instance
              .collection(_pinsCollection)
              .doc(p.code)
              .set(p.toMap(), SetOptions(merge: true));
        }
      } catch (_) {}
    }
  }

  static Future<AuthResponse> simulateAutomaticPayment({
    required String userId,
    required int days,
    String paymentMethod = 'Pago Automático 24/7',
  }) async {
    try {
      final users = await _getLocalUsers();
      final idx = users.indexWhere((u) => u.id == userId);
      if (idx == -1) {
        return AuthResponse(status: AuthStatus.error, message: 'Usuario no encontrado.');
      }

      UserModel user = users[idx];
      final baseDate = user.isExpired ? DateTime.now() : user.expirationDate;
      final newExpiration = baseDate.add(Duration(days: days));

      if (user.isFamilyAdmin && user.isPartOfFamily) {
        await renewFamilyGroup(user.effectiveFamilyId, days);
      } else {
        await updateClientUser(user.id, {
          'expirationDate': newExpiration.toIso8601String(),
          'isActive': true,
        });
      }

      if (_currentUser?.id == user.id) {
        _currentUser = _currentUser?.copyWith(
          expirationDate: newExpiration,
          isActive: true,
        );
      }

      return AuthResponse(
        status: AuthStatus.success,
        user: _currentUser,
        message: '¡Pago recibido vía $paymentMethod! Suscripción extendida +$days días.',
      );
    } catch (e) {
      return AuthResponse(status: AuthStatus.error, message: 'Error al procesar pago: $e');
    }
  }

  static Future<bool> requestHardwareReset(String userId) async {
    try {
      if (isFirebaseAvailable) {
        await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).update({
          'hardwareResetRequested': true,
          'requestedAt': FieldValue.serverTimestamp(),
        });
      } else {
        final users = await _getLocalUsers();
        final idx = users.indexWhere((u) => u.id == userId);
        if (idx != -1) {
          users[idx] = users[idx].copyWith(hardwareResetRequested: true);
          await _saveLocalUsers(users);
        }
      }
      return true;
    } catch (e) {
      debugPrint('Error solicitando reset de hardware: $e');
      return false;
    }
  }

  static Future<bool> adminResetHardware(String userId) async {
    try {
      if (isFirebaseAvailable) {
        await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).update({
          'registeredHardwareId': null,
          'deviceName': null,
          'hardwareResetRequested': false,
          'hardwareResetToken': null,
        });
      } else {
        final users = await _getLocalUsers();
        final idx = users.indexWhere((u) => u.id == userId);
        if (idx != -1) {
          users[idx] = users[idx].copyWith(
            registeredHardwareId: null,
            deviceName: null,
            hardwareResetRequested: false,
            hardwareResetToken: null,
          );
          await _saveLocalUsers(users);
        }
      }
      return true;
    } catch (e) {
      debugPrint('Error reseteando hardware: $e');
      return false;
    }
  }

  static Future<String?> adminGenerateExpressPin(String userId) async {
    try {
      final pin = (Random().nextInt(9000) + 1000).toString();
      if (isFirebaseAvailable) {
        await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).update({
          'hardwareResetToken': pin,
          'hardwareResetRequested': false,
        });
        return pin;
      } else {
        final users = await _getLocalUsers();
        final idx = users.indexWhere((u) => u.id == userId);
        if (idx != -1) {
          users[idx] = users[idx].copyWith(hardwareResetToken: pin);
          await _saveLocalUsers(users);
          return pin;
        }
        return null;
      }
    } catch (e) {
      debugPrint('Error generando PIN express: $e');
      return null;
    }
  }

  static Future<AuthResponse> unlockWithExpressPin({
    required String userId,
    required String pin,
  }) async {
    try {
      final hardwareId = await getDeviceHardwareId();
      if (isFirebaseAvailable) {
        final doc = await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).get();
        if (!doc.exists) {
          return AuthResponse(status: AuthStatus.error, message: 'Usuario no encontrado.');
        }
        final user = UserModel.fromMap(doc.id, doc.data()!);
        if (user.hardwareResetToken != pin.trim()) {
          return AuthResponse(status: AuthStatus.error, message: 'PIN express incorrecto o ya expirado.');
        }

        await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).update({
          'registeredHardwareId': hardwareId,
          'deviceName': 'Equipo Vinculado Express',
          'hardwareResetRequested': false,
          'hardwareResetToken': null,
          'lastActiveAt': FieldValue.serverTimestamp(),
        });
        _currentUser = user.copyWith(registeredHardwareId: hardwareId);
        _currentActiveProfile = _currentUser;
        await _saveSession(user.id);
        unawaited(DvrRecordingService.reloadForActiveProfile());
        return AuthResponse(status: AuthStatus.success, user: _currentUser, message: '¡Hardware desbloqueado!');
      } else {
        final users = await _getLocalUsers();
        final idx = users.indexWhere((u) => u.id == userId);
        if (idx == -1) return AuthResponse(status: AuthStatus.error, message: 'Usuario no encontrado.');

        UserModel user = users[idx];
        if (user.hardwareResetToken != pin.trim()) {
          return AuthResponse(status: AuthStatus.error, message: 'PIN express incorrecto.');
        }

        user = user.copyWith(
          registeredHardwareId: hardwareId,
          deviceName: 'Equipo Vinculado Express',
          hardwareResetRequested: false,
          hardwareResetToken: null,
        );
        users[idx] = user;
        await _saveLocalUsers(users);
        _currentUser = user;
        _currentActiveProfile = user;
        await _saveSession(user.id);
        unawaited(DvrRecordingService.reloadForActiveProfile());
        return AuthResponse(status: AuthStatus.success, user: _currentUser, message: '¡Hardware desbloqueado!');
      }
    } catch (e) {
      return AuthResponse(status: AuthStatus.error, message: 'Error al canjear PIN: $e');
    }
  }

  static Stream<UserModel?> listenToUserRealtime(String userId) {
    final cleanId = userId.trim();
    if (isFirebaseAvailable) {
      return FirebaseFirestore.instance
          .collection(_usersCollection)
          .doc(cleanId)
          .snapshots()
          .map((doc) => doc.exists ? UserModel.fromMap(doc.id, doc.data()!) : null);
    } else {
      final controller = StreamController<UserModel?>.broadcast();
      _getLocalUsers().then((list) {
        if (!controller.isClosed) {
          final idx = list.indexWhere((u) => u.id == cleanId);
          controller.add(idx != -1 ? list[idx] : (_currentUser?.id == cleanId ? _currentUser : null));
        }
      });

      final sub = _localUsersStreamController.stream.listen((allUsers) {
        if (!controller.isClosed) {
          final idx = allUsers.indexWhere((u) => u.id == cleanId);
          controller.add(idx != -1 ? allUsers[idx] : (_currentUser?.id == cleanId ? _currentUser : null));
        }
      });

      Timer? pollTimer;
      pollTimer = Timer.periodic(const Duration(milliseconds: 3500), (_) async {
        if (controller.isClosed) {
          pollTimer?.cancel();
          return;
        }
        try {
          final cloudUsers = await _fetchUsersFromCloud();
          if (cloudUsers.isNotEmpty) {
            final idx = cloudUsers.indexWhere((u) => u.id == cleanId);
            if (idx != -1 && !controller.isClosed) {
              controller.add(cloudUsers[idx]);
            }
          }
        } catch (_) {}
      });

      controller.onCancel = () {
        sub.cancel();
        pollTimer?.cancel();
      };
      return controller.stream;
    }
  }

  static Stream<List<UserModel>> getUsersStream() {
    if (isFirebaseAvailable) {
      return FirebaseFirestore.instance
          .collection(_usersCollection)
          .snapshots()
          .map((snap) => snap.docs.map((d) => UserModel.fromMap(d.id, d.data())).toList());
    } else {
      final controller = StreamController<List<UserModel>>.broadcast();
      _getLocalUsers().then((list) {
        if (!controller.isClosed) controller.add(list);
      });
      final sub = _localUsersStreamController.stream.listen((list) {
        if (!controller.isClosed) controller.add(list);
      });
      controller.onCancel = () => sub.cancel();
      return controller.stream;
    }
  }

  static Future<void> createClientUser(UserModel newUser) async {
    final normalizedUser = newUser.copyWith(
      username: normalizeUppercaseUsername(newUser.username),
    );
    if (isFirebaseAvailable) {
      await FirebaseFirestore.instance
          .collection(_usersCollection)
          .doc(normalizedUser.id)
          .set(normalizedUser.toMap());
    } else {
      final list = await _getLocalUsers();
      list.add(normalizedUser);
      await _saveLocalUsers(list);
    }
  }

  static Future<void> deleteClientUser(String userId) async {
    if (isFirebaseAvailable) {
      await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).delete();
    } else {
      final list = await _getLocalUsers();
      list.removeWhere((u) => u.id == userId);
      await _saveLocalUsers(list);
    }
  }

  static Future<void> updateClientUser(String userId, Map<String, dynamic> updates) async {
    if (isFirebaseAvailable) {
      await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).update(updates);
      if (_currentUser?.id == userId) {
        final doc = await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).get();
        if (doc.exists) {
          _currentUser = UserModel.fromMap(doc.id, doc.data()!);
        }
      }
      if (_currentActiveProfile?.id == userId) {
        final doc = await FirebaseFirestore.instance.collection(_usersCollection).doc(userId).get();
        if (doc.exists) {
          _currentActiveProfile = UserModel.fromMap(doc.id, doc.data()!);
        }
      }
    } else {
      final list = await _getLocalUsers();
      final idx = list.indexWhere((u) => u.id == userId);
      if (idx != -1) {
        final currentMap = list[idx].toMap();
        currentMap.addAll(updates);
        list[idx] = UserModel.fromMap(userId, currentMap);
        await _saveLocalUsers(list);
        if (_currentUser?.id == userId) {
          _currentUser = list[idx];
        }
        if (_currentActiveProfile?.id == userId) {
          _currentActiveProfile = list[idx];
        }
      }
    }
  }

  static Future<void> _saveSession(String userId) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSessionUserKey, userId);
  }

  /// Mantiene la sesión activa al minimizar/volver del botón Home (tanto clientes como admin)
  static Future<UserModel?> checkAutoLogin() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getString(_kSessionUserKey);
      if (userId == null || userId.isEmpty) return null;

      final hardwareId = await getDeviceHardwareId();
      final savedActiveProfileId = prefs.getString(_kActiveProfileKey);

      if (isFirebaseAvailable) {
        final doc = await FirebaseFirestore.instance
            .collection(_usersCollection)
            .doc(userId)
            .get()
            .timeout(const Duration(seconds: 5));
        if (!doc.exists) return null;

        final user = UserModel.fromMap(doc.id, doc.data()!);
        if (!user.isActive || (!user.isAdmin && user.isExpired)) {
          await logout();
          return null;
        }

        if (!user.isAdmin && user.username.trim().toUpperCase() != 'DEMO' && user.registeredHardwareId != hardwareId) {
          await logout();
          return null;
        }

        _currentUser = user;
        if (savedActiveProfileId != null && savedActiveProfileId.isNotEmpty) {
          final members = await getFamilyMembers(user.effectiveFamilyId);
          final pMatch = members.where((m) => m.id == savedActiveProfileId);
          _currentActiveProfile = pMatch.isNotEmpty ? pMatch.first : user;
        } else {
          _currentActiveProfile = user;
        }
        unawaited(DvrRecordingService.reloadForActiveProfile());
        return user;
      } else {
        final users = await _getLocalUsers();
        final match = users.where((u) => u.id == userId);
        if (match.isEmpty) return null;

        final user = match.first;
        if (!user.isActive || (!user.isAdmin && user.isExpired)) {
          await logout();
          return null;
        }

        if (!user.isAdmin && user.username.trim().toUpperCase() != 'DEMO' && user.registeredHardwareId != hardwareId) {
          await logout();
          return null;
        }

        _currentUser = user;
        if (savedActiveProfileId != null && savedActiveProfileId.isNotEmpty) {
          final members = await getFamilyMembers(user.effectiveFamilyId);
          final pMatch = members.where((m) => m.id == savedActiveProfileId);
          _currentActiveProfile = pMatch.isNotEmpty ? pMatch.first : user;
        } else {
          _currentActiveProfile = user;
        }
        unawaited(DvrRecordingService.reloadForActiveProfile());
        return user;
      }
    } catch (e) {
      return null;
    }
  }

  static Future<void> logout() async {
    _currentUser = null;
    _currentActiveProfile = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kSessionUserKey);
    await prefs.remove(_kActiveProfileKey);
    unawaited(DvrRecordingService.reloadForActiveProfile());
  }

  static Future<List<UserModel>> _getLocalUsers() async {
    final prefs = await SharedPreferences.getInstance();
    final rawJson = prefs.getString(_kLocalUsersDbKey);
    if (rawJson == null || rawJson.isEmpty) {
      final cloudUsers = await _fetchUsersFromCloud();
      if (cloudUsers.isNotEmpty) {
        await _saveLocalUsers(cloudUsers);
        return cloudUsers;
      }
      return [];
    }

    try {
      final List decoded = jsonDecode(rawJson);
      return decoded.map((m) => UserModel.fromMap(m['id'] ?? '', m as Map<String, dynamic>)).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _saveLocalUsers(List<UserModel> users) async {
    final prefs = await SharedPreferences.getInstance();
    final mapped = users.map((u) {
      final m = u.toMap();
      m['id'] = u.id;
      return m;
    }).toList();

    await prefs.setString(_kLocalUsersDbKey, jsonEncode(mapped));
    _localUsersStreamController.add(users);
    _syncUsersToCloud(users);
  }

  static Future<void> _saveLocalUser(UserModel user) async {
    final users = await _getLocalUsers();
    final idx = users.indexWhere((u) => u.id == user.id);
    if (idx != -1) {
      users[idx] = user;
    } else {
      users.add(user);
    }
    await _saveLocalUsers(users);
  }

  static void _syncUsersToCloud(List<UserModel> users) {
    try {
      final payload = jsonEncode(users.map((u) {
        final m = u.toMap();
        m['id'] = u.id;
        return m;
      }).toList());

      http.put(
        Uri.parse('$_cloudSyncBaseUrl/users.json'),
        headers: {'Content-Type': 'application/json'},
        body: payload,
      ).timeout(const Duration(seconds: 4)).then((_) {}).catchError((_) {});
    } catch (_) {}
  }

  static Future<List<UserModel>> _fetchUsersFromCloud() async {
    try {
      final res = await http.get(
        Uri.parse('$_cloudSyncBaseUrl/users.json'),
      ).timeout(const Duration(seconds: 4));

      if (res.statusCode == 200 && res.body.isNotEmpty && res.body != 'null') {
        final decoded = jsonDecode(res.body);
        if (decoded is List) {
          return decoded.whereType().map((m) {
            final map = Map<String, dynamic>.from(m);
            return UserModel.fromMap(map['id'] ?? '', map);
          }).toList();
        } else if (decoded is Map) {
          final list = <UserModel>[];
          decoded.forEach((key, val) {
            if (val is Map) {
              final map = Map<String, dynamic>.from(val);
              list.add(UserModel.fromMap(map['id'] ?? key.toString(), map));
            }
          });
          return list;
        }
      }
    } catch (_) {}
    return [];
  }

  static void _syncPinsToCloud(List<ActivationPinModel> pins) {
    try {
      final payload = jsonEncode(pins.map((p) => p.toMap()).toList());
      http.put(
        Uri.parse('$_cloudSyncBaseUrl/pins.json'),
        headers: {'Content-Type': 'application/json'},
        body: payload,
      ).timeout(const Duration(seconds: 4)).then((_) {}).catchError((_) {});
    } catch (_) {}
  }

  static Future<List<ActivationPinModel>> _fetchPinsFromCloud() async {
    try {
      final res = await http.get(
        Uri.parse('$_cloudSyncBaseUrl/pins.json'),
      ).timeout(const Duration(seconds: 4));

      if (res.statusCode == 200 && res.body.isNotEmpty && res.body != 'null') {
        final decoded = jsonDecode(res.body);
        if (decoded is List) {
          return decoded.whereType().map((m) {
            return ActivationPinModel.fromMap(Map<String, dynamic>.from(m));
          }).toList();
        }
      }
    } catch (_) {}
    return [];
  }

  // ============================================================
  // REGISTRO CORPORATIVO EN MAYÚSCULAS CON CANDADO ESTRICTO POR HARDWARE ID
  // ============================================================
  static Future<AuthResponse> registerUser(
    String firstName,
    String lastName,
    String password, {
    String email = '',
    String phone = '',
    String whatsappHandle = '',
  }) async {
    try {
      final cleanFirst = normalizeUppercaseUsername(firstName);
      final cleanLast = normalizeUppercaseUsername(lastName);
      final cleanPassword = password.trim();
      final cleanEmail = email.trim().toLowerCase();
      final cleanPhone = phone.replaceAll(RegExp(r'[^0-9]'), '');
      final cleanWaHandle = whatsappHandle.trim().toLowerCase();

      if (cleanFirst.isEmpty || cleanLast.isEmpty || cleanPassword.isEmpty) {
        return AuthResponse(
          status: AuthStatus.invalidCredentials,
          message: 'Por favor, llena todos los campos obligatorios.',
        );
      }

      if (cleanEmail.isEmpty || !cleanEmail.contains('@') || !cleanEmail.contains('.')) {
        return AuthResponse(
          status: AuthStatus.invalidCredentials,
          message: 'Ingresa un correo electrónico válido.',
        );
      }

      if (cleanPhone.length < 8) {
        return AuthResponse(
          status: AuthStatus.invalidCredentials,
          message: 'Ingresa tu número de WhatsApp con código de país (ej: 51999888777).',
        );
      }
      // Validación de unicidad: Correo, WhatsApp y @usuario (sin duplicados)
      if (isFirebaseAvailable) {
        try {
          final emailSnap = await FirebaseFirestore.instance
              .collection(_usersCollection)
              .where('email', isEqualTo: cleanEmail)
              .limit(1)
              .get(const GetOptions(source: Source.serverAndCache))
              .timeout(const Duration(seconds: 6));
          if (emailSnap.docs.isNotEmpty) {
            return AuthResponse(
              status: AuthStatus.invalidCredentials,
              message: '⛔ Este correo electrónico ya está registrado en otra cuenta.',
            );
          }

          final phoneSnap = await FirebaseFirestore.instance
              .collection(_usersCollection)
              .where('phone', isEqualTo: cleanPhone)
              .limit(1)
              .get(const GetOptions(source: Source.serverAndCache))
              .timeout(const Duration(seconds: 6));
          if (phoneSnap.docs.isNotEmpty) {
            return AuthResponse(
              status: AuthStatus.invalidCredentials,
              message: '⛔ Este número de WhatsApp ya está registrado en otra cuenta.',
            );
          }

          if (cleanWaHandle.isNotEmpty) {
            final waSnap = await FirebaseFirestore.instance
                .collection(_usersCollection)
                .where('whatsappHandle', isEqualTo: cleanWaHandle)
                .limit(1)
                .get(const GetOptions(source: Source.serverAndCache))
                .timeout(const Duration(seconds: 6));
            if (waSnap.docs.isNotEmpty) {
              return AuthResponse(
                status: AuthStatus.invalidCredentials,
                message: '⛔ Este usuario de WhatsApp ($cleanWaHandle) ya está registrado en otra cuenta.',
              );
            }
          }
        } catch (e) {
          debugPrint('⚠️ Error validando duplicados en Firestore: $e');
          return AuthResponse(
            status: AuthStatus.error,
            message: 'No se pudo validar tus datos con el servidor. Revisa tu conexión e intenta de nuevo.',
          );
        }
      }
  
      // 1. Obtenemos el Hardware ID fijo del equipo
      final hwId = await getDeviceHardwareId();
      final prefs = await SharedPreferences.getInstance();
      bool hasUsedTrial = prefs.getBool('trial_claimed_$hwId') ?? false;
      String existingUsernameOnDevice = prefs.getString('trial_username_$hwId') ?? '';

      // 2. Verificación INDEPENDIENTE #1: Colección 'users' en Firestore (servidor real)
      if (!hasUsedTrial && isFirebaseAvailable) {
        try {
          final hwCheck = await FirebaseFirestore.instance
              .collection(_usersCollection)
              .where('registeredHardwareId', isEqualTo: hwId)
              .limit(1)
              .get(const GetOptions(source: Source.serverAndCache))
              .timeout(const Duration(seconds: 8));
          if (hwCheck.docs.isNotEmpty) {
            hasUsedTrial = true;
            existingUsernameOnDevice = (hwCheck.docs.first.data()['username'] ?? '').toString().toUpperCase();
          }
        } catch (e) {
          debugPrint('⚠️ Error verificando Hardware ID en Firestore users: $e');
          return AuthResponse(
            status: AuthStatus.error,
            message: 'No se pudo verificar tu dispositivo con el servidor. Revisa tu internet e intenta nuevamente.',
          );
        }
      }

      // 3. Verificación INDEPENDIENTE #2: Bóveda 'claimed_trial_devices' en Firestore
      if (!hasUsedTrial && isFirebaseAvailable) {
        try {
          final trialDoc = await FirebaseFirestore.instance
              .collection(_trialsCollection)
              .doc(hwId)
              .get(const GetOptions(source: Source.serverAndCache))
              .timeout(const Duration(seconds: 6));
          if (trialDoc.exists) {
            hasUsedTrial = true;
            existingUsernameOnDevice = (trialDoc.data()?['username'] ?? '').toString().toUpperCase();
          }
        } catch (e) {
          debugPrint('Aviso leyendo claimed_trial_devices: $e');
        }
      }

      // 4. Verificación INDEPENDIENTE #3: Realtime Database (respaldo en la nube)
      if (!hasUsedTrial) {
        try {
          final rtdbRes = await http
              .get(Uri.parse('$_cloudSyncBaseUrl/claimed_trials/$hwId.json'))
              .timeout(const Duration(seconds: 5));
          if (rtdbRes.statusCode == 200 && rtdbRes.body.isNotEmpty && rtdbRes.body != 'null') {
            final decoded = jsonDecode(rtdbRes.body);
            if (decoded is Map) {
              hasUsedTrial = true;
              existingUsernameOnDevice = (decoded['username'] ?? '').toString().toUpperCase();
            }
          }
        } catch (_) {}
      }

      // 5. Verificación INDEPENDIENTE #4: Lista local/RTDB de usuarios
      if (!hasUsedTrial) {
        final localUsers = await _getLocalUsers();
        final match = localUsers.where((u) => u.registeredHardwareId == hwId);
        if (match.isNotEmpty) {
          hasUsedTrial = true;
          existingUsernameOnDevice = match.first.username.toUpperCase();
        }
      }

      // 6. CANDADO ESTRICTO: Si este Hardware ID ya existe en la BD, NO otorga 3 días gratis
      if (hasUsedTrial) {
        await prefs.setBool('trial_claimed_$hwId', true);
        if (existingUsernameOnDevice.isNotEmpty) {
          await prefs.setString('trial_username_$hwId', existingUsernameOnDevice);
        }
        final userHint = existingUsernameOnDevice.isNotEmpty
            ? ' (Usuario registrado: $existingUsernameOnDevice)'
            : '';
        return AuthResponse(
          status: AuthStatus.subscriptionExpired,
          message:
              '⛔ Este dispositivo ya utilizó su prueba gratuita única de 3 días$userHint. Inicia sesión con tu cuenta o contáctanos para adquirir tu PIN VIP.',
        );
      }

      // 7. Dispositivo 100% nuevo: generamos su usuario en MAYÚSCULAS y otorgamos los 3 días VIP únicos
      final String baseUsername = '${cleanFirst[0]}$cleanLast';
      final String finalUsername = await generateUniqueUppercaseUsername(baseUsername);
      final expirationDate = DateTime.now().add(const Duration(days: 3));

      final newUser = UserModel(
        id: isFirebaseAvailable
            ? FirebaseFirestore.instance.collection(_usersCollection).doc().id
            : 'user_${DateTime.now().millisecondsSinceEpoch}',
        username: finalUsername,
        password: cleanPassword,
        role: 'user',
        isActive: true,
        isVip: true,
        expirationDate: expirationDate,
        registeredHardwareId: hwId,
        deviceName: '${firstName.trim().toUpperCase()} ${lastName.trim().toUpperCase()}',
        email: cleanEmail,
        phone: cleanPhone,
        whatsappHandle: cleanWaHandle.isEmpty ? null : cleanWaHandle,
        emailVerified: false,
        whatsappVerified: false,
        maxScreens: 1,
        createdAt: DateTime.now(),
        lastActiveAt: DateTime.now(),
      );

      await createClientUser(newUser);
      // Envío automático y gratuito de correo de verificación (Firebase Auth)
      if (isFirebaseAvailable && cleanEmail.isNotEmpty) {
        try {
          final authPass = cleanPassword.length < 6 ? '${cleanPassword}00' : cleanPassword;
          final cred = await fb_auth.FirebaseAuth.instance
              .createUserWithEmailAndPassword(email: cleanEmail, password: authPass)
              .timeout(const Duration(seconds: 6));
          await cred.user?.sendEmailVerification();
        } catch (e) {
          debugPrint('Aviso enviando verificación de correo Firebase: $e');
        }
      }

      // 8. Sellamos el Hardware ID en local, Firestore y Realtime Database
      await prefs.setBool('trial_claimed_$hwId', true);
      await prefs.setString('trial_username_$hwId', finalUsername);

      final trialPayload = {
        'hardwareId': hwId,
        'userId': newUser.id,
        'username': finalUsername,
        'deviceName': newUser.deviceName,
        'claimedAt': DateTime.now().toIso8601String(),
      };

      if (isFirebaseAvailable) {
        try {
          await FirebaseFirestore.instance
              .collection(_trialsCollection)
              .doc(hwId)
              .set({
                ...trialPayload,
                'claimedAt': FieldValue.serverTimestamp(),
              })
              .timeout(const Duration(seconds: 5));
        } catch (_) {}
      }

      try {
        await http.put(
          Uri.parse('$_cloudSyncBaseUrl/claimed_trials/$hwId.json'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(trialPayload),
        ).timeout(const Duration(seconds: 4));
      } catch (_) {}

      return AuthResponse(
        status: AuthStatus.success,
        user: newUser,
        message: '¡Felicidades! Tu usuario es: $finalUsername. Tienes 3 días VIP de regalo.',
      );
    } catch (e) {
      return AuthResponse(status: AuthStatus.error, message: 'Error creando cuenta: $e');
    }
  }
  /// Permite al cliente solicitar cambio de correo/WhatsApp sin editar directamente su ficha
  static Future<bool> requestDataUpdate({
    required String userId,
    required String note,
  }) async {
    try {
      await updateClientUser(userId, {
        'dataUpdateRequested': true,
        'pendingDataUpdateNote': note.trim(),
      });
      return true;
    } catch (e) {
      debugPrint('Error solicitando actualización de datos: $e');
      return false;
    }
  }

  /// Permite al Admin marcar WhatsApp verificado y/o actualizar datos aprobados
  static Future<bool> adminUpdateContactData({
    required String userId,
    String? email,
    String? phone,
    String? whatsappHandle,
    bool? whatsappVerified,
    bool? emailVerified,
  }) async {
    try {
      final Map<String, dynamic> updates = {
        'dataUpdateRequested': false,
        'pendingDataUpdateNote': null,
      };
      if (email != null) updates['email'] = email.trim().toLowerCase();
      if (phone != null) updates['phone'] = phone.replaceAll(RegExp(r'[^0-9]'), '');
      if (whatsappHandle != null) updates['whatsappHandle'] = whatsappHandle.trim();
      if (whatsappVerified != null) updates['whatsappVerified'] = whatsappVerified;
      if (emailVerified != null) updates['emailVerified'] = emailVerified;

      await updateClientUser(userId, updates);
      return true;
    } catch (e) {
      debugPrint('Error actualizando contacto desde Admin: $e');
      return false;
    }
  }
}