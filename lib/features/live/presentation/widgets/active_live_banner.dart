import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:astro_astrologer/core/widgets/app_text.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_controller.dart';

class ActiveLiveBanner extends StatelessWidget {
  final EdgeInsetsGeometry margin;

  const ActiveLiveBanner({
    super.key,
    this.margin = const EdgeInsets.only(bottom: 12),
  });

  @override
  Widget build(BuildContext context) {
    if (!Get.isRegistered<LiveController>()) {
      return const SizedBox.shrink();
    }
    final liveController = Get.find<LiveController>();

    return Obx(() {
      final session = liveController.currentActiveSession.value;
      if (session == null || session.status != 'ongoing') {
        return const SizedBox.shrink();
      }

      return Container(
        margin: margin,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            colors: [Color(0xFFD32F2F), Color(0xFFE65100)],
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
          ),
          borderRadius: BorderRadius.circular(14),
          boxShadow: [
            BoxShadow(
              color: Colors.red.withOpacity(0.28),
              blurRadius: 10,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 9,
                  height: 9,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                AppText(
                  'YOU ARE LIVE'.tr,
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.8,
                ),
                const Spacer(),
                Row(
                  children: [
                    const Icon(Icons.visibility, color: Colors.white, size: 14),
                    const SizedBox(width: 4),
                    AppText(
                      '${session.viewerCount}',
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 6),
            AppText(
              session.title,
              color: Colors.white,
              fontSize: 14.5,
              fontWeight: FontWeight.w700,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () => liveController.rejoinSession(session),
                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                    label: Text(
                      'Rejoin Live'.tr,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: const Color(0xFFD32F2F),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      elevation: 0,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                OutlinedButton(
                  onPressed: () => _confirmEndLive(context, liveController, session.id, session.title),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Colors.white, width: 1.2),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: Text(
                    'End Live'.tr,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    });
  }

  void _confirmEndLive(
    BuildContext context,
    LiveController liveController,
    int sessionId,
    String title,
  ) {
    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: AppText(
          'End Live Session?'.tr,
          fontWeight: FontWeight.w700,
          fontSize: 18,
        ),
        content: AppText(
          'Are you sure you want to end "$title" for all viewers?'.tr,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: AppText('Cancel'.tr, color: Colors.grey),
          ),
          TextButton(
            onPressed: () async {
              Navigator.of(dialogCtx).pop();
              await liveController.stopBroadcast(sessionId);
              await liveController.stopSession(sessionId);
            },
            child: AppText(
              'End Live'.tr,
              color: Colors.red,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}
