import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import 'private_address.dart';

// WINHTTP_CURRENT_USER_IE_PROXY_CONFIG. Only the manual proxy and bypass
// list are used. Never evaluate PAC scripts on the UI isolate.
final class _Config extends Struct {
  @Int32()
  external int autoDetect;
  external Pointer<Utf16> configUrl;
  external Pointer<Utf16> proxy;
  external Pointer<Utf16> bypass;
}

final _getConfig = DynamicLibrary.open('winhttp.dll')
    .lookupFunction<
      Int32 Function(Pointer<_Config>),
      int Function(Pointer<_Config>)
    >('WinHttpGetIEProxyConfigForCurrentUser');
final _free = DynamicLibrary.open('kernel32.dll')
    .lookupFunction<
      Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)
    >('GlobalFree');

/// A snapshot for one client. A replacement connection re-reads settings,
/// e.g. after the user switches Wi-Fi or starts a local HTTPS tunnel.
class WindowsProxy {
  WindowsProxy(this.server, this.bypass);
  final String server;
  final String bypass;

  static WindowsProxy? _read() {
    final value = calloc<_Config>();
    try {
      if (_getConfig(value) == 0 || value.ref.proxy == nullptr) return null;
      return WindowsProxy(
        value.ref.proxy.toDartString(),
        value.ref.bypass == nullptr ? '' : value.ref.bypass.toDartString(),
      );
    } finally {
      for (final ptr in [
        value.ref.configUrl,
        value.ref.proxy,
        value.ref.bypass,
      ]) {
        if (ptr != nullptr) _free(ptr.cast());
      }
      calloc.free(value);
    }
  }

  // Do not ask the system proxy to resolve private literal addresses or
  // Tailscale device names. No DNS lookup, script or transport downgrade.
  static bool _directHost(String host) {
    final name = host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
    if (name == 'localhost' ||
        name.endsWith('.localhost') ||
        name.endsWith('.ts.net')) {
      return true;
    }
    final address = InternetAddress.tryParse(name);
    return address != null && privateAddress(address);
  }

  static HttpClient client() {
    final result = HttpClient();
    if (!Platform.isWindows || HttpOverrides.current != null) return result;
    final environment = (Platform.environment['https_proxy'] ?? '')
        .trim()
        .isNotEmpty;
    final bypass = Platform.environment['no_proxy'];
    late final proxy = _read();
    result.findProxy = (uri) {
      // Keep explicitly configured routes and exclusions for public hosts.
      if (environment || uri.scheme != 'https') {
        if (_directHost(uri.host)) return 'DIRECT';
        return HttpClient.findProxyFromEnvironment(uri);
      }
      final route = proxy?.route(uri) ?? 'DIRECT';
      if (bypass == null || route == 'DIRECT') return route;
      return HttpClient.findProxyFromEnvironment(
        uri,
        environment: {
          'https_proxy': route.substring('PROXY '.length),
          'no_proxy': bypass,
        },
      );
    };
    return result;
  }

  String route(Uri uri) {
    final host = uri.host.toLowerCase();
    if (uri.scheme != 'https' || _directHost(host)) return 'DIRECT';
    for (final raw in bypass.toLowerCase().split(RegExp(r'[;\s]+'))) {
      if (raw.isEmpty) continue;
      if (raw == '<local>' && !host.contains('.')) return 'DIRECT';
      final item = raw.replaceFirst(RegExp(r'^https://'), '');
      final wildcard = item.split('*').map(RegExp.escape).join('.*');
      final pattern = RegExp('^$wildcard\$');
      if (pattern.hasMatch(host) || pattern.hasMatch('$host:${uri.port}')) {
        return 'DIRECT';
      }
    }
    for (final part in server.split(RegExp(r'[;\s]+'))) {
      if (part.isEmpty) continue;
      final value = part.split('=');
      if (value.length > 1 && value.first.toLowerCase() != 'https') continue;
      final address = value.last.replaceFirst(
        RegExp(r'^http://', caseSensitive: false),
        '',
      );
      // Dart tunnels HTTPS through a plain HTTP CONNECT proxy. Never include
      // userinfo, URLs, unsupported schemes or extra directives in a route.
      if (!RegExp(r'^(?:[a-zA-Z0-9_.-]+|\[[a-fA-F0-9:]+\])(?::[0-9]{1,5})?$')
          .hasMatch(address)) {
        continue;
      }
      final endpoint = Uri.tryParse('http://$address');
      if (endpoint == null || endpoint.port < 1 || endpoint.port > 65535) {
        continue;
      }
      return 'PROXY ${endpoint.authority}${endpoint.hasPort ? '' : ':80'}';
    }
    return 'DIRECT';
  }
}
