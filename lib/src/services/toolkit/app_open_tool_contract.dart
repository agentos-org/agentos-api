import 'package:opentool_dart/opentool_schema.dart';

/// The App binding is deliberately the same as the AgentOS process-App RPC
/// declaration. It describes the App's own backend, not daemon dependencies.
class AppOpenToolDeclaration {
  const AppOpenToolDeclaration({
    required this.bundleId,
    required this.name,
    required this.version,
    required this.basePath,
    required this.discovery,
    required this.systemMethods,
  });

  final String bundleId;
  final String name;
  final String version;
  final String basePath;
  final String discovery;
  final Set<String> systemMethods;

  static final _bundleIdPattern = RegExp(
    r'^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$',
  );
  static final _safePath = RegExp(r'^/(?:[A-Za-z0-9._~-]+/)*[A-Za-z0-9._~-]*$');

  static bool validBundleId(String value) =>
      value.length <= 253 && _bundleIdPattern.hasMatch(value);

  static bool validMethod(String value) =>
      value.isNotEmpty &&
      value.length <= 256 &&
      value.trim() == value &&
      !value.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f);

  factory AppOpenToolDeclaration.fromJson(Map<String, dynamic> json) {
    final bundleId = json['bundleId'];
    final name = json['name'];
    final version = json['version'];
    final rpc = json['rpc'];
    if (bundleId is! String || !validBundleId(bundleId)) {
      throw const FormatException('Invalid App bundleId.');
    }
    if (name is! String ||
        name.trim() != name ||
        name.isEmpty ||
        name.length > 128 ||
        version is! String ||
        version.trim() != version ||
        version.isEmpty ||
        version.length > 128 ||
        rpc is! Map) {
      throw const FormatException(
        'Invalid App name, version, or rpc declaration.',
      );
    }
    final protocol = rpc['protocol'];
    final bindingVersion = rpc['version'];
    final basePath = rpc['basePath'] ?? '/opentool';
    final discovery = rpc['discovery'] ?? 'static';
    final rawMethods = rpc['systemMethods'] ?? const <Object>[];
    if (protocol != 'opentool' ||
        bindingVersion != 2 ||
        basePath is! String ||
        basePath.length > 512 ||
        !_safePath.hasMatch(basePath) ||
        basePath.split('/').any((part) => part == '.' || part == '..') ||
        (discovery != 'runtime' && discovery != 'static') ||
        rawMethods is! List) {
      throw const FormatException('Invalid AgentOS OpenTool App binding.');
    }
    final methods = <String>{};
    for (final method in rawMethods) {
      if (method is! String ||
          !validMethod(method) ||
          !methods.add(method) ||
          methods.length > 128) {
        throw const FormatException(
          'Invalid or duplicate systemMethods entry.',
        );
      }
    }
    if (discovery == 'static' && methods.isEmpty) {
      throw const FormatException(
        'App has not opted in to OpenTool discovery.',
      );
    }
    return AppOpenToolDeclaration(
      bundleId: bundleId,
      name: name,
      version: version,
      basePath: basePath,
      discovery: discovery as String,
      systemMethods: Set.unmodifiable(methods),
    );
  }

  bool allowsMethod(String method) =>
      validMethod(method) &&
      (discovery == 'runtime' && systemMethods.isEmpty ||
          systemMethods.contains(method));
}

class AppOpenToolFunction {
  const AppOpenToolFunction({required this.name, required this.description});
  final String name;
  final String description;

  Map<String, Object?> toJson() => {'name': name, 'description': description};

  factory AppOpenToolFunction.fromJson(Map<dynamic, dynamic> json) =>
      AppOpenToolFunction(
        name: json['name'] as String,
        description: json['description'] as String? ?? '',
      );
}

/// Parse with the same schema library as Desktop's ToolKit consumers. A bad
/// function cannot be silently advertised as a working Agent capability.
List<AppOpenToolFunction> parseAppOpenToolSchema(
  Map<String, dynamic> json,
  AppOpenToolDeclaration declaration,
) {
  final specVersion = json['opentool'];
  if (specVersion != '1.0.0' && specVersion != '1.1.0') {
    throw const FormatException('Unsupported OpenTool schema version.');
  }
  final spec = OpenTool.fromJson(json);
  if (spec.functions.length > 128) {
    throw const FormatException('Too many App OpenTool functions.');
  }
  final seen = <String>{};
  final result = <AppOpenToolFunction>[];
  for (final function in spec.functions) {
    if (!AppOpenToolDeclaration.validMethod(function.name) ||
        !seen.add(function.name)) {
      throw const FormatException('Invalid or duplicate OpenTool function.');
    }
    if (declaration.allowsMethod(function.name)) {
      result.add(
        AppOpenToolFunction(
          name: function.name,
          description: function.description,
        ),
      );
    }
  }
  return List.unmodifiable(result);
}
