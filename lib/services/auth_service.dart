// lib/services/auth_service.dart
// Auth facade for the app. Supports local guest auth plus real OAuth 2.0 /
// OIDC login against the F3 Nation auth server (auth2.f3nation.com today,
// the new provider at auth.f3nation.com/api/auth next; Authorization
// Code + PKCE), and exposes future Slack/email entry points
// without coupling UI to one backend.

import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_appauth/flutter_appauth.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../models/auth_models.dart';
import '../utils/single_flight.dart';

abstract class AuthService extends ChangeNotifier {
  AppUser? get currentUser;
  bool get isSignedIn;

  Future<void> load();
  Future<AppUser> continueAsGuest({String displayName = ''});
  Future<AppUser> signInWithSlack();
  Future<AppUser> signInWithEmail(String email);

  /// Signs in against the F3 Nation auth server (auth2.f3nation.com) via
  /// OAuth 2.0 Authorization Code + PKCE. Requires F3_OAUTH_CLIENT_ID to be
  /// set via --dart-define; throws [AuthUnavailableException] otherwise.
  Future<AppUser> signInWithF3Nation();

  /// Returns a valid F3 Nation access token for the signed-in user, silently
  /// refreshing it if it's expired or close to expiring. Returns null if the
  /// user has never signed in with F3 Nation.
  Future<String?> getF3AccessToken();

  /// Removes the F3 Nation link (clears stored tokens) without discarding
  /// the rest of the local profile — unlike [signOut], which clears
  /// everything, including the local guest identity.
  Future<void> unlinkF3Nation();

  Future<void> signOut();
}

class LocalAuthService extends AuthService {
  static const _keyCurrentUser = 'auth_current_user_v1';
  static const _uuid = Uuid();

  /// Whether F3 Nation sign-in is available in this build (a client ID was
  /// injected via --dart-define). UI uses this to show/hide the sign-in CTA.
  static bool get f3LoginAvailable => _f3ClientId.isNotEmpty;

  // ── F3 Nation OAuth (auth2.f3nation.com) ─────────────────────────────────
  // IMPORTANT: auth2, not auth. Per Tackle (2026-07-15): auth.f3nation.com is
  // the OLD standalone auth server — do not use it. auth2.f3nation.com is the
  // monorepo apps/auth deployment (the code this was implemented against);
  // its discovery doc confirms /api/oauth/authorize + /api/oauth/token with
  // PKCE S256. Digital Weinke's client (digital-weinke) is registered as a
  // public client (F3-Nation/f3-nation#692, merged 2026-08-12) — PKCE-only,
  // no client_secret, per RFC 8252 (a secret can't stay confidential once
  // shipped in a compiled binary). Confirmed live end-to-end against
  // staging.auth2.f3nation.com with no secret sent on either the
  // authorization_code or refresh_token grant. Redirect URI must match
  // native config exactly (Android manifestPlaceholder / iOS
  // CFBundleURLTypes) and the value registered with the auth server.
  // Override with --dart-define=F3_AUTH_ISSUER=https://staging.auth2.f3nation.com
  // while testing against the staging client Tackle registered there.
  //
  // Move to the new F3 Nation sign-in provider (F3-Nation/f3-nation auth
  // epic #2111, replacing the 2026-11-05 "auth3 migrates you automatically"
  // plan): the new provider is a fresh Better Auth install at
  // auth.f3nation.com with issuer https://auth.f3nation.com/api/auth, and
  // it carries NO clients or tokens over from auth2. So the cutover is:
  //   1. A nation admin registers DW again on the new provider as a public
  //      ("browser or mobile app, stays signed in") client with this same
  //      redirect URI. Expect a NEW client id.
  //   2. Build with --dart-define=F3_AUTH_ISSUER=https://auth.f3nation.com/api/auth
  //      and the new F3_OAUTH_CLIENT_ID. Discovery handles an issuer with
  //      a path (<issuer>/.well-known/openid-configuration).
  //   3. Register the same URI as a post-logout redirect URI too: the
  //      new provider matches post_logout_redirect_uri exactly, and
  //      _endServerSession sends it.
  //   4. Every user signs in once; auth2 refresh tokens don't work there.
  // The API checks each token's iss and aud, so DW's client also needs API
  // access granted on the provider, and the API must accept the new
  // issuer before any new-provider token works. Never send
  // prompt=consent (no consent page); signInWithF3Nation only sends
  // prompt=login. The default below stays auth2 until prod is live.
  static const _f3Issuer = String.fromEnvironment(
    'F3_AUTH_ISSUER',
    defaultValue: 'https://auth2.f3nation.com',
  );
  static const _f3ClientId = String.fromEnvironment('F3_OAUTH_CLIENT_ID');
  static const _f3RedirectUri =
      'com.digitalweinke.f3nationapp:/oauth2redirect';
  // 'offline_access' explicitly requested for strict OIDC: the new
  // provider only issues a refresh token when
  // the client asks for this scope, rather than always including one.
  // Without it, getF3AccessToken()'s refresh path would have nothing to
  // refresh with once a user's access token naturally expires.
  static const _f3Scopes = ['openid', 'profile', 'email', 'offline_access'];

  static const _keyF3AccessToken = 'f3_oauth_access_token';
  static const _keyF3RefreshToken = 'f3_oauth_refresh_token';
  static const _keyF3IdToken = 'f3_oauth_id_token';
  static const _keyF3Expiry = 'f3_oauth_expiry';

  final _secureStorage = const FlutterSecureStorage();
  final _appAuth = const FlutterAppAuth();

  SharedPreferences? _prefs;
  AppUser? _currentUser;

  // One token refresh at a time. The auth server rotates refresh tokens and
  // treats a second use of the same one as a replay, revoking the whole
  // token family, so two API calls that both see an expired access token
  // must share a single refresh instead of each sending the old token.
  final _refreshFlight = SingleFlight<String?>();

  // Bumped whenever stored tokens are cleared (sign-out, unlink). A refresh
  // that started before the clear checks it before writing, so a late
  // response can't put tokens back after the user signed out.
  int _tokenGeneration = 0;

  @override
  AppUser? get currentUser => _currentUser;

  @override
  bool get isSignedIn => _currentUser != null;

  @override
  Future<void> load() async {
    _prefs = await SharedPreferences.getInstance();
    final raw = _prefs!.getString(_keyCurrentUser);
    if (raw == null || raw.isEmpty) return;

    try {
      _currentUser = AppUser.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      _currentUser = null;
    }
    notifyListeners();
  }

  @override
  Future<AppUser> continueAsGuest({String displayName = ''}) async {
    final user = AppUser.guest(
      id: 'guest_${_uuid.v4()}',
      displayName: displayName.trim(),
    );
    await _setCurrentUser(user);
    return user;
  }

  @override
  Future<AppUser> signInWithSlack() {
    throw const AuthUnavailableException(
      'Slack sign-in needs a backend OpenID Connect callback before it can be enabled.',
    );
  }

  @override
  Future<AppUser> signInWithEmail(String email) {
    throw const AuthUnavailableException(
      'Email sign-in needs a backend or auth provider before it can be enabled.',
    );
  }

  @override
  Future<AppUser> signInWithF3Nation() async {
    if (_f3ClientId.isEmpty) {
      throw const AuthUnavailableException(
        'F3 Nation sign-in is not configured. Set F3_OAUTH_CLIENT_ID '
        'via --dart-define.',
      );
    }

    final AuthorizationTokenResponse result;
    try {
      result = await _appAuth
          .authorizeAndExchangeCode(
            AuthorizationTokenRequest(
              _f3ClientId,
              _f3RedirectUri,
              issuer: _f3Issuer,
              scopes: _f3Scopes,
              // Force the account chooser / credential prompt so a new sign-in
              // never silently reuses the previous user's session.
              promptValues: const ['login'],
            ),
          )
          // Safety net: if the browser flow dies without ever calling back
          // (e.g. a hung tab was closed), release the caller so the UI can
          // recover instead of waiting forever.
          .timeout(const Duration(minutes: 3));
    } on FlutterAppAuthUserCancelledException {
      throw const AuthUnavailableException(
        'F3 Nation sign-in was cancelled.',
      );
    } on TimeoutException {
      throw const AuthUnavailableException(
        'F3 Nation sign-in timed out after 3 minutes. Close any stuck '
        'browser tabs and try again.',
      );
    } on FlutterAppAuthPlatformException catch (e) {
      // Surface the full platform error so it can be read/screenshotted —
      // this is the diagnostic detail (error code, description, OAuth error
      // body) that a generic message would hide.
      throw AuthUnavailableException(
        'F3 Nation sign-in failed.\n\n'
        'code: ${e.code}\n'
        'message: ${e.message}\n'
        'details: ${e.platformErrorDetails}',
      );
    } catch (e) {
      throw AuthUnavailableException('F3 Nation sign-in failed:\n$e');
    }

    final accessToken = result.accessToken;
    if (accessToken == null) {
      throw const AuthUnavailableException(
        'F3 Nation sign-in did not return an access token.',
      );
    }

    await _storeF3Tokens(
      accessToken: accessToken,
      refreshToken: result.refreshToken,
      idToken: result.idToken,
      expiry: result.accessTokenExpirationDateTime,
    );

    final claims =
        result.idToken != null ? _decodeJwtPayload(result.idToken!) : null;
    final sub = claims?['sub'] as String? ?? '';
    final f3Identity = LinkedIdentity(
      provider: AuthProvider.f3nation,
      providerUserId: sub,
      email: claims?['email'] as String? ?? '',
    );

    // Merge into the existing local user (e.g. the guest profile created at
    // welcome) rather than replacing it — this is linking an account, not
    // starting a new one, so AppProfileService.authUserId and everything
    // keyed off the existing id must keep working.
    final base = _currentUser ??
        AppUser.guest(id: 'guest_${_uuid.v4()}');
    final user = AppUser(
      id: base.id,
      displayName:
          base.displayName.isNotEmpty ? base.displayName : (claims?['name'] as String? ?? ''),
      email: base.email.isNotEmpty ? base.email : f3Identity.email,
      isGuest: base.isGuest,
      identities: [
        ...base.identities.where((i) => i.provider != AuthProvider.f3nation),
        f3Identity,
      ],
    );
    await _setCurrentUser(user);
    return user;
  }

  @override
  Future<String?> getF3AccessToken() async {
    final accessToken = await _secureStorage.read(key: _keyF3AccessToken);
    if (accessToken == null) return null;

    final expiryRaw = await _secureStorage.read(key: _keyF3Expiry);
    final expiry = expiryRaw != null ? DateTime.tryParse(expiryRaw) : null;
    if (!_isExpiring(expiry)) return accessToken;

    final refreshToken = await _secureStorage.read(key: _keyF3RefreshToken);
    if (refreshToken == null) return accessToken; // best effort, may be expired

    // A refresh needs a client id. Without one, AppAuth's native token request
    // throws an IllegalArgumentException ("clientId cannot be null or empty")
    // on Android's main thread — an *uncatchable* crash that kills the whole
    // app (our Dart try/catch below can't intercept it). Bail out with the
    // stored token instead. This also covers the case where a token is left in
    // secure storage from a build that had OAuth configured, but the current
    // build was compiled without F3_OAUTH_CLIENT_ID.
    if (_f3ClientId.isEmpty) return accessToken;

    return _refreshFlight.run(_refreshF3Token);
  }

  bool _isExpiring(DateTime? expiry) =>
      expiry == null ||
      expiry.isBefore(DateTime.now().add(const Duration(minutes: 1)));

  /// Runs inside [_refreshFlight]. Reads the stored tokens again rather than
  /// taking the caller's copies: a caller can read the old tokens, then
  /// reach here just after another refresh finished and rotated them, and
  /// sending that old refresh token would be a replay.
  Future<String?> _refreshF3Token() async {
    final generation = _tokenGeneration;
    final accessToken = await _secureStorage.read(key: _keyF3AccessToken);
    if (accessToken == null) return null;
    final expiryRaw = await _secureStorage.read(key: _keyF3Expiry);
    final expiry = expiryRaw != null ? DateTime.tryParse(expiryRaw) : null;
    if (!_isExpiring(expiry)) return accessToken; // already refreshed
    final refreshToken = await _secureStorage.read(key: _keyF3RefreshToken);
    if (refreshToken == null) return accessToken;
    try {
      final result = await _appAuth
          .token(
            TokenRequest(
              _f3ClientId,
              _f3RedirectUri,
              issuer: _f3Issuer,
              refreshToken: refreshToken,
              scopes: _f3Scopes,
            ),
          )
          // Without this, a stalled connection to the token endpoint hangs
          // this await forever — nothing throws, so callers (e.g.
          // ProfileScreen._fetch) sit in their loading state indefinitely
          // instead of falling back to the stale token below.
          .timeout(const Duration(seconds: 15));
      final refreshed = result.accessToken;
      if (refreshed == null) return accessToken;
      // Signed out or unlinked while the refresh was running: drop the
      // result rather than storing tokens for a session the user ended.
      if (generation != _tokenGeneration) return null;
      await _storeF3Tokens(
        accessToken: refreshed,
        refreshToken: result.refreshToken ?? refreshToken,
        idToken: result.idToken,
        expiry: result.accessTokenExpirationDateTime,
      );
      return refreshed;
    } catch (_) {
      // Refresh failed (revoked, expired refresh token, offline, ...) — hand
      // back the stale token rather than throwing; the caller's API call
      // will fail with 401 and can prompt a fresh sign-in.
      return accessToken;
    }
  }

  @override
  Future<void> unlinkF3Nation() async {
    await _endServerSession();
    await _clearF3Tokens();
    if (_currentUser == null) return;
    final remaining = _currentUser!.identities
        .where((i) => i.provider != AuthProvider.f3nation)
        .toList();
    await _setCurrentUser(AppUser(
      id: _currentUser!.id,
      displayName: _currentUser!.displayName,
      email: _currentUser!.email,
      isGuest: _currentUser!.isGuest,
      identities: remaining,
    ));
  }

  @override
  Future<void> signOut() async {
    await _endServerSession();
    _currentUser = null;
    notifyListeners();
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.remove(_keyCurrentUser);
    await _clearF3Tokens();
  }

  /// Ends the F3 Nation auth server's own browser session — without this,
  /// only this app's local tokens get cleared on sign-out, but the auth
  /// server's session cookie (set during the original browser-based
  /// sign-in) lives on. A later "Sign in with F3 Nation" then silently
  /// re-authenticates against that still-alive session without ever
  /// prompting for credentials again, even though signInWithF3Nation()
  /// already sends promptValues: ['login'] — the server has nothing to
  /// prompt past if the session was never actually ended.
  ///
  /// Mirrors what apps/me's own logout route does server-side
  /// (apps/auth/src/app/api/oauth/logout, confirmed by reading the
  /// monorepo source directly with Tackle 2026-07-30) — calls it via
  /// flutter_appauth's endSession rather than a raw HTTP GET so the same
  /// (non-ephemeral) browser session used at sign-in is reused here too;
  /// the auth server reads that session cookie server-side to know what
  /// to revoke, an ephemeral session would see no cookie and no-op.
  ///
  /// Best-effort and silently skipped on any failure — this local sign-out
  /// always proceeds regardless, so a failure here just means the
  /// server-side session lingers until its own expiry, same as before this
  /// method existed. flutter_appauth's EndSessionRequest correctly refuses
  /// to send postLogoutRedirectUrl without a paired idTokenHint — allowing
  /// that would let any caller trigger
  /// /api/oauth/logout?post_logout_redirect_uri= with no proof of
  /// identity, an open-redirect off the auth server's own logout endpoint.
  ///
  /// The server previously returned a null id_token on the
  /// authorization_code exchange (confirmed live 2026-07-30), which made
  /// this method no-op silently. Fixed server-side by
  /// F3-Nation/f3-nation#749 (2026-08-13) and #845 (2026-08-16), which added
  /// id_token issuance and nonce/auth_time persistence respectively — an
  /// apps/auth unit test now covers this exact case (public client,
  /// openid scope) and passes. This method should run for real now;
  /// re-verify live against a signed-in session before relying on it.
  ///
  /// Takes its endpoints from OIDC discovery (`issuer:`) first, same as
  /// [signInWithF3Nation] and [getF3AccessToken]'s refresh — the discovery
  /// document is the source of truth and can change without an app update
  /// (e.g. the move to the new provider). The hardcoded paths only run
  /// as a last-resort fallback if discovery itself fails (e.g. the
  /// `.well-known` document is briefly unreachable), not the primary path.
  // Last-resort endpoints for when discovery is unreachable. auth2 has a
  // bare-origin issuer and /api/oauth/* routes; the new provider's issuer
  // ends in /api/auth and its routes sit under it at /oauth2/*.
  static bool get _issuerIsNewProvider => _f3Issuer.endsWith('/api/auth');

  static AuthorizationServiceConfiguration get _fallbackServiceConfiguration =>
      _issuerIsNewProvider
          ? const AuthorizationServiceConfiguration(
              authorizationEndpoint: '$_f3Issuer/oauth2/authorize',
              tokenEndpoint: '$_f3Issuer/oauth2/token',
              endSessionEndpoint: '$_f3Issuer/oauth2/end-session',
            )
          : const AuthorizationServiceConfiguration(
              authorizationEndpoint: '$_f3Issuer/api/oauth/authorize',
              tokenEndpoint: '$_f3Issuer/api/oauth/token',
              endSessionEndpoint: '$_f3Issuer/api/oauth/logout',
            );

  Future<void> _endServerSession() async {
    if (_f3ClientId.isEmpty) return;
    final idToken = await _secureStorage.read(key: _keyF3IdToken);
    // EndSessionRequest requires idTokenHint and postLogoutRedirectUrl to
    // both be null or both be set — without an id token there's no way to
    // pass a redirect target either, so there'd be no way back into the
    // app; skip rather than strand the browser on the auth server's page.
    if (idToken == null) return;
    try {
      await _appAuth
          .endSession(
            EndSessionRequest(
              idTokenHint: idToken,
              postLogoutRedirectUrl: _f3RedirectUri,
              issuer: _f3Issuer,
            ),
          )
          .timeout(const Duration(seconds: 15));
      return;
    } catch (_) {
      // Discovery failed — fall through to the hardcoded last resort below
      // rather than giving up immediately.
    }
    try {
      await _appAuth
          .endSession(
            EndSessionRequest(
              idTokenHint: idToken,
              postLogoutRedirectUrl: _f3RedirectUri,
              serviceConfiguration: _fallbackServiceConfiguration,
            ),
          )
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      // Best-effort — see doc comment above.
    }
  }

  Future<void> _clearF3Tokens() {
    _tokenGeneration++;
    return Future.wait([
      _secureStorage.delete(key: _keyF3AccessToken),
      _secureStorage.delete(key: _keyF3RefreshToken),
      _secureStorage.delete(key: _keyF3IdToken),
      _secureStorage.delete(key: _keyF3Expiry),
    ]);
  }

  Future<void> _storeF3Tokens({
    required String accessToken,
    String? refreshToken,
    String? idToken,
    DateTime? expiry,
  }) {
    return Future.wait([
      _secureStorage.write(key: _keyF3AccessToken, value: accessToken),
      if (refreshToken != null)
        _secureStorage.write(key: _keyF3RefreshToken, value: refreshToken),
      if (idToken != null)
        _secureStorage.write(key: _keyF3IdToken, value: idToken),
      if (expiry != null)
        _secureStorage.write(
          key: _keyF3Expiry,
          value: expiry.toIso8601String(),
        ),
    ]);
  }

  /// Decodes a JWT's payload segment without verifying the signature — the
  /// token was already validated by the auth server; this is only used to
  /// read display claims (sub/name/email) client-side.
  Map<String, dynamic>? _decodeJwtPayload(String jwt) {
    final parts = jwt.split('.');
    if (parts.length != 3) return null;
    var payload = parts[1].replaceAll('-', '+').replaceAll('_', '/');
    payload = payload.padRight((payload.length + 3) ~/ 4 * 4, '=');
    try {
      return json.decode(utf8.decode(base64.decode(payload)))
          as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> _setCurrentUser(AppUser user) async {
    _currentUser = user;
    notifyListeners();
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setString(_keyCurrentUser, jsonEncode(user.toJson()));
  }
}
