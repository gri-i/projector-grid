// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'christie_panel_provider.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning
/// Selected Christie projectors when the selection is non-empty and consists
/// exclusively of Christie projectors; empty otherwise.

@ProviderFor(selectedChristieNodes)
final selectedChristieNodesProvider = SelectedChristieNodesProvider._();

/// Selected Christie projectors when the selection is non-empty and consists
/// exclusively of Christie projectors; empty otherwise.

final class SelectedChristieNodesProvider
    extends
        $FunctionalProvider<
          List<ProjectorNode>,
          List<ProjectorNode>,
          List<ProjectorNode>
        >
    with $Provider<List<ProjectorNode>> {
  /// Selected Christie projectors when the selection is non-empty and consists
  /// exclusively of Christie projectors; empty otherwise.
  SelectedChristieNodesProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'selectedChristieNodesProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$selectedChristieNodesHash();

  @$internal
  @override
  $ProviderElement<List<ProjectorNode>> $createElement(
    $ProviderPointer pointer,
  ) => $ProviderElement(pointer);

  @override
  List<ProjectorNode> create(Ref ref) {
    return selectedChristieNodes(ref);
  }

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(List<ProjectorNode> value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<List<ProjectorNode>>(value),
    );
  }
}

String _$selectedChristieNodesHash() =>
    r'6e5bff0c0910ce5976b38db32e36c1b68a2c4d24';

/// Customizable Christie panel: pages of cards of built-in Christie controls
/// and custom raw TCP 3002 commands, saved to `christie_panel.json`.

@ProviderFor(ChristiePanelNotifier)
final christiePanelProvider = ChristiePanelNotifierProvider._();

/// Customizable Christie panel: pages of cards of built-in Christie controls
/// and custom raw TCP 3002 commands, saved to `christie_panel.json`.
final class ChristiePanelNotifierProvider
    extends $NotifierProvider<ChristiePanelNotifier, ChristiePanel> {
  /// Customizable Christie panel: pages of cards of built-in Christie controls
  /// and custom raw TCP 3002 commands, saved to `christie_panel.json`.
  ChristiePanelNotifierProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'christiePanelProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$christiePanelNotifierHash();

  @$internal
  @override
  ChristiePanelNotifier create() => ChristiePanelNotifier();

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(ChristiePanel value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<ChristiePanel>(value),
    );
  }
}

String _$christiePanelNotifierHash() =>
    r'33424b3bc8bb07d47d551ca9ac86d8c14a839b1a';

/// Customizable Christie panel: pages of cards of built-in Christie controls
/// and custom raw TCP 3002 commands, saved to `christie_panel.json`.

abstract class _$ChristiePanelNotifier extends $Notifier<ChristiePanel> {
  ChristiePanel build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<ChristiePanel, ChristiePanel>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<ChristiePanel, ChristiePanel>,
              ChristiePanel,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
  }
}
