import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:altranscribe/app/l10n/strings.dart';
import 'package:altranscribe/data/services/remote/discovery.dart';
import 'package:altranscribe/data/services/remote/paired_devices.dart';
import 'package:altranscribe/data/services/remote/remote_protocol.dart';
import 'package:altranscribe/shared/ui/alt_icons.dart';
import 'package:altranscribe/shared/ui/confirmation_dialog.dart';
import 'package:altranscribe/features/transcription/realtime_controller.dart';
import 'package:altranscribe/shared/platform/mobile_platform.dart';
import 'package:altranscribe/features/remote/remote_dialogs.dart';

import 'package:altranscribe/shared/ui/page_layout.dart';
import 'package:altranscribe/shared/ui/motion.dart';
import 'package:altranscribe/shared/ui/notice.dart';
import 'package:altranscribe/shared/ui/controls.dart';

class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key, required this.live, required this.english});
  final RealtimeController live;
  final bool english;
  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  /// Null until the first search; empty when nothing answered.
  List<DiscoveredHost>? nearby;
  bool searching = false;
  bool pairing = false;
  bool checking = false;
  String? issue;
  RealtimeController get live => widget.live;
  bool get english => widget.english;
  String t(String key) => strings[key]![english ? 1 : 0];

  @override
  void initState() {
    super.initState();
    live.watchHost(true);
    live.sharedHost.devices.addListener(refresh);
    // A phone looks around as soon as the page opens; a computer on request.
    if (MobilePlatform.android) unawaited(search());
  }

  @override
  void dispose() {
    live.watchHost(false);
    live.sharedHost.devices.removeListener(refresh);
    super.dispose();
  }

  void refresh() {
    if (mounted) setState(() {});
  }

  void snack(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> search() async {
    if (searching) return;
    setState(() => searching = true);
    try {
      final found = await live.findHosts();
      if (mounted) setState(() => nearby = found);
      final id = live.remoteConnection.hostId;
      if (id.isNotEmpty &&
          found.any((host) => host.id == id) &&
          !hostConnected) {
        unawaited(recheck());
      }
    } catch (_) {
      if (mounted) setState(() => nearby = []);
    } finally {
      if (mounted) setState(() => searching = false);
    }
  }

  Future<void> recheck() async {
    if (checking) return;
    setState(() => checking = true);
    try {
      await live.probeHost();
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  Future<void> scan() async {
    setState(() {
      pairing = true;
      issue = null;
    });
    try {
      final text = await MobilePlatform.scanQr(t('scanHint'));
      if (text == null) return;
      await live.pairWithInvite(text);
      if (mounted) snack('${t('pairedWith')} ${live.remoteConnection.name}');
    } catch (e) {
      if (mounted) setState(() => issue = remoteIssue(e, english));
    } finally {
      if (mounted) setState(() => pairing = false);
    }
  }

  Future<void> manual([String? address]) async {
    final paired = await showAltDialog<bool>(
      context: context,
      builder: (_) => RemoteConnectionDialog(
        controller: live,
        english: english,
        initialAddress: address,
      ),
    );
    if (paired == true && mounted) {
      snack('${t('pairedWith')} ${live.remoteConnection.name}');
    }
  }

  Future<void> sharingDialog() => showAltDialog<void>(
    context: context,
    builder: (_) => SharedHostDialog(controller: live, english: english),
  );

  Future<void> forget() async {
    if (!await confirmRemoval(
      context,
      english,
      'forgetHost',
      t('forgetHostHint'),
      'confirm-forget-host',
    )) {
      return;
    }
    try {
      await live.forgetHost();
    } catch (e) {
      if (mounted) snack(remoteIssue(e, english));
    }
  }

  Future<void> revoke(PairedDevice device) async {
    if (!await confirmRemoval(
      context,
      english,
      'removeDevice',
      '${device.name} · ${t('removeDeviceHint')}',
      'confirm-remove-device',
    )) {
      return;
    }
    await live.sharedHost.devices.revoke(device.id);
  }

  String seenText(DateTime? seen) {
    if (seen == null) return t('neverConnected');
    final elapsed = DateTime.now().difference(seen);
    if (elapsed.inMinutes < 1) return t('seenJustNow');
    if (elapsed.inHours < 1) {
      return english
          ? 'Seen ${elapsed.inMinutes} min ago'
          : '${elapsed.inMinutes} 分钟前在线';
    }
    if (elapsed.inDays < 1) {
      return english
          ? 'Seen ${elapsed.inHours} h ago'
          : '${elapsed.inHours} 小时前在线';
    }
    return english ? 'Seen ${elapsed.inDays} d ago' : '${elapsed.inDays} 天前在线';
  }

  bool get hostConnected =>
      live.hostStatus == HostStatus.online ||
      live.hostStatus == HostStatus.busy;

  /// Whether the saved host answered the last search on this network.
  bool get hostNearby {
    final id = live.remoteConnection.hostId;
    return id.isNotEmpty && (nearby ?? const []).any((host) => host.id == id);
  }

  /// What the saved host does for this device.
  String get hostRole {
    final speech = live.remoteProcessing, text = live.remoteLlm;
    return t(
      speech && text
          ? 'hostForBoth'
          : speech
          ? 'hostForSpeech'
          : text
          ? 'hostForText'
          : 'hostUnused',
    );
  }

  /// This computer, and whether it lets other devices use it.
  Widget localSection(BuildContext context) {
    final sharing = live.sharedHost.running;
    return AltSection(
      title: t('local'),
      children: [
        AltRow(
          name: t('share'),
          // Where it is reached and what it serves, once it is.
          value: sharing
              ? '${live.sharedHost.address} · ${live.sharedHost.info['model']}'
              : null,
          control: AltSwitch(
            key: const Key('sharing'),
            value: sharing,
            onChanged: live.sharedHost.busy
                ? null
                : (value) async {
                    if (value) {
                      await sharingDialog();
                    } else {
                      await live.sharedHost.stop();
                    }
                  },
          ),
        ),
        if (sharing) AltRow(name: t('sharingDetails'), onTap: sharingDialog),
      ],
    );
  }

  /// Devices allowed to use this computer, with a way to add and remove them.
  Widget pairedSection(BuildContext context) {
    final devices = live.sharedHost.devices.devices;
    return AltSection(
      title: t('pairedDevices'),
      action: TextButton.icon(
        key: const Key('add-device'),
        onPressed: sharingDialog,
        icon: const Icon(AltIcons.qrCode, size: AltIconSize.inline),
        label: Text(t('addDevice')),
      ),
      children: [
        if (devices.isEmpty)
          pageInset(pageHint(context, t('noPairedDevices')))
        else
          for (final device in devices)
            AltRow(
              key: ValueKey('paired-${device.id}'),
              name: device.name,
              value: seenText(device.lastSeen),
              control: IconButton(
                tooltip: t('removeDevice'),
                onPressed: () => revoke(device),
                icon: const Icon(AltIcons.delete, size: AltIconSize.control),
              ),
            ),
      ],
    );
  }

  /// The host this device uses: where it is, what it does for this device
  /// and whether it answers.
  Widget hostSection(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final connection = live.remoteConnection;
    final connected = hostConnected;
    final address =
        Uri.tryParse(connection.address)?.authority ?? connection.address;
    // Where a connected host was also found: on this network.
    final place = hostNearby ? ' · ${t('sameNetwork')}' : '';
    final (label, icon, tint) = switch (live.hostStatus) {
      HostStatus.online => (
        '${t('hostConnected')}$place',
        AltIcons.checkCircle,
        colors.onSurfaceVariant,
      ),
      HostStatus.busy => (
        '${t('hostConnected')} · ${t('hostBusy')}$place',
        AltIcons.checkCircle,
        colors.onSurfaceVariant,
      ),
      HostStatus.offline => (
        // After a restart the last sighting is unknown, not "never".
        live.hostSeen == null
            ? t('hostOffline')
            : '${t('hostOffline')} · ${seenText(live.hostSeen)}',
        AltIcons.cloudOff,
        colors.error,
      ),
      HostStatus.unknown => (
        t('hostChecking'),
        AltIcons.moreHoriz,
        colors.onSurfaceVariant,
      ),
    };
    final narrow = MediaQuery.sizeOf(context).width < 600;
    final status = Text(
      label,
      style: text.labelLarge?.copyWith(
        color: live.hostStatus == HostStatus.offline
            ? colors.error
            : colors.onSurface,
      ),
    );
    return AltSection(
      title: connection.name.isEmpty ? address : connection.name,
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!connected)
            IconButton(
              key: const Key('recheck-host'),
              tooltip: t('recheckHost'),
              onPressed: checking ? null : recheck,
              icon: const Icon(AltIcons.refresh, size: AltIconSize.control),
            ),
          IconButton(
            key: const Key('forget-host'),
            tooltip: t('forgetHost'),
            onPressed: live.active ? null : forget,
            icon: const Icon(AltIcons.linkOff, size: AltIconSize.control),
          ),
        ],
      ),
      children: [
        // On a phone the state goes under the address, which keeps the
        // row's width.
        AltRow(
          name: address,
          value: hostRole,
          stacked: narrow,
          control: Row(
            key: const Key('host-status'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: AltIconSize.inline, color: tint),
              const SizedBox(width: AltGap.xs + 2),
              if (narrow) Flexible(child: status) else status,
            ],
          ),
        ),
      ],
    );
  }

  /// Ways to reach a host: look for the hosts answering on this network,
  /// type an address, or, on a phone, scan the host's code. The saved host
  /// is not listed again.
  Widget connectSection(BuildContext context) {
    final saved = live.remoteConnection.hostId;
    final others = nearby
        ?.where((host) => saved.isEmpty || host.id != saved)
        .toList();
    return AltSection(
      title: t(
        live.remoteConnection.address.isEmpty ? 'connectHost' : 'otherHost',
      ),
      // On a narrow phone the two ways stack rather than run off the edge.
      action: Wrap(
        children: [
          TextButton.icon(
            key: const Key('find-hosts'),
            onPressed: searching ? null : search,
            icon: const Icon(AltIcons.refresh, size: AltIconSize.inline),
            label: Text(t(searching ? 'searching' : 'findHosts')),
          ),
          TextButton.icon(
            key: const Key('connect-manually'),
            onPressed: pairing ? null : () => manual(),
            icon: const Icon(AltIcons.addLink, size: AltIconSize.inline),
            label: Text(t('remoteButton')),
          ),
        ],
      ),
      children: [
        if (MobilePlatform.android)
          pageInset(
            Padding(
              padding: const EdgeInsets.only(bottom: AltGap.s),
              child: OutlinedButton.icon(
                clipBehavior: Clip.none,
                key: const Key('scan-to-pair'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(48),
                ),
                onPressed: pairing ? null : scan,
                icon: const Icon(
                  AltIcons.qrCodeScanner,
                  size: AltIconSize.control,
                ),
                label: Text(t('scanToPair')),
              ),
            ),
          ),
        if (pairing || searching) pageInset(const LinearProgressIndicator()),
        AltReveal(
          child: issue == null
              ? null
              : pageInset(
                  Padding(
                    padding: const EdgeInsets.only(top: AltGap.s),
                    child: AltNotice.error(issue!),
                  ),
                ),
        ),
        if (others != null && others.isEmpty && !searching)
          pageInset(
            pageHint(
              context,
              t(nearby!.isEmpty ? 'noHostsFound' : 'noOtherHosts'),
            ),
          ),
        for (final host in others ?? const <DiscoveredHost>[])
          AltRow(
            key: ValueKey('nearby-${host.id}'),
            name: host.name,
            value:
                '${host.address} · ${t(host.busy ? 'hostBusy' : 'hostOnline')}',
            control: OutlinedButton(
              clipBehavior: Clip.none,
              onPressed: pairing ? null : () => manual(host.address),
              child: Text(t('pairAction')),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => pageStack(gap: AltGap.xxl, [
    // A phone does not share; its own section would hold nothing.
    if (live.localInferenceAllowed) ...[
      localSection(context),
      pairedSection(context),
    ],
    if (live.remoteConnection.address.isNotEmpty) hostSection(context),
    connectSection(context),
  ]);
}
