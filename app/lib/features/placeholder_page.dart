import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../core/ink_icons.dart';

class PlaceholderPage extends StatelessWidget {
  const PlaceholderPage({
    super.key,
    required this.icon,
    required this.title,
    required this.phase,
    required this.desc,
  });

  final IconData icon;
  final String title;
  final String phase;
  final String desc;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: T.surfaceAlt,
                borderRadius: BorderRadius.circular(13),
                border: Border.all(color: T.inkLine),
              ),
              child: BrushIcon(icon, size: 24, color: T.textFaint),
            ),
            const SizedBox(height: 18),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title, style: ui(16, weight: FontWeight.w600)),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: T.inkSoft,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Text(phase, style: ui(10.5, color: T.accent, weight: FontWeight.w600)),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              desc,
              textAlign: TextAlign.center,
              style: ui(12.5, color: T.textFaint, height: 1.9),
            ),
          ],
        ),
      ),
    );
  }
}
