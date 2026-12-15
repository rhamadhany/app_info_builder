import 'dart:io';

import 'package:yaml/yaml.dart';

/// Generator configuration.
///
/// Resolved from (highest priority last):
/// 1. Defaults (constants in this class)
/// 2. `app_info.yaml` at the project root
/// 3. CLI args
class AppInfoConfig {
  /// Dart class name to generate.
  /// Example: `MyAppInfo`, `BuildInfo`.
  final String className;

  /// Output path relative to the project root.
  final String outputPath;

  /// Active build flavor (e.g. `prod`, `staging`, `itest`).
  /// When set, flavor-specific `AndroidManifest.xml` and `productFlavors`
  /// (`manifestPlaceholders`, `applicationIdSuffix`, `versionNameSuffix`) are
  /// resolved automatically.
  final String? flavor;

  /// When set, overrides `appName` read from `AndroidManifest.xml`.
  final String? appNameOverride;

  /// When set, overrides `packageName` read from `build.gradle.kts`
  /// (Android-only). Useful for non-Android host projects that want a
  /// stable, explicit package identifier.
  final String? packageNameOverride;

  /// When set, overrides `version` read from `pubspec.yaml`.
  final String? versionOverride;

  /// When set, overrides `buildNumber` read from `pubspec.yaml`.
  final String? buildNumberOverride;

  /// Include `gitHash` in the output.
  final bool includeGitHash;

  /// Include `buildTimestamp` (UTC ISO 8601) in the output.
  final bool includeBuildTimestamp;

  /// Custom extra fields — key: field name (String const), value: literal.
  /// Example: `{'buildFlavor': 'production'}`.
  final Map<String, String> extraFields;

  const AppInfoConfig({
    this.className = 'AppInfo',
    this.outputPath = 'lib/generated/app_info.dart',
    this.flavor,
    this.appNameOverride,
    this.packageNameOverride,
    this.versionOverride,
    this.buildNumberOverride,
    this.includeGitHash = false,
    this.includeBuildTimestamp = false,
    this.extraFields = const {},
  });

  AppInfoConfig copyWith({
    String? className,
    String? outputPath,
    String? flavor,
    String? appNameOverride,
    String? packageNameOverride,
    String? versionOverride,
    String? buildNumberOverride,
    bool? includeGitHash,
    bool? includeBuildTimestamp,
    Map<String, String>? extraFields,
  }) {
    return AppInfoConfig(
      className: className ?? this.className,
      outputPath: outputPath ?? this.outputPath,
      flavor: flavor ?? this.flavor,
      appNameOverride: appNameOverride ?? this.appNameOverride,
      packageNameOverride: packageNameOverride ?? this.packageNameOverride,
      versionOverride: versionOverride ?? this.versionOverride,
      buildNumberOverride: buildNumberOverride ?? this.buildNumberOverride,
      includeGitHash: includeGitHash ?? this.includeGitHash,
      includeBuildTimestamp:
          includeBuildTimestamp ?? this.includeBuildTimestamp,
      extraFields: extraFields ?? this.extraFields,
    );
  }

  /// Read configuration from an `app_info.yaml` file.
  /// Returns the default config when the file is missing.
  static AppInfoConfig fromYamlFile(File file) {
    if (!file.existsSync()) return const AppInfoConfig();

    final doc = loadYaml(file.readAsStringSync());
    if (doc is! Map) return const AppInfoConfig();

    final map = Map<String, dynamic>.from(doc);

    return AppInfoConfig(
      className: (map['class_name'] as String?) ?? 'AppInfo',
      outputPath: (map['output'] as String?) ?? 'lib/generated/app_info.dart',
      flavor: map['flavor'] as String?,
      appNameOverride: map['app_name_override'] as String?,
      packageNameOverride: map['package_name_override'] as String?,
      versionOverride: map['version_override'] as String?,
      buildNumberOverride: map['build_number_override']?.toString(),
      includeGitHash: (map['include_git_hash'] as bool?) ?? false,
      includeBuildTimestamp:
          (map['include_build_timestamp'] as bool?) ?? false,
      extraFields: _parseExtraFields(map['extra_fields']),
    );
  }

  static Map<String, String> _parseExtraFields(dynamic raw) {
    if (raw is! Map) return const {};
    return raw.map((k, v) => MapEntry(k.toString(), v.toString()));
  }

  @override
  String toString() =>
      'AppInfoConfig(className: $className, outputPath: $outputPath, '
      'flavor: $flavor, '
      'appNameOverride: $appNameOverride, '
      'packageNameOverride: $packageNameOverride, '
      'versionOverride: $versionOverride, '
      'buildNumberOverride: $buildNumberOverride, '
      'includeGitHash: $includeGitHash, '
      'includeBuildTimestamp: $includeBuildTimestamp, '
      'extraFields: $extraFields)';
}
