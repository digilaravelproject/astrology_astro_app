import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:astro_astrologer/core/theme/app_colors.dart';
import 'package:astro_astrologer/core/widgets/app_text.dart';
import 'package:astro_astrologer/core/widgets/custom_button.dart';
import 'package:astro_astrologer/routes/route_helper.dart';

class PendingApprovalScreen extends StatelessWidget {
  final String status;
  final String? customMessage;

  const PendingApprovalScreen({
    super.key,
    this.status = 'pending',
    this.customMessage,
  });

  bool get _isRejected => status.toLowerCase() == 'rejected';

  bool get _isSuspended =>
      status.toLowerCase() == 'suspended' || status.toLowerCase() == 'blocked';

  @override
  Widget build(BuildContext context) {
    final String title =
        _isRejected
            ? 'Application Rejected'
            : _isSuspended
            ? 'Account Suspended'
            : 'Approval Pending';

    final String body =
        customMessage?.trim().isNotEmpty == true
            ? customMessage!.trim()
            : _isRejected
            ? 'Your astrologer application was not approved. Please contact support for more details.'
            : _isSuspended
            ? 'Your astrologer account is currently suspended. Please contact support for assistance.'
            : 'Your profile has been submitted successfully and is under review. You can log in once the admin approves your account (usually within 24–48 hours).';

    final IconData icon =
        _isRejected || _isSuspended
            ? Icons.error_outline_rounded
            : Icons.hourglass_top_rounded;

    final Color accentColor =
        _isRejected || _isSuspended ? Colors.red.shade700 : Colors.amber.shade800;

    final Color bgTint =
        _isRejected || _isSuspended ? Colors.red.shade50 : Colors.amber.shade50;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          Get.offAllNamed(RouteHelper.getLoginRoute());
        }
      },
      child: Scaffold(
        backgroundColor: Colors.white,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Spacer(),
                Container(
                  width: 96,
                  height: 96,
                  decoration: BoxDecoration(
                    color: bgTint,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(icon, size: 48, color: accentColor),
                ),
                const SizedBox(height: 28),
                AppText(
                  title.tr,
                  fontSize: 22,
                  fontWeight: FontWeight.w700,
                  color: const Color(0xFF1A1A2E),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: bgTint,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: accentColor.withOpacity(0.35)),
                  ),
                  child: AppText(
                    'Status: ${status.toUpperCase()}',
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: accentColor,
                  ),
                ),
                const SizedBox(height: 20),
                AppText(
                  body,
                  fontSize: 14,
                  color: Colors.black54,
                  textAlign: TextAlign.center,
                  height: 1.5,
                ),
                const Spacer(),
                CustomButton(
                  text: 'Back to Login'.tr,
                  borderRadius: 100,
                  backgroundColor: AppColors.primaryColor,
                  onPressed: () => Get.offAllNamed(RouteHelper.getLoginRoute()),
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
