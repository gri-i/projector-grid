String _modelKey(String model) => model
    .toUpperCase()
    .replaceAll(RegExp(r'[\s-]'), '')
    .replaceFirst(RegExp(r'^PT'), '');

Map<String, String> panasonicLensTypes(String model) {
  final key = _modelKey(model);
  const d75 = {
    'VXX:LNEI1=+00001': 'ET-D75LE6',
    'VXX:LNEI1=+00002': 'ET-D75LE10',
    'VXX:LNEI1=+00003': 'ET-D75LE20',
    'VXX:LNEI1=+00004': 'ET-D75LE30',
    'VXX:LNEI1=+00005': 'ET-D75LE40',
    'VXX:LNEI1=+00006': 'ET-D75LE8',
    'VXX:LNEI1=+00007': 'ET-D75LE95',
    'VXX:LNEI1=+00008': 'ET-D75LE90',
    'VXX:LNEI1=+00009': 'ET-D75LE50',
  };
  if (RegExp(r'^HTQ20[GJE]?$').hasMatch(key)) {
    return const {'VXX:LNEI1=+00007': 'ET-D75LE95'};
  }
  if (RegExp(r'^(?:RQ(?:50|32|22)K|RZ(?:31|21)K|RS(?:30|20)K)[LUEJ]{0,2}$')
      .hasMatch(key)) {
    return d75;
  }
  return const {};
}

Map<String, String> panasonicBackColors(String model) {
  final key = _modelKey(model);
  if (RegExp(r'^HTQ20[GJE]?$').hasMatch(key)) {
    return const {
      '0': 'Blue',
      '1': 'Black',
      '3': 'Default Logo',
      '11': 'User Image 1',
      '12': 'User Image 2',
      '13': 'User Image 3',
      '14': 'User Image 4',
    };
  }
  if (RegExp(r'^(?:RQ(?:32|22|13|35)K|RZ(?:31|21|12|34)K|RS20K)[LUEJ]{0,2}$')
      .hasMatch(key)) {
    return const {
      '0': 'Blue',
      '1': 'Black',
      '2': 'User Logo',
      '3': 'Default Logo',
    };
  }
  if (RegExp(r'^(?:VZ58[05]N?|VW54[05]N?|VX61[05]N?|EZ590|FZ570)[UEJ]?$')
      .hasMatch(key)) {
    return const {
      '0': 'Blue',
      '1': 'Black',
      '2': 'Default Logo',
      '3': 'User Logo',
    };
  }
  return const {'0': 'Blue', '1': 'Black'};
}

Set<String>? documentedPanasonicPatterns(String model) {
  final key = _modelKey(model);
  const rz21 = {
    '00',
    '01',
    '02',
    '05',
    '06',
    '07',
    '08',
    '32',
    '33',
    '34',
    '51',
    '70',
    '71',
    '72',
    '73',
  };
  if (RegExp(r'^HTQ20[GJE]?$').hasMatch(key)) {
    return const {
      ...rz21,
      '11',
      '59',
      '74',
      '75',
      '87',
      'A1',
      'A2',
      'A3',
      'A4',
    };
  }
  if (RegExp(r'^(?:RZ21K|RS20K)[LUEJ]{0,2}$').hasMatch(key)) return rz21;
  return null;
}
