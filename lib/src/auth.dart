import 'client.dart';
import 'signals.dart';

/// Authentication and reactive session manager for [DjongClient].
class DjongAuth {
  /// Underlying RPC client.
  final DjongClient client;

  /// RPC action name for login.
  final String loginAction;

  /// RPC action name for user registration.
  final String registerAction;

  /// RPC action name for logout.
  final String logoutAction;

  /// RPC action name for TOTP 2FA verification.
  final String verifyTotpAction;

  /// RPC action name for fetching the active session.
  final String meAction;

  /// Reactive session payload (`null` when signed out).
  final DjongSignal<Map<String, dynamic>?> session =
      DjongSignal<Map<String, dynamic>?>(null);

  /// Reactive indicator of an in-flight authentication request.
  final DjongSignal<bool> isLoading = DjongSignal<bool>(false);

  /// Creates a [DjongAuth] manager bound to [client] with configurable RPC action names.
  DjongAuth(
    this.client, {
    this.loginAction = 'auth.login',
    this.registerAction = 'auth.register',
    this.logoutAction = 'auth.logout',
    this.verifyTotpAction = 'auth.verifyTotp',
    this.meAction = 'auth.me',
  });

  /// True when both a session object and Bearer token are present.
  bool get isAuthenticated => session.value != null && client.token != null;

  /// Authenticates a user with [email] and [password].
  ///
  /// If the server response indicates TOTP 2FA is required (`requiresTotp: true`),
  /// the session remains unset until [verifyTotp] succeeds.
  Future<Map<String, dynamic>> login({
    required String email,
    required String password,
    Map<String, dynamic>? extra,
  }) async {
    return _runAuthCall(() async {
      final response = await client.call<Map<String, dynamic>>(
        loginAction,
        <String, dynamic>{
          'email': email,
          'password': password,
          if (extra != null) ...extra,
        },
      );
      _applyAuthResponse(response);
      return response;
    });
  }

  /// Registers a new user account.
  Future<Map<String, dynamic>> register({
    required String email,
    required String password,
    String? name,
    Map<String, dynamic>? extra,
  }) async {
    return _runAuthCall(() async {
      final response = await client.call<Map<String, dynamic>>(
        registerAction,
        <String, dynamic>{
          'email': email,
          'password': password,
          if (name != null) 'name': name,
          if (extra != null) ...extra,
        },
      );
      _applyAuthResponse(response);
      return response;
    });
  }

  /// Completes TOTP two-factor authentication using a 6-digit [code].
  Future<Map<String, dynamic>> verifyTotp({
    required String code,
    String? challengeToken,
    Map<String, dynamic>? extra,
  }) async {
    return _runAuthCall(() async {
      final response = await client.call<Map<String, dynamic>>(
        verifyTotpAction,
        <String, dynamic>{
          'code': code,
          if (challengeToken != null) 'challengeToken': challengeToken,
          if (extra != null) ...extra,
        },
      );
      _applyAuthResponse(response);
      return response;
    });
  }

  /// Fetches the current authenticated session from the server.
  Future<Map<String, dynamic>?> fetchSession() async {
    return _runAuthCall(() async {
      final response = await client.call<Map<String, dynamic>?>(meAction);
      if (response == null) {
        session.value = null;
        return null;
      }
      final extracted = _extractSession(response);
      session.value = extracted;
      return extracted;
    });
  }

  /// Signs out on the server (best effort) and clears local token and session state.
  Future<void> logout() async {
    await _runAuthCall(() async {
      try {
        if (client.token != null) {
          await client.call<dynamic>(logoutAction);
        }
      } finally {
        client.clearToken();
        session.value = null;
      }
    });
  }

  /// Disposes internal reactive signals.
  void dispose() {
    session.dispose();
    isLoading.dispose();
  }

  /// Executes [action] while keeping [isLoading] set to `true` for its duration.
  Future<T> _runAuthCall<T>(Future<T> Function() action) async {
    isLoading.value = true;
    try {
      return await action();
    } finally {
      isLoading.value = false;
    }
  }

  /// Applies an authentication [response] by updating the client token and [session] unless TOTP is required.
  void _applyAuthResponse(Map<String, dynamic> response) {
    final requiresTotp = response['requiresTotp'] == true ||
        response['requires_totp'] == true;
    if (requiresTotp) {
      return;
    }

    final token = _extractToken(response);
    if (token != null) {
      client.setToken(token);
    }

    session.value = _extractSession(response);
  }

  /// Extracts a non-empty Bearer token from [response], checking common token keys.
  String? _extractToken(Map<String, dynamic> response) {
    final raw = response['token'] ??
        response['accessToken'] ??
        response['access_token'];
    if (raw is String && raw.isNotEmpty) {
      return raw;
    }
    return null;
  }

  /// Extracts the session or user payload map from an authentication [response].
  Map<String, dynamic> _extractSession(Map<String, dynamic> response) {
    final user = response['user'];
    if (user is Map<String, dynamic>) {
      return Map<String, dynamic>.from(user);
    }
    final sess = response['session'];
    if (sess is Map<String, dynamic>) {
      return Map<String, dynamic>.from(sess);
    }
    return Map<String, dynamic>.from(response);
  }
}
