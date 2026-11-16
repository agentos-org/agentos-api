import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Rules for generating the id (hashid) of an app model.
///
/// When a third-party app registers a model, the gateway generates a deterministic
/// 12-character hex hashid from `bundleId + name` (the first 12 characters of SHA-256, the same shape as local / platform model ids),
/// and returns it to the caller on successful registration. This hashid is also:
///
/// - the `id` in `GET /modelkit/models` and `GET /modelkit/app-models`;
/// - the path parameter of `PUT` / `DELETE` / `toggle /modelkit/app-models/<id>`;
/// - the `model` in requests to proxy routes such as chat / embedding / ...
///
/// By default the model names registered by one app are assumed to be distinct, so registering a model with the same name again in the same app
/// yields the same hashid (idempotent); even with the same name, different apps get different hashids.
class AppModelId {
  AppModelId._();

  /// Length of the hashid (number of hex characters).
  static const int hashLength = 12;

  /// Maximum length of a bundleId.
  static const int maxBundleIdLength = 128;

  static final RegExp _allowedChars = RegExp(r'^[A-Za-z0-9._-]+$');
  static final RegExp _hashPattern = RegExp(r'^[0-9a-f]{12}$');

  /// Whether [bundleId] matches `[A-Za-z0-9._-]{1,128}`.
  ///
  /// This character set does not contain `:`, so the `bundleId:name` concatenation in [generate] is unambiguous.
  static bool isValidBundleId(String bundleId) =>
      bundleId.length <= maxBundleIdLength && _allowedChars.hasMatch(bundleId);

  /// Whether [id] has the shape of a hashid produced by [generate] (12 lowercase hex characters).
  static bool isHashId(String id) => _hashPattern.hasMatch(id);

  /// Generate the hashid of an app model from [bundleId] and [name]:
  /// the first [hashLength] hex characters of `sha256("<bundleId>:<name>")`.
  ///
  /// Both parameters are trimmed first; name is case-sensitive.
  static String generate({required String bundleId, required String name}) {
    final input = '${bundleId.trim()}:${name.trim()}';
    return sha256
        .convert(utf8.encode(input))
        .toString()
        .substring(0, hashLength);
  }

  /// Message shown when the bundleId is invalid (used in the 400 response).
  static String bundleIdRequirement(String bundleId) =>
      'bundleId "$bundleId" cannot be used to register app models: '
      'only 1-$maxBundleIdLength characters of [A-Za-z0-9._-] are allowed';
}
