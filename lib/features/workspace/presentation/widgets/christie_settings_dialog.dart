import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/christie_network.dart';
import '../../domain/projector_node.dart';
import '../providers/workspace_provider.dart';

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
          _error = 'Cannot read settings or action unavailable. Close and try again.';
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
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(reset ? 'Factory reset' : 'Change IP address'),
        content: SizedBox(
          width: 430,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${widget.node.name}\n${ref.watch(workspaceProvider).where((n) => n.id == widget.node.id).firstOrNull?.ipAddress ?? widget.node.ipAddress}',
                ),
                const SizedBox(height: 16),
                if (result != null)
                  Text(switch (result) {
                    ChristieSettingsResult.accepted =>
                      reset
                          ? 'Reset command accepted. User profiles, warps, blends and custom test patterns are removed. DHCP is enabled. Check the projector display or DHCP server for its new IP, then update it in the workspace.'
                          : 'Network command accepted. The workspace now uses $_submittedIp and is reconnecting. If it remains offline, check the projector and your computer subnet.',
                    ChristieSettingsResult.rejected => 'Command rejected or projector configuration changed. No automatic retry was made.',
                    ChristieSettingsResult.unknown =>
                      'Connection ended before confirmation. The command may have been applied. Check the projector before retrying.${reset ? ' The reset enables DHCP.' : ' The card now uses $_submittedIp and is reconnecting. If it remains offline, check the actual IP on the projector. The network command will not be repeated automatically.'}',
                  })
                else ...[
                  if (reset) ...[
                    const Text(
                      'This restores factory settings and deletes user profiles, warps, blends and custom test patterns. Network settings return to DHCP and the projector may become unreachable at its current IP. This cannot be undone.',
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: _confirm,
                      enabled: !_loading && !_busy,
                      decoration: const InputDecoration(
                        labelText: 'Type RESET to confirm',
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                  ] else ...[
                    const Text(
                      'Apply a static IPv4 address to this projector. DHCP will be disabled. The connection will briefly drop.',
                    ),
                    for (final field in [
                      ('IP address', _ip),
                      ('Subnet mask', _mask),
                      ('Gateway (0.0.0.0 for none)', _gateway),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: TextField(
                          controller: field.$2,
                          enabled: !_loading && !_busy,
                          decoration: InputDecoration(labelText: field.$1),
                        ),
                      ),
                  ],
                  if ((_loading && _error == null) || _busy)
                    const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: LinearProgressIndicator(),
                    ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            autofocus: reset,
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: Text(result == null ? 'Cancel' : 'Close'),
          ),
          if (result == null)
            FilledButton(
              onPressed:
                  _loading || _busy || (reset && _confirm.text != 'RESET')
                  ? null
                  : _apply,
              child: Text(reset ? 'Reset projector' : 'Apply static IP'),
            ),
        ],
      ),
    );
  }
}
