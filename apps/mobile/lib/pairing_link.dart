import 'dart:convert';

class PairingLink {
  const PairingLink({
    required this.code,
    required this.relayHttp,
    required this.relayWs,
    required this.bridgePublicKey,
    this.lanPin = '',
  });

  final String code;
  final String relayHttp;
  final String relayWs;
  final String bridgePublicKey;
  final String lanPin;

  static PairingLink? parse(
    String raw, {
    String fallbackRelayHttp = '',
    String fallbackRelayWs = '',
  }) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        uri.scheme != 'dsh-remote' ||
        !{'pair', 'lan'}.contains(uri.host)) {
      return null;
    }
    final code = uri.queryParameters['code']?.trim() ?? '';
    final params = uri.queryParameters;
    if (uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.hasFragment ||
        uri.queryParametersAll.values.any((v) => v.length != 1)) {
      return null;
    }
    if (uri.host == 'lan') {
      final endpoint = params['address'] ?? '';
      final pin = params['pin'] ?? '';
      final key = params['key'] ?? '';
      if (params.length != 4 ||
          uri.path.isNotEmpty ||
          !validLanEndpoint(endpoint, pin) ||
          !validBridgePublicKey(key) ||
          !RegExp(r'^[a-zA-Z0-9_-]{32}$').hasMatch(code)) {
        return null;
      }
      return PairingLink(
        code: code,
        relayHttp: 'https://$endpoint',
        relayWs: 'wss://$endpoint/ws',
        bridgePublicKey: key,
        lanPin: pin,
      );
    }
    if (params.containsKey('address') ||
        params.containsKey('pin') ||
        params.containsKey('lan')) {
      return null;
    }
    final relayHttp =
        uri.queryParameters['relay']?.trim() ?? fallbackRelayHttp.trim();
    final relayWs = uri.queryParameters['ws']?.trim() ?? fallbackRelayWs.trim();
    final bridgePublicKey = uri.queryParameters['key']?.trim() ?? '';
    if (code.isEmpty ||
        !validBridgePublicKey(bridgePublicKey) ||
        !relayEndpointsAreSecureAndMatched(relayHttp, relayWs)) {
      return null;
    }
    return PairingLink(
      code: code,
      relayHttp: relayHttp,
      relayWs: relayWs,
      bridgePublicKey: bridgePublicKey,
    );
  }
}

bool validLanEndpoint(String address, String pin) {
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(pin)) return false;
  final pair = address.split(':');
  if (pair.length != 2) return false;
  final port = int.tryParse(pair.last);
  if (port == null || port < 1024 || port > 65535 || '$port' != pair.last) {
    return false;
  }
  final parts = pair.first.split('.');
  if (parts.length != 4) return false;
  final ip = parts.map((part) => int.tryParse(part) ?? -1).toList();
  if (ip.any((b) => b < 0 || b > 255) || ip.join('.') != pair.first) {
    return false;
  }
  return ip.first == 10 ||
      (ip.first == 192 && ip[1] == 168) ||
      (ip.first == 172 && ip[1] >= 16 && ip[1] <= 31);
}

bool validBridgePublicKey(String value) {
  try {
    final normalized = base64Url.normalize(value.trim());
    final bytes = base64Url.decode(normalized);
    return bytes.length == 65 && bytes.first == 0x04;
  } catch (_) {
    return false;
  }
}

/// 公网配对只接受同一 Relay authority 的 HTTPS/WSS 标准入口。
/// 否则 HTTP 交换得到的 Bearer token 可能被发送给另一个 WebSocket 主机。
bool relayEndpointsAreSecureAndMatched(String relayHttp, String relayWs) {
  final http = Uri.tryParse(relayHttp.trim());
  final ws = Uri.tryParse(relayWs.trim());
  if (http == null || ws == null) return false;
  if (http.scheme != 'https' || ws.scheme != 'wss') return false;
  if (http.host.isEmpty ||
      ws.host.isEmpty ||
      http.host.toLowerCase() != ws.host.toLowerCase()) {
    return false;
  }
  if (http.userInfo.isNotEmpty || ws.userInfo.isNotEmpty) return false;
  final httpPort = http.hasPort ? http.port : 443;
  final wsPort = ws.hasPort ? ws.port : 443;
  if (httpPort != wsPort) return false;
  if (http.query.isNotEmpty || http.fragment.isNotEmpty) return false;
  if (ws.query.isNotEmpty || ws.fragment.isNotEmpty) return false;
  if (http.path.isNotEmpty && http.path != '/') return false;
  return ws.path == '/ws';
}
