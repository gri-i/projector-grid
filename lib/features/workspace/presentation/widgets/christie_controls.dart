import 'dart:io';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/projector_node.dart';
import '../../infrastructure/drivers/christie_driver.dart';
import '../providers/workspace_provider.dart';
import 'twist_editor_dialog.dart';

Future<void> openChristieWeb(ProjectorNode node) => openProjectorWeb(node);

Future<void> openProjectorWeb(ProjectorNode node) async {
  final uri = Uri(
    scheme: 'http',
    host: node.ipAddress,
    port: node.brand == ProjectorBrand.christie ? node.port : 80,
  );
  final ProcessResult result;
  if (Platform.isWindows) {
    result = await Process.run('rundll32.exe', [
      'url.dll,FileProtocolHandler',
      '$uri',
    ]);
  } else {
    result = await Process.run(Platform.isMacOS ? 'open' : 'xdg-open', [
      '$uri',
    ]);
  }
  if (result.exitCode != 0) throw StateError('Could not open browser');
}

/// Uses the projector's own menu and control descriptors, not Panasonic IDs.
class ChristieMenuDialog extends ConsumerStatefulWidget {
  const ChristieMenuDialog({
    super.key,
    required this.node,
    required this.code,
    required this.title,
  });
  final ProjectorNode node;
  final String code;
  final String title;
  @override
  ConsumerState<ChristieMenuDialog> createState() => _ChristieMenuDialogState();
}

class _ChristieMenuDialogState extends ConsumerState<ChristieMenuDialog> {
  late Future<List<Map<String, dynamic>>> _items;
  bool _busy = false;
  String? _message;
  @override
  void initState() {
    super.initState();
    _items = _load();
  }

  Future<List<Map<String, dynamic>>> _load() async {
    final notifier = ref.read(workspaceProvider.notifier);
    final codes = switch (widget.code) {
      '@main' => ['SIN', 'OSD', 'ITP', 'SOR'],
      '@lens' => [
        'LHO',
        'LVO',
        'FCS',
        'ZOM',
        'LCB+HOME',
        'LCB',
        'LCB+ZOOM',
        'LCB+LOCK',
      ],
      _ => <String>[],
    };
    if (codes.isNotEmpty) {
      final result = <Map<String, dynamic>>[];
      for (final code in codes) {
        try {
          result.add(await notifier.readChristieControl(widget.node, code));
        } catch (_) {
          result.add({
            'code': code,
            'label': code,
            'enabled': false,
            'type': 301,
            'value': 'Unavailable',
          });
        }
      }
      return result;
    }
    final menu = await notifier.readChristieMenu(widget.node, widget.code);
    return (menu['items'] as List? ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  void _refresh() => setState(() => _items = _load());

  @override
  Widget build(BuildContext context) {
    ref.watch(workspaceProvider);
    return AlertDialog(
      title: Text(
        '${widget.title}\n${widget.node.name} · ${widget.node.ipAddress}',
      ),
      content: SizedBox(
        width: 620,
        height: 520,
        child: Column(
          children: [
            if (_busy) const LinearProgressIndicator(),
            if (_message != null)
              Padding(padding: const EdgeInsets.all(8), child: Text(_message!)),
            Expanded(
              child: FutureBuilder<List<Map<String, dynamic>>>(
                future: _items,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return const Center(
                      child: Text(
                        'Could not read settings. Check the connection and refresh.',
                      ),
                    );
                  }
                  if (!snapshot.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snapshot.data!.isEmpty) {
                    return const Center(child: Text('No settings available.'));
                  }
                  final items = snapshot.data!;
                  return ListView(
                    children: [
                      ...items.map(_tile),
                      if (widget.code == 'MMM+GEOM')
                        ListTile(
                          leading: const Icon(Icons.edit_outlined),
                          title: const Text('Twist Grid Editor'),
                          subtitle: const Text(
                            'Edit control points and save a .twistx copy',
                          ),
                          onTap: _busy
                              ? null
                              : () => showDialog<void>(
                                  context: context,
                                  builder: (_) =>
                                      TwistEditorDialog(node: widget.node),
                                ),
                        ),
                      if (widget.code == 'MMM+GEOM' &&
                          items.any((item) => item['code'] == 'WRP+SLCT'))
                        ListTile(
                          leading: const Icon(Icons.grid_on),
                          title: const Text('Twist maps'),
                          subtitle: const Text(
                            'Select a warp reported by the projector',
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: _busy ? null : _openTwistMaps,
                        ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy
              ? null
              : () async {
                  try {
                    await openChristieWeb(widget.node);
                  } catch (_) {
                    if (mounted) {
                      setState(() => _message = 'Could not open the browser.');
                    }
                  }
                },
          child: const Text('Web interface Christie'),
        ),
        TextButton(
          onPressed: _busy ? null : _refresh,
          child: const Text('Refresh'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }

  Widget _tile(Map<String, dynamic> item) {
    final code = item['code'] as String? ?? '';
    final type = item['type'] as int? ?? 0;
    final enabled = item['enabled'] == true && !_busy;
    final menu = type == 600 || type == 601;
    final editable =
        ChristieDriver.keystoneModes.containsKey(code) ||
        type == 100 ||
        (type >= 200 && type <= 204) ||
        (type >= 400 && type <= 414) ||
        type == 500;
    final value = item['value'];
    String description = value?.toString() ?? '';
    final list = item['list'];
    if (list is List) {
      final option = list
          .whereType<Map>()
          .where((e) => e['idx'] == value)
          .firstOrNull;
      description = option?['text']?.toString() ?? description;
    } else if (value is num && item['decimals'] is num) {
      description = (value / pow(10, (item['decimals'] as num).toInt()))
          .toString();
    }
    if (!menu && !editable && type != 301) {
      description = 'Available in the Christie web interface';
    }
    return ListTile(
      title: Text(item['label']?.toString() ?? code),
      subtitle: Text(
        '${enabled ? '' : 'Currently unavailable · '}$description',
      ),
      trailing: Icon(
        menu
            ? Icons.chevron_right
            : editable
            ? Icons.edit_outlined
            : Icons.open_in_browser,
      ),
      onTap: !enabled
          ? null
          : () async {
              if (menu) {
                await showDialog<void>(
                  context: context,
                  builder: (_) => ChristieMenuDialog(
                    node: widget.node,
                    code: code,
                    title: item['label']?.toString() ?? code,
                  ),
                );
                if (mounted) _refresh();
              } else if (editable) {
                await _edit(code);
              } else {
                try {
                  await openChristieWeb(widget.node);
                } catch (_) {
                  if (mounted) {
                    setState(() => _message = 'Could not open the browser.');
                  }
                }
              }
            },
    );
  }

  Future<void> _openTwistMaps() async {
    const code = 'WRP+SLCT';
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final notifier = ref.read(workspaceProvider.notifier);
      final control = await notifier.readChristieControl(widget.node, code);
      if (!mounted) return;
      final options = (control['list'] as List? ?? []).whereType<Map>().where((
        option,
      ) {
        final id = option['idx'];
        final label = option['text']?.toString().toLowerCase() ?? '';
        return id is int &&
            option['enabled'] != false &&
            (id == 0 || (label.isNotEmpty && !label.contains('keystone')));
      }).toList();
      final selection = await showDialog<int>(
        context: context,
        builder: (context) => SimpleDialog(
          title: Text('Twist maps · ${widget.node.name}'),
          children: [
            if (control['enabled'] != true || control['access'] != 2)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('Warp selection is currently unavailable.'),
              ),
            if (!options.any((option) => option['idx'] != 0))
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('The projector did not report any Twist options.'),
              ),
            for (final option in options)
              SimpleDialogOption(
                onPressed:
                    control['enabled'] == true &&
                        control['access'] == 2 &&
                        option['idx'] != control['value']
                    ? () => Navigator.pop(context, option['idx'] as int)
                    : null,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    option['idx'] == 0 ? 'Off' : option['text'].toString(),
                  ),
                  trailing: option['idx'] == control['value']
                      ? const Icon(Icons.check_circle_outline)
                      : null,
                ),
              ),
          ],
        ),
      );
      if (!mounted || selection == null) return;
      final target = ref
          .read(workspaceProvider)
          .where(
            (node) =>
                node.id == widget.node.id &&
                node.ipAddress == widget.node.ipAddress &&
                node.port == widget.node.port &&
                node.brand == ProjectorBrand.christie,
          )
          .firstOrNull;
      final sent =
          target != null &&
          await notifier.setChristieControl(target, code, selection);
      final confirmed =
          target != null &&
          sent &&
          (await notifier.readChristieControl(target, code))['value'] ==
              selection;
      if (mounted) {
        setState(() {
          _message = confirmed
              ? 'Warp selection confirmed.'
              : 'Warp selection not confirmed.';
          _items = _load();
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _message = 'Could not read or confirm the warp selection.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit(String code) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final notifier = ref.read(workspaceProvider.notifier);
      if (ChristieDriver.keystoneModes.containsKey(code)) {
        final current = await notifier.readChristieKeystone(widget.node, code);
        if (!mounted) return;
        final values = await showDialog<Map<String, int>>(
          context: context,
          builder: (_) =>
              _KeystoneDialog(current: current, name: widget.node.name),
        );
        if (!mounted || values == null) return;
        final ok = await notifier.setChristieKeystone(
          widget.node,
          code,
          values,
        );
        if (mounted) {
          setState(() {
            _message = ok
                ? 'Keystone command accepted.'
                : 'Keystone command not confirmed.';
            _items = _load();
          });
        }
        return;
      }
      final control = await notifier.readChristieControl(widget.node, code);
      if (!mounted) return;
      if (control['enabled'] != true || control['access'] != 2) {
        setState(() => _message = 'This setting is currently unavailable.');
        return;
      }
      final result = await showDialog<_ControlValue>(
        context: context,
        builder: (_) => _ChristieValueDialog(control: control),
      );
      if (result == null || !mounted) return;
      final ok = await notifier.setChristieControl(
        widget.node,
        code,
        result.value,
      );
      if (mounted) {
        setState(() {
          _message = ok
              ? 'Command accepted. Values refreshed from the projector.'
              : 'Command not confirmed. Check the projector.';
          _items = _load();
        });
      }
    } catch (_) {
      if (mounted) setState(() => _message = 'Projector connection error.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}

class _ControlValue {
  const _ControlValue(this.value);
  final Object? value;
}

class _KeystoneDialog extends StatefulWidget {
  const _KeystoneDialog({required this.current, required this.name});
  final Map<String, dynamic> current;
  final String name;

  @override
  State<_KeystoneDialog> createState() => _KeystoneDialogState();
}

class _KeystoneDialogState extends State<_KeystoneDialog> {
  final _form = GlobalKey<FormState>();
  final _values = <String, int>{};
  static const _corners = {
    'topLeft': 'Top left',
    'topRight': 'Top right',
    'bottomLeft': 'Bottom left',
    'bottomRight': 'Bottom right',
  };

  Widget _field(
    String key,
    String label,
    Object? value,
    Object? min,
    Object? max,
  ) => Padding(
    padding: const EdgeInsets.all(6),
    child: TextFormField(
      initialValue: value?.toString(),
      keyboardType: const TextInputType.numberWithOptions(signed: true),
      decoration: InputDecoration(labelText: label, helperText: '$min to $max'),
      validator: (text) {
        final parsed = int.tryParse(text?.trim() ?? '');
        return parsed != null &&
                min is num &&
                max is num &&
                parsed >= min &&
                parsed <= max
            ? null
            : 'Enter an integer in range';
      },
      onSaved: (text) => _values[key] = int.parse(text!.trim()),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final points = widget.current['points'];
    return AlertDialog(
      title: Text('Keystone · ${widget.name}'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Form(
            key: _form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (points is Map) ...[
                  for (final entry in _corners.entries)
                    if (points[entry.key] case final Map point)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(entry.value),
                          Row(
                            children: [
                              for (final axis in ['x', 'y'])
                                Expanded(
                                  child: _field(
                                    '${entry.key}${axis.toUpperCase()}',
                                    axis.toUpperCase(),
                                    point[axis],
                                    point['${axis}Min'],
                                    point['${axis}Max'],
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                ] else
                  _field(
                    'value',
                    widget.current['mode'] == 'vertical'
                        ? 'Vertical'
                        : 'Horizontal',
                    widget.current['value'],
                    widget.current['min'],
                    widget.current['max'],
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            if (!_form.currentState!.validate()) return;
            _form.currentState!.save();
            Navigator.pop(context, _values);
          },
          child: const Text('Apply'),
        ),
      ],
    );
  }
}

class _ChristieValueDialog extends StatefulWidget {
  const _ChristieValueDialog({required this.control});
  final Map<String, dynamic> control;
  @override
  State<_ChristieValueDialog> createState() => _ChristieValueDialogState();
}

class _ChristieValueDialogState extends State<_ChristieValueDialog> {
  late Object? _value = widget.control['value'];
  late final int _decimals = (widget.control['decimals'] as num?)?.toInt() ?? 0;
  late final num _scale = pow(10, _decimals);
  late final TextEditingController _text = TextEditingController(
    text: _value is num
        ? ((_value as num) / _scale).toStringAsFixed(_decimals)
        : '',
  );
  String? _error;
  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.control;
    final type = c['type'] as int;
    return AlertDialog(
      title: Text(c['label']?.toString() ?? c['code'].toString()),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (c['confirm'] is String) Text(c['confirm'] as String),
              if (type == 500) const Text('Run this action on the projector?'),
              if (type == 100)
                SwitchListTile(
                  title: const Text('Enabled'),
                  value: _value == true,
                  onChanged: (v) => setState(() => _value = v),
                ),
              if (type >= 400 && type <= 414)
                for (final item in (c['list'] as List? ?? []).whereType<Map>())
                  ListTile(
                    title: Text(item['text']?.toString() ?? '${item['idx']}'),
                    leading: Icon(
                      _value == item['idx']
                          ? Icons.radio_button_checked
                          : Icons.radio_button_off,
                    ),
                    enabled: item['enabled'] != false,
                    onTap: item['enabled'] == false
                        ? null
                        : () => setState(() => _value = item['idx']),
                  ),
              if (type >= 200 && type <= 204)
                TextField(
                  controller: _text,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                    signed: true,
                  ),
                  decoration: InputDecoration(
                    labelText: 'Value',
                    helperText:
                        '${c['min'] is num ? (c['min'] as num) / _scale : '?'} … ${c['max'] is num ? (c['max'] as num) / _scale : '?'}',
                    errorText: _error,
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            if (type >= 200 && type <= 204) {
              final parsed = num.tryParse(_text.text.replaceAll(',', '.'));
              if (parsed == null ||
                  !parsed.isFinite ||
                  c['min'] is! num ||
                  c['max'] is! num ||
                  parsed * _scale < (c['min'] as num) ||
                  parsed * _scale > (c['max'] as num)) {
                setState(
                  () => _error = 'Enter a number within the specified range',
                );
                return;
              }
              _value = (parsed * _scale).round();
            }
            Navigator.pop(context, _ControlValue(type == 500 ? null : _value));
          },
          child: const Text('Apply'),
        ),
      ],
    );
  }
}
