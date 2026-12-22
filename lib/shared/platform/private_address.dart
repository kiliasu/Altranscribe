import 'dart:io';

// Only LAN, Tailscale's CGNAT space, and loopback for same-machine testing.
bool privateAddress(InternetAddress address) {
  if (address.isLoopback) return true;
  final b = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    return b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 100 && b[1] >= 64 && b[1] <= 127);
  }
  return b[0] & 0xfe == 0xfc; // ULA, including Tailscale fd7a:115c:a1e0::/48.
}
