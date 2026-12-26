import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';

/// Repeats bounded steps without queuing motor commands, or runs continuous
/// press-and-hold motor motion when [onHoldStart] and [onHoldStop] are
/// supplied (short click = single [onStep], holding past 300 ms = continuous
/// move stopped immediately on release, cancel, exit, blur, or dispose).
class HoldStepButton extends StatefulWidget {
  const HoldStepButton({
    super.key,
    required this.label,
    required this.enabled,
    required this.onStep,
    required this.child,
    this.onHoldStart,
    this.onHoldStop,
    this.borderRadius = 6,
  });
  final String label;
  final bool enabled;
  final Future<bool> Function() onStep;
  final Future<bool> Function()? onHoldStart;
  final Future<void> Function()? onHoldStop;
  final Widget child;
  final double borderRadius;
  @override
  State<HoldStepButton> createState() => _HoldStepButtonState();
}

class _HoldStepButtonState extends State<HoldStepButton>
    with WidgetsBindingObserver {
  static const _holdThreshold = Duration(milliseconds: 300);

  final _focus = FocusNode();
  int _generation = 0;
  int? _pointer;
  bool _pressed = false;
  bool _inFlight = false;
  bool _continuousPending = false;
  bool _continuousActive = false;
  Timer? _timer;

  bool get _supportsContinuous =>
      widget.onHoldStart != null && widget.onHoldStop != null;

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

  void _stop({bool fireTapIfPending = false}) {
    final wasPending = _continuousPending;
    final wasContinuous = _continuousActive;
    _timer?.cancel();
    _timer = null;
    _continuousPending = false;
    _continuousActive = false;
    _generation++;
    _pointer = null;
    if (_pressed && mounted) setState(() => _pressed = false);
    if (wasContinuous) {
      unawaited(widget.onHoldStop?.call());
    } else if (fireTapIfPending && wasPending && mounted && widget.enabled) {
      unawaited(_step());
    }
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
    if (_supportsContinuous) {
      _continuousPending = true;
      _timer = Timer(_holdThreshold, () {
        unawaited(_beginContinuous(generation));
      });
    } else {
      await _repeat(generation, first: true);
    }
  }

  Future<void> _beginContinuous(int generation) async {
    if (!mounted || generation != _generation || !widget.enabled) return;
    _continuousPending = false;
    _continuousActive = true;
    var started = false;
    try {
      started = await widget.onHoldStart!();
    } catch (_) {
      started = false;
    }
    if (!mounted || generation != _generation) {
      // Released while start command was in flight: guarantee motor stop.
      if (started) {
        unawaited(widget.onHoldStop?.call());
      }
      _continuousActive = false;
      return;
    }
    if (!started) {
      _continuousActive = false;
      await _repeat(generation, first: false);
    }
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
    if (_continuousActive) {
      _continuousActive = false;
      unawaited(widget.onHoldStop?.call());
    }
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
              if (event.pointer == _pointer) _stop(fireTapIfPending: true);
            },
            onPointerCancel: (event) {
              if (event.pointer == _pointer) _stop();
            },
            child: Container(
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(widget.borderRadius),
                color: _pressed
                    ? Theme.of(context).colorScheme.primaryContainer
                    : Colors.transparent,
              ),
              child: widget.child,
            ),
          ),
        ),
      ),
    ),
  );
}
