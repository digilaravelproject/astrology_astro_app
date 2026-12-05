import 'dart:io';
import 'package:flutter/material.dart';
import 'package:iconsax_flutter/iconsax_flutter.dart';
import 'package:get/get.dart';
import 'package:image_picker/image_picker.dart';
import 'package:astro_astrologer/core/theme/app_colors.dart';
import 'package:astro_astrologer/core/widgets/app_text.dart';
import 'package:astro_astrologer/core/widgets/custom_app_bar.dart';
import 'package:astro_astrologer/core/widgets/image_picker_bottom_sheet.dart';
import 'package:astro_astrologer/features/profile/presentation/controllers/gallery_controller.dart';
import 'package:astro_astrologer/features/profile/model/gallery_model.dart';
import 'package:astro_astrologer/core/utils/logger.dart';
import 'package:astro_astrologer/features/profile/repository/gallery_repository.dart';
import 'package:astro_astrologer/features/profile/usecase/gallery_usecases.dart';
import 'package:astro_astrologer/core/widgets/custom_image_widget.dart';

class GalleryScreen extends StatelessWidget {
  const GalleryScreen({super.key});

  @override
  Widget build(BuildContext context) {
    if (!Get.isRegistered<GalleryController>()) {
      Get.lazyPut(() => GalleryRepository(apiClient: Get.find()));
      Get.lazyPut(() => GetGalleryImagesUseCase(repository: Get.find()));
      Get.lazyPut(() => UploadGalleryImagesUseCase(repository: Get.find()));
      Get.lazyPut(() => ToggleGalleryVisibilityUseCase(repository: Get.find()));
      Get.lazyPut(() => DeleteGalleryImageUseCase(repository: Get.find()));
      Get.put(
        GalleryController(
          getGalleryImagesUseCase: Get.find(),
          uploadGalleryImagesUseCase: Get.find(),
          toggleGalleryVisibilityUseCase: Get.find(),
          deleteGalleryImageUseCase: Get.find(),
        ),
      );
    }
    final controller = Get.find<GalleryController>();

    // return DefaultTabController(
    //   length: 2,
    //   child:
    return Scaffold(
      backgroundColor: const Color(0xFFF9F9F9),
      appBar: CustomAppBar(title: 'Gallery'.tr),
      body: Column(
        children: [
          _buildNoticeBanner(),
          const Expanded(child: GalleryGridView(tabType: 'profile')),
          _buildUploadButton(context, controller),
        ],
      ),
    );
  }

  Widget _buildNoticeBanner() {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.all(16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF9E7),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFFFEAB0)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            Iconsax.info_circle_copy,
            color: Color(0xFFB88E00),
            size: 20,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: AppText(
              'Admin takes upto 7 days to approve the image. Your image shall be visible to customers when you enable at least 3 images.'
                  .tr,
              fontSize: 13,
              color: const Color(0xFF856404),
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUploadButton(
    BuildContext context,
    GalleryController controller,
  ) {
    return Container(
      padding: const EdgeInsets.all(20),
      color: Colors.white,
      child: Obx(
        () => ElevatedButton(
          onPressed:
              controller.isUploading.value
                  ? null
                  : () => _showUploadOptions(context, controller),
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.primaryColor,
            foregroundColor: Colors.white,
            minimumSize: const Size(double.infinity, 54),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(100),
            ),
            elevation: 0,
          ),
          child:
              controller.isUploading.value
                  ? const SizedBox(
                    height: 24,
                    width: 24,
                    child: CircularProgressIndicator(
                      color: Colors.white,
                      strokeWidth: 2,
                    ),
                  )
                  : Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Iconsax.add_square_copy, size: 20),
                      const SizedBox(width: 8),
                      AppText(
                        'Upload Image'.tr,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ],
                  ),
        ),
      ),
    );
  }

  void _showUploadOptions(BuildContext context, GalleryController controller) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder:
          (context) => ImagePickerBottomSheet(
            onImagePicked: (file) {
              controller.uploadImages([file]);
            },
          ),
    );

    // For multiple images, we can add a specific button or handle it here
    // But since the current BottomSheet handles one, we'll stick to it or expand it.
  }
}

class GalleryGridView extends StatelessWidget {
  final String tabType;
  const GalleryGridView({super.key, required this.tabType});

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<GalleryController>();

    return Obx(() {
      if (controller.isLoading.value) {
        return const Center(child: CircularProgressIndicator());
      }

      // Filter images based on tabType
      final images =
          tabType == 'live'
              ? controller.images.where((img) => img.isApproved).toList()
              : controller.images.toList();

      if (images.isEmpty) {
        return Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Iconsax.gallery_copy, size: 60, color: Colors.grey.shade300),
              const SizedBox(height: 16),
              AppText('No images found'.tr,
                fontSize: 16,
                color: Colors.grey.shade500,
              ),
            ],
          ),
        );
      }

      return GridView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          crossAxisSpacing: 16,
          mainAxisSpacing: 16,
          childAspectRatio: 0.75,
        ),
        itemCount: images.length,
        itemBuilder: (context, index) {
          return _buildGalleryItem(context, controller, images[index]);
        },
      );
    });
  }

  Widget _buildGalleryItem(
    BuildContext context,
    GalleryController controller,
    GalleryImage item,
  ) {
    final bool isVerified = item.isApproved;
    final bool isRejected = item.isRejected;
    final bool isEnabled = item.isVisible;
    final Color statusColor =
        isVerified
            ? Colors.green
            : isRejected
            ? Colors.red
            : Colors.orange;
    final Color statusBgColor =
        isVerified
            ? const Color(0xFFF3FFF3)
            : isRejected
            ? const Color(0xFFFFF3F3)
            : const Color(0xFFFFF9F3);

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.04),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(12),
                topRight: Radius.circular(12),
              ),
              child: CustomImageWidget(
                imagePath: item.url,
                fit: BoxFit.cover,
                width: double.infinity,
                errorBuilder:
                    (context, error, stackTrace) => Container(
                      color: Colors.grey[200],
                      child: const Icon(
                        Icons.image_not_supported_outlined,
                        color: Colors.grey,
                      ),
                    ),
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: statusBgColor,
              borderRadius: const BorderRadius.only(
                bottomLeft: Radius.circular(12),
                bottomRight: Radius.circular(12),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Icon(
                      isVerified
                          ? Icons.check_circle
                          : isRejected
                          ? Icons.cancel
                          : Iconsax.info_circle_copy,
                      color: statusColor,
                      size: 16,
                    ),
                    const SizedBox(width: 4),
                    AppText(
                      isVerified
                          ? 'Approved'.tr
                          : isRejected
                          ? 'Rejected'.tr
                          : 'Pending'.tr,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: statusColor,
                    ),
                  ],
                ),
                Row(
                  children: [
                    if (isVerified)
                      SizedBox(
                        height: 20,
                        width: 34,
                        child: Transform.scale(
                          scale: 0.7,
                          child: Switch(
                            value: isEnabled,
                            onChanged: (val) {
                              controller.toggleVisibility(item.id);
                            },
                            activeColor: AppColors.primaryColor,
                            activeTrackColor: AppColors.primaryColor
                                .withOpacity(0.2),
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                      ),
                    if (isVerified) const SizedBox(width: 8),
                    GestureDetector(
                      onTap:
                          () => _showDeleteDialog(context, controller, item.id),
                      child: const Icon(
                        Iconsax.trash_copy,
                        color: Colors.grey,
                        size: 16,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _showDeleteDialog(
    BuildContext context,
    GalleryController controller,
    int id,
  ) {
    showDialog(
      context: context,
      builder:
          (context) => AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            title: AppText('Confirm Delete'.tr,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
            content: AppText('Are you sure you want to delete this image?'.tr,
              fontSize: 15,
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: AppText('No'.tr,
                  color: Colors.grey,
                  fontWeight: FontWeight.w600,
                ),
              ),
              TextButton(
                onPressed: () {
                  controller.deleteImage(id);
                  Navigator.pop(context);
                },
                child: AppText('Yes'.tr,
                  color: Colors.red,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
    );
  }
}
