enum ProjectorCommand { powerOn, powerOff, shutterOpen, shutterClose }

ProjectorCommand? projectorCommandFromLegacy(String command) {
  return switch (command) {
    'PON' => ProjectorCommand.powerOn,
    'POF' => ProjectorCommand.powerOff,
    'OSH:0' => ProjectorCommand.shutterOpen,
    'OSH:1' => ProjectorCommand.shutterClose,
    _ => null,
  };
}

String panasonicCommandFor(ProjectorCommand command) {
  return switch (command) {
    ProjectorCommand.powerOn => 'PON',
    ProjectorCommand.powerOff => 'POF',
    ProjectorCommand.shutterOpen => 'OSH:0',
    ProjectorCommand.shutterClose => 'OSH:1',
  };
}
