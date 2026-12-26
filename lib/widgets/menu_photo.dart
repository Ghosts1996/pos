import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../utils/adaptive.dart';

/// Откуда взять фото блюда или категории: галерея или камера.
/// На компьютере камеры нет — сразу выбор файла.
Future<ImageSource?> pickPhotoSource(BuildContext context) async {
  if (isWindowsApp) return ImageSource.gallery;
  return showModalBottomSheet<ImageSource>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Wrap(
        children: [
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: const Text('Выбрать из галереи'),
            onTap: () => Navigator.pop(ctx, ImageSource.gallery),
          ),
          ListTile(
            leading: const Icon(Icons.photo_camera_outlined),
            title: const Text('Сделать фото'),
            onTap: () => Navigator.pop(ctx, ImageSource.camera),
          ),
        ],
      ),
    ),
  );
}

/// Табак, кальяны и принадлежности гостю можно показывать только списком без
/// изображений (ст. 19 закона № 15-ФЗ), фото — лишь для персонала.
Future<bool> confirmTobaccoPhoto(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      scrollable: true,
      title: const Text('Фото табачной позиции'),
      content: const Text(
        'Фото увидят только сотрудники в кассе. Гостям закон разрешает показывать табак, '
        'кальяны, чаши и другие принадлежности только списком — названием и ценой, без '
        'изображений (ст. 19 закона № 15-ФЗ), поэтому в меню гостя такие позиции идут '
        'отдельным чёрно-белым перечнем по алфавиту, без фото. '
        'За нарушение штрафуют заведение.',
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Понятно, загрузить')),
      ],
    ),
  );
  return ok == true;
}
