import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// Фото блюда из дискового кэша; нет фото или не загрузилось — первая буква
/// названия на тёплой подложке.
class DishPhoto extends StatelessWidget {
  const DishPhoto({super.key, required this.url, required this.name, this.radius = 16, this.width, this.height});
  final String url;
  final String name;
  final double radius;
  final double? width, height;

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: SizedBox(
          width: width,
          height: height,
          child: url.isEmpty
              ? _letter()
              : CachedNetworkImage(
                  imageUrl: url,
                  fit: BoxFit.cover,
                  // Декодируем под размер плитки: исходник до 1600 px на
                  // каждую картинку тормозил слабые планшеты.
                  memCacheWidth: (MediaQuery.devicePixelRatioOf(context) * 220).round(),
                  useOldImageOnUrlChange: true,
                  fadeInDuration: Duration.zero,
                  fadeOutDuration: Duration.zero,
                  placeholder: (_, __) => ColoredBox(color: AppColors.surfaceElevated),
                  errorWidget: (_, __, ___) => _letter(),
                ),
        ),
      );

  Widget _letter() {
    final n = name.trim();
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [AppColors.selectionStrong, AppColors.selection],
        ),
      ),
      child: Center(
        child: FittedBox(
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Text(n.isEmpty ? '' : n.characters.first.toUpperCase(),
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: AppColors.accent)),
          ),
        ),
      ),
    );
  }
}
