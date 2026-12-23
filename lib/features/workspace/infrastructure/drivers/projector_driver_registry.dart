import '../../domain/projector_node.dart';
import 'christie_driver.dart';
import 'panasonic_driver.dart';
import 'projector_driver.dart';

class ProjectorDriverRegistry {
  ProjectorDriverRegistry({
    PanasonicDriver? panasonicDriver,
    ChristieDriver? christieDriver,
  }) : _panasonicDriver = panasonicDriver ?? PanasonicDriver(),
       _christieDriver = christieDriver ?? ChristieDriver();

  final PanasonicDriver _panasonicDriver;
  final ChristieDriver _christieDriver;
  Stream<ChristieSignalUpdate> get christieSignalUpdates =>
      _christieDriver.signalUpdates;

  void retainNodes(Iterable<ProjectorNode> nodes) =>
      _christieDriver.retainNodes(nodes);
  void dispose() {
    _panasonicDriver.dispose();
    _christieDriver.dispose();
  }

  ProjectorDriver forNode(ProjectorNode node) {
    return switch (node.brand) {
      ProjectorBrand.panasonic => _panasonicDriver,
      ProjectorBrand.christie => _christieDriver,
    };
  }
}
