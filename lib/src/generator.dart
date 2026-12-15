import 'dart:io';

import 'config.dart';
import 'result.dart';

/// Build-time app info generator.
///
/// Only `pubspec.yaml` is required. Android-specific metadata is picked up
/// when the host project also contains:
/// - `android/app/src/main/AndroidManifest.xml` → `appName`
/// - `android/app/build.gradle.kts` → `packageName`
///
/// On non-Android host projects (iOS/macOS/Linux/Windows-only) those files
/// are absent and the generator emits cross-platform fields only, with safe
/// defaults for the Android-specific ones.
class AppInfoGenerator {
  static const String toolName = 'app_info_builder';
  static const String toolVersion = '0.1.1';

  /// Generate file app_info.dart from [projectRoot].
  ///
  /// Throw [AppInfoGenerationException] only when `pubspec.yaml` is missing.
  static AppInfoResult generate({
    required Directory projectRoot,
    AppInfoConfig config = const AppInfoConfig(),
  }) {
    final root = projectRoot.absolute.path;
    final sources = <String>[];
    final flavor = (config.flavor != null && config.flavor!.trim().isNotEmpty)
        ? config.flavor!.trim()
        : null;

    // 1. Version + build number from pubspec.yaml (required, cross-platform)
    final pubspecFile = File('$root/pubspec.yaml');
    if (!pubspecFile.existsSync()) {
      throw AppInfoGenerationException(
        'pubspec.yaml not found at ${pubspecFile.path}',
      );
    }
    sources.add('pubspec.yaml');
    final pubspecContent = pubspecFile.readAsStringSync();
    final versionMatch =
        RegExp(r'^version:\s*(\S+)', multiLine: true)
            .firstMatch(pubspecContent);
    final versionString = versionMatch?.group(1) ?? '0.0.0+0';
    final versionParts = versionString.split('+');
    var version = versionParts[0];
    var buildNumber = versionParts.length > 1 ? versionParts[1] : '0';

    // 2. Locate Android Gradle file (build.gradle.kts or build.gradle)
    final gradleKtsFile = File('$root/android/app/build.gradle.kts');
    final gradleGroovyFile = File('$root/android/app/build.gradle');
    final gradleFile = gradleKtsFile.existsSync()
        ? gradleKtsFile
        : (gradleGroovyFile.existsSync() ? gradleGroovyFile : null);
    final gradleContent = gradleFile?.readAsStringSync();
    final _GradleMetadata? gradleMeta = gradleContent != null
        ? _parseGradleMetadata(gradleContent, flavor: flavor)
        : null;

    // Apply version/buildNumber overrides or flavor versionNameSuffix
    if (config.versionOverride != null && config.versionOverride!.isNotEmpty) {
      version = config.versionOverride!;
    } else if (gradleMeta != null && gradleMeta.versionNameSuffix.isNotEmpty) {
      version = '$version${gradleMeta.versionNameSuffix}';
    }
    if (config.buildNumberOverride != null &&
        config.buildNumberOverride!.isNotEmpty) {
      buildNumber = config.buildNumberOverride!;
    }
    final fullVersion = '$version+$buildNumber';

    // 3. App name from AndroidManifest.xml (flavor-specific first, then main)
    String appName = 'Unknown';
    if (config.appNameOverride != null && config.appNameOverride!.isNotEmpty) {
      appName = config.appNameOverride!;
    } else {
      final manifestFile = _findManifestFile(root, flavor);
      if (manifestFile != null) {
        sources.add('AndroidManifest.xml');
        final manifestContent = manifestFile.readAsStringSync();
        final labelMatch = RegExp(r'android:label\s*=\s*"([^"]*)"')
            .firstMatch(manifestContent);
        final rawLabel = labelMatch?.group(1);
        if (rawLabel != null) {
          final placeholderResolved = _resolveManifestPlaceholders(
            rawLabel,
            gradleMeta?.manifestPlaceholders ?? const {},
          );
          appName = _resolveStringResource(
            placeholderResolved,
            root: root,
            flavor: flavor,
            stringResValues: gradleMeta?.stringResValues ?? const {},
            sources: sources,
          );
        }
      }
    }

    // 4. Package name from build.gradle(.kts) or override
    String packageName = config.packageNameOverride ?? 'com.example.unknown';
    if (config.packageNameOverride == null && gradleFile != null) {
      sources.add(gradleFile.uri.pathSegments.last);
      if (gradleMeta != null) {
        packageName = gradleMeta.packageName ?? 'com.example.unknown';
      }
    }

    // 5. Optional git hash
    String? gitHash;
    if (config.includeGitHash) {
      gitHash = _readGitHash(projectRoot);
    }

    // 6. Optional build timestamp
    String? buildTimestamp;
    if (config.includeBuildTimestamp) {
      buildTimestamp = DateTime.now().toUtc().toIso8601String();
    }

    // 7. Build the Dart source
    final content = _buildDartContent(
      className: config.className,
      sources: sources,
      appName: appName,
      packageName: packageName,
      version: version,
      buildNumber: buildNumber,
      fullVersion: fullVersion,
      flavor: flavor,
      gitHash: gitHash,
      buildTimestamp: buildTimestamp,
      extraFields: config.extraFields,
    );

    // 8. Write the file
    final outputFile = File('$root/${config.outputPath}');
    outputFile.parent.createSync(recursive: true);
    outputFile.writeAsStringSync(content);

    return AppInfoResult(
      outputPath: outputFile.path,
      className: config.className,
      appName: appName,
      packageName: packageName,
      version: version,
      buildNumber: buildNumber,
      fullVersion: fullVersion,
      flavor: flavor,
      gitHash: gitHash,
      buildTimestamp: buildTimestamp,
    );
  }

  static File? _findManifestFile(String root, String? flavor) {
    if (flavor != null) {
      final flavorManifest =
          File('$root/android/app/src/$flavor/AndroidManifest.xml');
      if (flavorManifest.existsSync()) return flavorManifest;
    }
    final mainManifest = File('$root/android/app/src/main/AndroidManifest.xml');
    return mainManifest.existsSync() ? mainManifest : null;
  }

  static String _resolveManifestPlaceholders(
    String value,
    Map<String, String> placeholders,
  ) {
    if (!value.contains(r'${') || placeholders.isEmpty) return value;
    return value.replaceAllMapped(RegExp(r'\$\{([A-Za-z0-9_.-]+)\}'), (m) {
      final key = m.group(1)!;
      return placeholders[key] ?? m.group(0)!;
    });
  }

  static _GradleMetadata _parseGradleMetadata(
    String content, {
    String? flavor,
  }) {
    final namespaceMatch =
        RegExp(r'namespace\s*=?\s*["\x27]([^"\x27]+)["\x27]')
            .firstMatch(content);
    final defaultBlock = _extractNamedBlock(content, 'defaultConfig') ?? '';
    final defaultAppId =
        RegExp(r'applicationId\s*=?\s*["\x27]([^"\x27]+)["\x27]')
            .firstMatch(defaultBlock)
            ?.group(1) ??
        RegExp(r'applicationId\s*=?\s*["\x27]([^"\x27]+)["\x27]')
            .firstMatch(content)
            ?.group(1);

    var packageName = defaultAppId ?? namespaceMatch?.group(1);
    var appIdSuffix = _extractStringProp(defaultBlock, 'applicationIdSuffix');
    var versionSuffix = _extractStringProp(defaultBlock, 'versionNameSuffix');
    final placeholders = <String, String>{}
      ..addAll(_extractPlaceholders(defaultBlock));
    final stringResValues = <String, String>{}
      ..addAll(_extractStringResValues(defaultBlock));

    final productFlavorsBlock = _extractNamedBlock(content, 'productFlavors');
    if (productFlavorsBlock != null) {
      final flavorBlocks = _extractFlavorBlocks(productFlavorsBlock);
      final targetFlavors = _resolveTargetFlavors(flavor, flavorBlocks);

      for (final flavorName in targetFlavors) {
        final fBlock = flavorBlocks[flavorName];
        if (fBlock == null) continue;

        final flavorAppId =
            RegExp(r'applicationId\s*=?\s*["\x27]([^"\x27]+)["\x27]')
                .firstMatch(fBlock)
                ?.group(1);
        if (flavorAppId != null) {
          packageName = flavorAppId;
        }
        final fAppIdSuffix = _extractStringProp(fBlock, 'applicationIdSuffix');
        if (fAppIdSuffix.isNotEmpty) {
          appIdSuffix = '$appIdSuffix$fAppIdSuffix';
        }
        final fVersionSuffix = _extractStringProp(fBlock, 'versionNameSuffix');
        if (fVersionSuffix.isNotEmpty) {
          versionSuffix = '$versionSuffix$fVersionSuffix';
        }
        placeholders.addAll(_extractPlaceholders(fBlock));
        stringResValues.addAll(_extractStringResValues(fBlock));
      }
    }

    if (packageName != null && appIdSuffix.isNotEmpty) {
      packageName = '$packageName$appIdSuffix';
    }

    return _GradleMetadata(
      packageName: packageName,
      versionNameSuffix: versionSuffix,
      manifestPlaceholders: placeholders,
      stringResValues: stringResValues,
    );
  }

  /// Determines which flavor blocks apply.
  ///
  /// When [flavor] is provided, matches exact name or camelCase dimension
  /// segments (e.g. `freeProd` -> `free`, `prod`).
  /// When [flavor] is null, falls back to `prod` / `production` (or the sole
  /// defined flavor) only for placeholder resolution if `defaultConfig` had
  /// none, without mutating packageName/versionSuffix unless matched.
  static List<String> _resolveTargetFlavors(
    String? flavor,
    Map<String, String> flavorBlocks,
  ) {
    if (flavorBlocks.isEmpty) return const [];
    if (flavor != null && flavor.isNotEmpty) {
      if (flavorBlocks.containsKey(flavor)) return [flavor];
      // Support multi-dimension camelCase variant flavor names like "freeProd"
      final segments = flavor
          .replaceAllMapped(RegExp(r'([A-Z])'), (m) => ' ${m.group(1)}')
          .trim()
          .split(RegExp(r'\s+'))
          .map((s) => s.toLowerCase())
          .toList();
      final matched = <String>[];
      for (final seg in segments) {
        for (final key in flavorBlocks.keys) {
          if (key.toLowerCase() == seg && !matched.contains(key)) {
            matched.add(key);
          }
        }
      }
      return matched;
    }

    // Fallback when no --flavor was passed: prefer prod/production or single flavor
    for (final candidate in const ['prod', 'production']) {
      if (flavorBlocks.containsKey(candidate)) return [candidate];
    }
    if (flavorBlocks.length == 1) {
      return [flavorBlocks.keys.first];
    }
    return const [];
  }

  static String _extractStringProp(String block, String propName) {
    return RegExp('$propName\\s*=?\\s*["\x27]([^"\x27]+)["\x27]')
            .firstMatch(block)
            ?.group(1) ??
        '';
  }

  static Map<String, String> _extractPlaceholders(String block) {
    final result = <String, String>{};
    // Kotlin DSL: manifestPlaceholders["key"] = "value" or ['key'] = 'value'
    for (final m in RegExp(
      r'''manifestPlaceholders\s*\[\s*["']([^"']+)["']\s*\]\s*=\s*["']([^"']*)["']''',
    ).allMatches(block)) {
      result[m.group(1)!] = m.group(2)!;
    }
    // Kotlin/Groovy: manifestPlaceholders.put("key", "value")
    for (final m in RegExp(
      r'''manifestPlaceholders\.put\(\s*["']([^"']+)["']\s*,\s*["']([^"']*)["']\s*\)''',
    ).allMatches(block)) {
      result[m.group(1)!] = m.group(2)!;
    }
    // Groovy map literal: manifestPlaceholders = [key: "value", ...]
    final groovyMapMatch = RegExp(
      r'''manifestPlaceholders\s*=?\s*\[([^\]]+)\]''',
      dotAll: true,
    ).firstMatch(block);
    if (groovyMapMatch != null) {
      for (final m in RegExp(
        r'''["']?([A-Za-z0-9_.-]+)["']?\s*:\s*["']([^"']*)["']''',
      ).allMatches(groovyMapMatch.group(1)!)) {
        result[m.group(1)!] = m.group(2)!;
      }
    }
    // Kotlin mapOf("key" to "value", ...)
    final kotlinMapMatch = RegExp(
      r'''manifestPlaceholders\s*=\s*mapOf\(([^)]+)\)''',
      dotAll: true,
    ).firstMatch(block);
    if (kotlinMapMatch != null) {
      for (final m in RegExp(
        r'''["']([^"']+)["']\s+to\s+["']([^"']*)["']''',
      ).allMatches(kotlinMapMatch.group(1)!)) {
        result[m.group(1)!] = m.group(2)!;
      }
    }
    return result;
  }

  static Map<String, String> _extractStringResValues(String block) {
    final result = <String, String>{};
    final pattern = RegExp(
      r'''resValue\s*(?:\(\s*|\s+)["']string["']\s*,\s*["']([A-Za-z0-9_.-]+)["']\s*,\s*["']([^"']*)["']\s*\)?''',
    );
    for (final m in pattern.allMatches(block)) {
      result[m.group(1)!] = m.group(2)!;
    }
    return result;
  }

  static String _resolveStringResource(
    String value, {
    required String root,
    String? flavor,
    required Map<String, String> stringResValues,
    required List<String> sources,
  }) {
    if (!value.startsWith('@string/')) return value;
    final key = value.substring('@string/'.length).trim();
    if (key.isEmpty) return value;

    final fromGradle = stringResValues[key];
    if (fromGradle != null && fromGradle.isNotEmpty) {
      return fromGradle;
    }

    final candidates = <File>[
      if (flavor != null && flavor.isNotEmpty)
        File('$root/android/app/src/$flavor/res/values/strings.xml'),
      File('$root/android/app/src/main/res/values/strings.xml'),
    ];
    final xmlPattern = RegExp(
      '<string\\s+[^>]*name\\s*=\\s*["\']${RegExp.escape(key)}["\'][^>]*>([^<]*)</string>',
    );
    for (final file in candidates) {
      if (!file.existsSync()) continue;
      final match = xmlPattern.firstMatch(file.readAsStringSync());
      if (match != null) {
        if (!sources.contains('strings.xml')) {
          sources.add('strings.xml');
        }
        return match
            .group(1)!
            .trim()
            .replaceAll(r"\'", "'")
            .replaceAll('&amp;', '&');
      }
    }
    return value;
  }

  static String? _extractNamedBlock(String content, String name) {
    final match = RegExp('\\b$name\\s*\\{').firstMatch(content);
    if (match == null) return null;
    final openBraceIndex = match.end - 1;
    return _extractBracedContent(content, openBraceIndex);
  }

  static Map<String, String> _extractFlavorBlocks(String productFlavorsBody) {
    final blocks = <String, String>{};
    final pattern = RegExp(
      r'''(?:(?:create|getByName|register|named)\s*\(\s*["']([A-Za-z0-9_-]+)["']\s*\)|([A-Za-z_][A-Za-z0-9_]*))\s*\{''',
    );
    var searchStart = 0;
    while (searchStart < productFlavorsBody.length) {
      final match = pattern.firstMatch(
        productFlavorsBody.substring(searchStart),
      );
      if (match == null) break;
      final flavorName = match.group(1) ?? match.group(2)!;
      final openBraceIndex = searchStart + match.end - 1;
      final body = _extractBracedContent(productFlavorsBody, openBraceIndex);
      if (body == null) break;
      blocks[flavorName] = body;
      searchStart = openBraceIndex + body.length + 2;
    }
    return blocks;
  }

  static String? _extractBracedContent(String text, int openBraceIndex) {
    var depth = 0;
    for (var i = openBraceIndex; i < text.length; i++) {
      final ch = text[i];
      if (ch == '{') {
        depth++;
      } else if (ch == '}') {
        depth--;
        if (depth == 0) {
          return text.substring(openBraceIndex + 1, i);
        }
      }
    }
    return null;
  }

  static String _buildDartContent({
    required String className,
    required List<String> sources,
    required String appName,
    required String packageName,
    required String version,
    required String buildNumber,
    required String fullVersion,
    String? flavor,
    String? gitHash,
    String? buildTimestamp,
    required Map<String, String> extraFields,
  }) {
    final buf = StringBuffer()
      ..writeln('// GENERATED FILE — DO NOT MODIFY')
      ..writeln('// Generated by $toolName v$toolVersion')
      ..writeln('// Source: ${sources.join(', ')}')
      ..writeln()
      ..writeln('/// Compile-time application metadata.')
      ..writeln('/// Regenerated at build time by the app_info_builder native build hook.')
      ..writeln('class $className {')
      ..writeln("  static const String appName = '${_escape(appName)}';")
      ..writeln("  static const String packageName = '${_escape(packageName)}';")
      ..writeln("  static const String version = '${_escape(version)}';")
      ..writeln("  static const String buildNumber = '${_escape(buildNumber)}';")
      ..writeln("  static const String fullVersion = '${_escape(fullVersion)}';");

    if (flavor != null && flavor.isNotEmpty) {
      buf.writeln("  static const String flavor = '${_escape(flavor)}';");
    }
    if (gitHash != null) {
      buf.writeln("  static const String gitHash = '${_escape(gitHash)}';");
    }
    if (buildTimestamp != null) {
      buf.writeln(
          "  static const String buildTimestamp = '${_escape(buildTimestamp)}';");
    }

    extraFields.forEach((key, value) {
      buf.writeln("  static const String $key = '${_escape(value)}';");
    });

    buf
      ..writeln()
      ..writeln('  const $className._();')
      ..writeln('}');

    return buf.toString();
  }

  static String _escape(String s) =>
      s.replaceAll(r'\', r'\\').replaceAll("'", r"\'").replaceAll(r'$', r'\$');

  static String? _readGitHash(Directory projectRoot) {
    try {
      final result = Process.runSync(
        'git',
        ['rev-parse', '--short', 'HEAD'],
        workingDirectory: projectRoot.path,
      );
      if (result.exitCode == 0) {
        return (result.stdout as String).trim();
      }
    } catch (_) {
      // git not available / not a git repo — leave null
    }
    return null;
  }
}

class _GradleMetadata {
  final String? packageName;
  final String versionNameSuffix;
  final Map<String, String> manifestPlaceholders;
  final Map<String, String> stringResValues;

  const _GradleMetadata({
    this.packageName,
    this.versionNameSuffix = '',
    this.manifestPlaceholders = const {},
    this.stringResValues = const {},
  });
}

class AppInfoGenerationException implements Exception {
  final String message;
  const AppInfoGenerationException(this.message);

  @override
  String toString() => 'AppInfoGenerationException: $message';
}
