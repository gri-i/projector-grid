import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../core/theme/app_theme.dart';
import '../../domain/christie_network.dart';
import '../../domain/projector_node.dart';
import '../providers/workspace_provider.dart';
import 'common/dialog_parts.dart';
import 'common/ring_focus.dart';
import 'dialog_title_bar.dart';

class ChristieSettingsDialog extends ConsumerStatefulWidget {
  const ChristieSettingsDialog({
    super.key,
    required this.node,
    required this.reset,
  });
  final ProjectorNode node;
  final bool reset;
  @override
  ConsumerState<ChristieSettingsDialog> createState() => _SettingsState();
}

class _SettingsState extends ConsumerState<ChristieSettingsDialog> {
  final _ip = TextEditingController();
  final _mask = TextEditingController();
  final _gateway = TextEditingController();
  final _confirm = TextEditingController();
  bool _loading = true, _busy = false;
  String? _error;
  ChristieSettingsResult? _result;
  String? _submittedIp;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<void> _read() async {
    try {
      final api = ref.read(workspaceProvider.notifier);
      final menu = await api.readChristieMenu(
        widget.node,
        widget.reset ? 'MMM+SERV' : 'MMM+NETW',
      );
      final code = widget.reset ? 'MMC+FDEF' : 'MMC+NETA';
      if (!(menu['items'] as List? ?? []).whereType<Map>().any(
        (item) =>
            item['code'] == code &&
            item['enabled'] == true &&
            item['access'] == 2,
      )) {
        throw StateError('Unavailable');
      }
      if (!widget.reset) {
        final controls = await Future.wait(
          [
            'NET+ETH0',
            'NET+SUB0',
            'NET+GATE',
          ].map((code) => api.readChristieControl(widget.node, code)),
        );
        if (controls.any((c) => c['value'] is! String)) {
          throw StateError('Invalid network settings');
        }
        _ip.text = controls[0]['value'];
        _mask.text = controls[1]['value'];
        _gateway.text = controls[2]['value'];
      }
      if (mounted) setState(() => _loading = false);
    } catch (_) {
      if (mounted) {
        setState(() {
          _error =
              'Cannot read settings or action unavailable. Close and try again.';
        });
      }
    }
  }

  Future<void> _apply() async {
    if (_busy || _loading || _result != null) return;
    ChristieNetworkSettings? network;
    if (widget.reset) {
      if (_confirm.text != 'RESET') return;
    } else {
      network = ChristieNetworkSettings(
        _ip.text.trim(),
        _mask.text.trim(),
        _gateway.text.trim(),
      );
      final duplicate = ref
          .read(workspaceProvider)
          .any((n) => n.id != widget.node.id && n.ipAddress == network!.ip);
      final error =
          network.error ??
          (duplicate ? 'This IP is already used in the workspace.' : null);
      if (error != null) {
        setState(() => _error = error);
        return;
      }
      _submittedIp = network.ip;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    ChristieSettingsResult result;
    try {
      result = await ref
          .read(workspaceProvider.notifier)
          .applyChristieSettings(widget.node, network: network);
    } catch (_) {
      result = ChristieSettingsResult.unknown;
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _result = result;
      });
    }
  }

  @override
  void dispose() {
    for (final controller in [_ip, _mask, _gateway, _confirm]) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reset = widget.reset;
    final result = _result;
    final cs = Theme.of(context).colorScheme;
    final t = AppText.of(context);
    final canApply =
        !_loading && !_busy && (!reset || _confirm.text == 'RESET');

    return PopScope(
      canPop: !_busy,
      child: Dialog(
        clipBehavior: Clip.antiAlias,
        backgroundColor: DialogSurfaces.of(context).body,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500, maxHeight: 560),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DialogTitleBar(
                icon: reset ? Icons.restart_alt : Icons.lan_outlined,
                title: reset ? 'Factory reset' : 'Change IP address',
                projectorId: widget.node.id,
                closeEnabled: !_busy,
              ),
              Flexible(
                child: DialogScrollBody(
                  padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 14,
                    children: [
                      if (result != null)
                        DialogCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 8,
                            children: [
                              FieldHelp(
                                switch (result) {
                                  ChristieSettingsResult.accepted =>
                                    reset
                                        ? 'Reset command accepted'
                                        : 'Network command accepted',
                                  ChristieSettingsResult.rejected =>
                                    'Command rejected',
                                  ChristieSettingsResult.unknown =>
                                    'Connection ended before confirmation',
                                },
                                tone: switch (result) {
                                  ChristieSettingsResult.accepted =>
                                    FieldHelpTone.success,
                                  ChristieSettingsResult.rejected =>
                                    FieldHelpTone.error,
                                  ChristieSettingsResult.unknown =>
                                    FieldHelpTone.warning,
                                },
                              ),
                              Text(
                                switch (result) {
                                  ChristieSettingsResult.accepted =>
                                    reset
                                        ? 'User profiles, warps, blends and custom test patterns are removed. DHCP is enabled. Check the projector display or DHCP server for its new IP, then update it in the workspace.'
                                        : 'The workspace now uses $_submittedIp and is reconnecting. If it remains offline, check the projector and your computer subnet.',
                                  ChristieSettingsResult.rejected =>
                                    'Command rejected or projector configuration changed. No automatic retry was made.',
                                  ChristieSettingsResult.unknown =>
                                    'The command may have been applied. Check the projector before retrying.${reset ? ' The reset enables DHCP.' : ' The card now uses $_submittedIp and is reconnecting. If it remains offline, check the actual IP on the projector. The network command will not be repeated automatically.'}',
                                },
                                style: t.description,
                              ),
                            ],
                          ),
                        )
                      else ...[
                        DialogCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 14,
                            children: [
                              if (reset) ...[
                                Text(
                                  'This restores factory settings and deletes user profiles, warps, blends and custom test patterns. Network settings return to DHCP and the projector may become unreachable at its current IP. This cannot be undone.',
                                  style: t.description,
                                ),
                                LabeledField(
                                  label: 'Confirmation',
                                  help: const FieldHelp(
                                    'Type RESET to enable the reset action',
                                  ),
                                  child: TextField(
                                    controller: _confirm,
                                    enabled: !_loading && !_busy,
                                    style: monoFieldStyle,
                                    decoration: dialogFieldDecoration(
                                      context,
                                      hintText: 'RESET',
                                    ),
                                    onChanged: (_) => setState(() {}),
                                  ),
                                ),
                              ] else ...[
                                Text(
                                  'Apply a static IPv4 address to this projector. DHCP will be disabled. The connection will briefly drop.',
                                  style: t.description,
                                ),
                                for (final field in [
                                  ('IP address', '192.168.0.100', _ip),
                                  ('Subnet mask', '255.255.255.0', _mask),
                                  (
                                    'Gateway (0.0.0.0 for none)',
                                    '0.0.0.0',
                                    _gateway,
                                  ),
                                ])
                                  LabeledField(
                                    label: field.$1,
                                    child: TextField(
                                      controller: field.$3,
                                      enabled: !_loading && !_busy,
                                      style: monoFieldStyle,
                                      decoration: dialogFieldDecoration(
                                        context,
                                        hintText: field.$2,
                                      ),
                                    ),
                                  ),
                              ],
                              if (_error != null)
                                FieldHelp(_error!, tone: FieldHelpTone.error),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              DialogFooter(
                message: (_loading && _error == null) || _busy
                    ? SentRightAwayNote(
                        loading: true,
                        text: _busy
                            ? (reset
                                  ? 'Sending factory reset…'
                                  : 'Applying network settings…')
                            : 'Reading current settings…',
                      )
                    : null,
                actions: [
                  RingFocus(
                    radius: RingFocus.buttonRadius,
                    child: TextButton(
                      autofocus: reset,
                      style: RingFocus.style(),
                      onPressed: _busy ? null : () => Navigator.pop(context),
                      child: Text(result == null ? 'Cancel' : 'Close'),
                    ),
                  ),
                  if (result == null)
                    RingFocus(
                      radius: RingFocus.buttonRadius,
                      child: FilledButton(
                        style: RingFocus.style(
                          reset
                              ? FilledButton.styleFrom(
                                  backgroundColor: cs.error,
                                  foregroundColor: cs.onError,
                                )
                              : null,
                        ),
                        onPressed: canApply ? _apply : null,
                        child: Text(
                          reset ? 'Reset projector' : 'Apply static IP',
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
