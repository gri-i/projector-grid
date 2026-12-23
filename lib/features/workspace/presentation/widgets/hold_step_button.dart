import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';

/// Repeats bounded steps without queuing motor commands. Releasing the pointer
/// stops scheduling; an already submitted step may still finish.
class HoldStepButton extends StatefulWidget {
  const HoldStepButton({
    super.key,
    required this.label,
    required this.enabled,
    required this.onStep,
    required this.child,
  });
  final String label;
  final bool enabled;
  final Future<bool> Function() onStep;
  final Widget child;
  @override
  State<HoldStepButton> createState() => _HoldStepButtonState();
}

class _HoldStepButtonState extends State<HoldStepButton>
    with WidgetsBindingObserver {
  final _focus = FocusNode();
  int _generation = 0;
  int? _pointer;
  bool _pressed = false;
  bool _inFlight = false;
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(covariant HoldStepButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) _stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _stop();
  }

  void _stop() {
    _timer?.cancel();
    _generation++;
    _pointer = null;
    if (_pressed && mounted) setState(() => _pressed = false);
  }

  Future<bool> _step() async {
    if (_inFlight || !widget.enabled) return false;
    _inFlight = true;
    try {
      return await widget.onStep();
    } catch (_) {
      return false;
    } finally {
      _inFlight = false;
    }
  }

  Future<void> _start(PointerDownEvent event) async {
    if (!widget.enabled ||
        event.buttons != kPrimaryButton ||
        _pointer != null ||
        _inFlight) {
      return;
    }
    _focus.requestFocus();
    _pointer = event.pointer;
    final generation = ++_generation;
    setState(() => _pressed = true);
    await _repeat(generation, first: true);
  }

  Future<void> _repeat(int generation, {bool first = false}) async {
    if (!mounted || generation != _generation || !widget.enabled) return;
    if (!await _step()) {
      if (mounted && generation == _generation) _stop();
      return;
    }
    if (!mounted || generation != _generation) return;
    _timer = Timer(
      Duration(milliseconds: first ? 350 : 100),
      () => _repeat(generation),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Tooltip(
    message: widget.label,
    child: Semantics(
      button: true,
      enabled: widget.enabled,
      label: widget.label,
      onTap: widget.enabled
          ? () {
              _step();
            }
          : null,
      child: FocusableActionDetector(
        focusNode: _focus,
        enabled: widget.enabled,
        onFocusChange: (focused) {
          if (!focused) _stop();
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              _step();
              return null;
            },
          ),
        },
        mouseCursor: widget.enabled
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        child: MouseRegion(
          onExit: (_) => _stop(),
          child: Listener(
            onPointerDown: _start,
            onPointerUp: (event) {
              if (event.pointer == _pointer) _stop();
            },
            onPointerCancel: (event) {
              if (event.pointer == _pointer) _stop();
            },
            child: Container(
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                color: _pressed
                    ? Theme.of(context).colorScheme.primaryContainer
                    : Colors.transparent,
              ),
              child: Opacity(
                opacity: widget.enabled ? 1 : .3,
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
