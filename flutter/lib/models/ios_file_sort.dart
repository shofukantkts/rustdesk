import 'package:path/path.dart' as p;

enum IosFileSortField { name, type, modified, size }

enum IosFileSortView {
  panelComputer,
  panelDownloaded,
  pageLocal,
  pageRemote,
}

class IosFileSortPreference {
  const IosFileSortPreference({
    required this.field,
    required this.ascending,
  });

  final IosFileSortField field;
  final bool ascending;

  IosFileSortPreference copyWith({
    IosFileSortField? field,
    bool? ascending,
  }) {
    return IosFileSortPreference(
      field: field ?? this.field,
      ascending: ascending ?? this.ascending,
    );
  }

  Map<String, Object> toJson() => {
        'field': field.name,
        'ascending': ascending,
      };

  static IosFileSortPreference? tryParse(Object? value) {
    if (value is! Map) return null;
    final fieldName = value['field'];
    final ascending = value['ascending'];
    if (fieldName is! String || ascending is! bool) return null;
    final field = IosFileSortField.values
        .where((candidate) => candidate.name == fieldName)
        .firstOrNull;
    if (field == null) return null;
    return IosFileSortPreference(field: field, ascending: ascending);
  }
}

class IosFileSortKey {
  const IosFileSortKey({
    required this.name,
    required this.path,
    required this.size,
    required this.modifiedTime,
    this.isDirectory = false,
    this.isDrive = false,
  });

  final String name;
  final String path;
  final int size;
  final int? modifiedTime;
  final bool isDirectory;
  final bool isDrive;

  bool get isGroupedDirectory => isDirectory || isDrive;

  String get lowercaseName => name.toLowerCase();

  String get typeKey {
    final extension = p.extension(name).toLowerCase();
    return extension.isEmpty ? name.toLowerCase() : extension.substring(1);
  }
}

List<T> sortIosFileItems<T>(
  Iterable<T> items, {
  required IosFileSortField field,
  required bool ascending,
  required IosFileSortKey Function(T item) keyOf,
  bool directoriesFirst = true,
}) {
  final indexed = <(int, T)>[];
  var index = 0;
  for (final item in items) {
    indexed.add((index++, item));
  }
  indexed.sort((left, right) {
    final leftKey = keyOf(left.$2);
    final rightKey = keyOf(right.$2);
    final result = compareIosFileSortKeys(
      leftKey,
      rightKey,
      field: field,
      ascending: ascending,
      directoriesFirst: directoriesFirst,
    );
    return result != 0 ? result : left.$1.compareTo(right.$1);
  });
  return indexed.map((entry) => entry.$2).toList(growable: false);
}

int compareIosFileSortKeys(
  IosFileSortKey left,
  IosFileSortKey right, {
  required IosFileSortField field,
  required bool ascending,
  bool directoriesFirst = true,
}) {
  if (directoriesFirst && left.isGroupedDirectory != right.isGroupedDirectory) {
    return left.isGroupedDirectory ? -1 : 1;
  }

  var primary = 0;
  switch (field) {
    case IosFileSortField.name:
      primary = left.lowercaseName.compareTo(right.lowercaseName);
    case IosFileSortField.type:
      primary = left.typeKey.compareTo(right.typeKey);
    case IosFileSortField.modified:
      final leftDate = left.modifiedTime;
      final rightDate = right.modifiedTime;
      if (leftDate == null && rightDate != null) return 1;
      if (leftDate != null && rightDate == null) return -1;
      if (leftDate != null && rightDate != null) {
        primary = leftDate.compareTo(rightDate);
      }
    case IosFileSortField.size:
      primary = left.size.compareTo(right.size);
  }

  if (primary != 0) {
    return ascending ? primary : -primary;
  }
  final nameOrder = left.lowercaseName.compareTo(right.lowercaseName);
  if (nameOrder != 0) return nameOrder;
  return left.path.compareTo(right.path);
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull {
    final iterator = this.iterator;
    return iterator.moveNext() ? iterator.current : null;
  }
}
