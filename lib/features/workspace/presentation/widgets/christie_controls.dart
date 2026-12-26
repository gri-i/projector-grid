import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../core/services/christie_serial_protocol.dart';
import '../../../../core/theme/app_theme.dart';
import '../../domain/projector_node.dart';
import '../../infrastructure/drivers/christie_driver.dart';
import '../providers/workspace_provider.dart';
import 'common/dialog_parts.dart';
import 'common/ring_focus.dart';
import 'dialog_title_bar.dart';
import 'twist_editor_dialog.dart';

Future<void> openChristieWeb(ProjectorNode node) => openProjectorWeb(node);

Future<void> openProjectorWeb(ProjectorNode node) async {
  final webPort =
      node.brand == ProjectorBrand.christie &&
          node.port != kChristieSerialPort
      ? node.port
      : kChristieHttpPort;
  final uri = Uri(
    scheme: 'http',
    host: node.ipAddress,
    port: webPort == kChristieHttpPort ? null : webPort,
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
    final t = AppText.of(context);
    final cs = Theme.of(context).colorScheme;
    return Dialog(
      clipBehavior: Clip.antiAlias,
      backgroundColor: DialogSurfaces.of(context).body,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 620),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DialogTitleBar(
              icon: Icons.tune,
              title: widget.title,
              projectorId: widget.node.id,
              closeEnabled: !_busy,
            ),
            Expanded(
              child: FutureBuilder<List<Map<String, dynamic>>>(
                future: _items,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          'Could not read settings. Check the connection and refresh.',
                          style: t.description,
                          textAlign: TextAlign.center,
                        ),
                      ),
                    );
                  }
                  if (!snapshot.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  final items = snapshot.data!;
                  if (items.isEmpty && widget.code != 'MMM+GEOM') {
                    return Center(
                      child: Text('No settings available.', style: t.description),
                    );
                  }
                  final rows = <Widget>[
                    ...items.map(_tile),
                    if (widget.code == 'MMM+GEOM')
                      ListTile(
                        leading: const DialogIconTile(
                          Icons.edit_outlined,
                          size: 30,
                        ),
                        title: Text('Twist Grid Editor', style: t.body),
                        subtitle: Text(
                          'Edit control points and save a .twistx copy',
                          style: t.description,
                        ),
                        trailing: const Icon(Icons.chevron_right),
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
                        leading: const DialogIconTile(Icons.grid_on, size: 30),
                        title: Text('Twist maps', style: t.body),
                        subtitle: Text(
                          'Select a warp reported by the projector',
                          style: t.description,
                        ),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _busy ? null : _openTwistMaps,
                      ),
                  ];
                  return DialogScrollBody(
                    padding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
                    child: DialogCard(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var i = 0; i < rows.length; i++) ...[
                            if (i > 0)
                              Divider(
                                height: 1,
                                thickness: 1,
                                color: cs.outlineVariant.withValues(alpha: 0.6),
                              ),
                            rows[i],
                          ],
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
            DialogFooter(
              message: _busy
                  ? const SentRightAwayNote(
                      loading: true,
                      text: 'Updating projector setting…',
                    )
                  : _message != null
                  ? SentRightAwayNote(
                      text: _message,
                      tone:
                          _message!.toLowerCase().contains('confirmed') ||
                              _message!.toLowerCase().contains('accepted')
                          ? FooterTone.done
                          : FooterTone.failed,
                    )
                  : const SentRightAwayNote(),
              actions: [
                RingFocus(
                  radius: RingFocus.buttonRadius,
                  child: OutlinedButton.icon(
                    style: RingFocus.style(),
                    onPressed: _busy
                        ? null
                        : () async {
                            try {
                              await openChristieWeb(widget.node);
                            } catch (_) {
                              if (mounted) {
                                setState(
                                  () => _message = 'Could not open the browser.',
                                );
                              }
                            }
                          },
                    icon: const Icon(Icons.open_in_browser, size: 16),
                    label: const Text('Web interface'),
                  ),
                ),
                RingFocus(
                  radius: RingFocus.buttonRadius,
                  child: FilledButton.tonalIcon(
                    style: RingFocus.style(),
                    onPressed: _busy ? null : _refresh,
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('Refresh'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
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
        builder: (context) {
          final t = AppText.of(context);
          final cs = Theme.of(context).colorScheme;
          return Dialog(
            clipBehavior: Clip.antiAlias,
            backgroundColor: DialogSurfaces.of(context).body,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460, maxHeight: 500),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DialogTitleBar(
                    icon: Icons.grid_on,
                    title: 'Twist maps',
                    projectorId: widget.node.id,
                  ),
                  Flexible(
                    child: DialogScrollBody(
                      padding: const EdgeInsets.fromLTRB(24, 16, 24, 20),
                      child: DialogCard(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (control['enabled'] != true ||
                                control['access'] != 2)
                              Padding(
                                padding: const EdgeInsets.all(14),
                                child: Text(
                                  'Warp selection is currently unavailable.',
                                  style: t.description,
                                ),
                              ),
                            if (!options.any((option) => option['idx'] != 0))
                              Padding(
                                padding: const EdgeInsets.all(14),
                                child: Text(
                                  'The projector did not report any Twist options.',
                                  style: t.description,
                                ),
                              ),
                            for (var i = 0; i < options.length; i++) ...[
                              if (i > 0)
                                Divider(
                                  height: 1,
                                  thickness: 1,
                                  color: cs.outlineVariant.withValues(
                                    alpha: 0.6,
                                  ),
                                ),
                              ListTile(
                                title: Text(
                                  options[i]['idx'] == 0
                                      ? 'Off'
                                      : options[i]['text'].toString(),
                                  style: t.body,
                                ),
                                trailing:
                                    options[i]['idx'] == control['value']
                                    ? Icon(
                                        Icons.check_circle_outline,
                                        color: cs.primary,
                                      )
                                    : null,
                                onTap:
                                    control['enabled'] == true &&
                                        control['access'] == 2 &&
                                        options[i]['idx'] != control['value']
                                    ? () => Navigator.pop(
                                        context,
                                        options[i]['idx'] as int,
                                      )
                                    : null,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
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
    BuildContext context,
    String key,
    String label,
    Object? value,
    Object? min,
    Object? max,
  ) => LabeledField(
    label: label,
    help: FieldHelp('$min to $max'),
    child: TextFormField(
      initialValue: value?.toString(),
      style: monoFieldStyle,
      keyboardType: const TextInputType.numberWithOptions(signed: true),
      decoration: dialogFieldDecoration(context),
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

  void _apply() {
    if (!_form.currentState!.validate()) return;
    _form.currentState!.save();
    Navigator.pop(context, _values);
  }

  @override
  Widget build(BuildContext context) {
    final points = widget.current['points'];
    final t = AppText.of(context);
    return Dialog(
      clipBehavior: Clip.antiAlias,
      backgroundColor: DialogSurfaces.of(context).body,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DialogTitleBar(
              icon: Icons.crop_free,
              title: 'Keystone',
              subtitle: widget.name,
              plainSubtitle: true,
            ),
            Flexible(
              child: DialogScrollBody(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
                child: Form(
                  key: _form,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 12,
                    children: [
                      if (points is Map) ...[
                        for (final entry in _corners.entries)
                          if (points[entry.key] case final Map point)
                            DialogCard(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 10,
                                children: [
                                  Text(entry.value, style: t.cardTitle),
                                  Row(
                                    spacing: 12,
                                    children: [
                                      for (final axis in ['x', 'y'])
                                        Expanded(
                                          child: _field(
                                            context,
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
                            ),
                      ] else
                        DialogCard(
                          child: _field(
                            context,
                            'value',
                            widget.current['mode'] == 'vertical'
                                ? 'Vertical'
                                : 'Horizontal',
                            widget.current['value'],
                            widget.current['min'],
                            widget.current['max'],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            DialogFooter(actionLabel: 'Apply', onAction: _apply),
          ],
        ),
      ),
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

  void _apply() {
    final c = widget.control;
    final type = c['type'] as int;
    if (type >= 200 && type <= 204) {
      final parsed = num.tryParse(_text.text.replaceAll(',', '.'));
      if (parsed == null ||
          !parsed.isFinite ||
          c['min'] is! num ||
          c['max'] is! num ||
          parsed * _scale < (c['min'] as num) ||
          parsed * _scale > (c['max'] as num)) {
        setState(() => _error = 'Enter a number within the specified range');
        return;
      }
      _value = (parsed * _scale).round();
    }
    Navigator.pop(context, _ControlValue(type == 500 ? null : _value));
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.control;
    final type = c['type'] as int;
    final t = AppText.of(context);
    final cs = Theme.of(context).colorScheme;
    final options = (c['list'] as List? ?? []).whereType<Map>().toList();
    return Dialog(
      clipBehavior: Clip.antiAlias,
      backgroundColor: DialogSurfaces.of(context).body,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 540),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DialogTitleBar(
              icon: Icons.tune,
              title: c['label']?.toString() ?? c['code'].toString(),
            ),
            Flexible(
              child: DialogScrollBody(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
                child: DialogCard(
                  padding: type >= 400 && type <= 414
                      ? const EdgeInsets.symmetric(vertical: 4)
                      : const EdgeInsets.all(16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: type >= 400 && type <= 414 ? 0 : 12,
                    children: [
                      if (c['confirm'] is String)
                        Padding(
                          padding: type >= 400 && type <= 414
                              ? const EdgeInsets.all(14)
                              : EdgeInsets.zero,
                          child: Text(
                            c['confirm'] as String,
                            style: t.description,
                          ),
                        ),
                      if (type == 500)
                        Text(
                          'Run this action on the projector?',
                          style: t.description,
                        ),
                      if (type == 100)
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('Enabled', style: t.body),
                          value: _value == true,
                          onChanged: (v) => setState(() => _value = v),
                        ),
                      if (type >= 400 && type <= 414)
                        for (var i = 0; i < options.length; i++) ...[
                          if (i > 0)
                            Divider(
                              height: 1,
                              thickness: 1,
                              color: cs.outlineVariant.withValues(alpha: 0.6),
                            ),
                          ListTile(
                            title: Text(
                              options[i]['text']?.toString() ??
                                  '${options[i]['idx']}',
                              style: t.body,
                            ),
                            leading: Icon(
                              _value == options[i]['idx']
                                  ? Icons.radio_button_checked
                                  : Icons.radio_button_off,
                              color: _value == options[i]['idx']
                                  ? cs.primary
                                  : cs.onSurfaceVariant,
                            ),
                            enabled: options[i]['enabled'] != false,
                            onTap: options[i]['enabled'] == false
                                ? null
                                : () => setState(
                                    () => _value = options[i]['idx'],
                                  ),
                          ),
                        ],
                      if (type >= 200 && type <= 204)
                        LabeledField(
                          label: 'Value',
                          error: _error != null,
                          help: _error != null
                              ? FieldHelp(_error!, tone: FieldHelpTone.error)
                              : FieldHelp(
                                  '${c['min'] is num ? (c['min'] as num) / _scale : '?'} … ${c['max'] is num ? (c['max'] as num) / _scale : '?'}',
                                ),
                          child: TextField(
                            controller: _text,
                            style: monoFieldStyle,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                              signed: true,
                            ),
                            decoration: dialogFieldDecoration(
                              context,
                              error: _error != null,
                            ),
                            onSubmitted: (_) => _apply(),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            DialogFooter(actionLabel: 'Apply', onAction: _apply),
          ],
        ),
      ),
    );
  }
}
