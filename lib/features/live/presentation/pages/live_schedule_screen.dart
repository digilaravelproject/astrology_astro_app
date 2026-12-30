import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:iconsax_flutter/iconsax_flutter.dart';
import 'package:intl/intl.dart';
import 'package:astro_astrologer/core/theme/app_colors.dart';
import 'package:astro_astrologer/core/widgets/app_text.dart';
import 'package:astro_astrologer/core/widgets/custom_button.dart';
import 'package:astro_astrologer/core/widgets/custom_app_bar.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_controller.dart';
import 'package:astro_astrologer/features/live/presentation/widgets/active_live_banner.dart';
import 'package:astro_astrologer/features/live/data/models/live_session_model.dart';
import 'package:astro_astrologer/core/utils/custom_snackbar.dart';

class LiveScheduleScreen extends StatefulWidget {
  const LiveScheduleScreen({super.key});

  @override
  State<LiveScheduleScreen> createState() => _LiveScheduleScreenState();
}

class _LiveScheduleScreenState extends State<LiveScheduleScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  late LiveController _controller;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _controller = Get.find<LiveController>();
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  void _showAddSessionSheet({LiveSessionModel? session}) {
    final titleController = TextEditingController(text: session?.title);
    final descriptionController = TextEditingController(
      text: session?.description,
    );
    final durationController = TextEditingController(
      text: session != null ? session.durationMinutes.toString() : '60',
    );
    final participantsController = TextEditingController(
      text: session != null ? session.maxParticipants.toString() : '100',
    );
    DateTime? selectedDateTime = session?.scheduledAt;
    String selectedDateText =
        session != null
            ? DateFormat('dd MMM yyyy').format(session.scheduledAt)
            : 'Select Date';
    String selectedTimeText =
        session != null
            ? DateFormat('hh:mm a').format(session.scheduledAt)
            : 'Select Time';
    bool isInstant = false;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder:
          (context) => StatefulBuilder(
            builder:
                (context, setSheetState) => Padding(
                  padding: EdgeInsets.only(
                    bottom: MediaQuery.of(context).viewInsets.bottom,
                  ),
                  child: Container(
                    padding: const EdgeInsets.all(24),
                    decoration: const BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.only(
                        topLeft: Radius.circular(30),
                        topRight: Radius.circular(30),
                      ),
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Center(
                            child: Container(
                              width: 50,
                              height: 5,
                              decoration: BoxDecoration(
                                color: Colors.grey.shade200,
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                          ),
                          const SizedBox(height: 24),
                          AppText(
                            session != null
                                ? 'Update Live Session'.tr
                                : 'Schedule Live Session'.tr,
                            fontSize: 20,
                            fontWeight: FontWeight.w800,
                            color: const Color(0xFF2E1A47),
                          ),
                          const SizedBox(height: 24),

                          // Topic Input
                          _buildLabel('Session Topic'.tr),
                          const SizedBox(height: 8),
                          _buildTextField(
                            titleController,
                            'Enter session topic...'.tr,
                          ),
                          const SizedBox(height: 16),

                          // Description Input
                          _buildLabel('Description'.tr),
                          const SizedBox(height: 8),
                          _buildTextField(
                            descriptionController,
                            'Enter session description...'.tr,
                            maxLines: 3,
                          ),
                          const SizedBox(height: 16),

                          // Instant toggle (Only for new sessions)
                          if (session == null) ...[
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _buildLabel('Go Live Instantly'.tr),
                                    const SizedBox(height: 4),
                                    AppText(
                                      'Start streaming immediately'.tr,
                                      fontSize: 11,
                                      color: Colors.grey.shade500,
                                    ),
                                  ],
                                ),
                                Switch(
                                  value: isInstant,
                                  activeColor: AppColors.primaryColor,
                                  onChanged: (val) {
                                    setSheetState(() {
                                      isInstant = val;
                                    });
                                  },
                                ),
                              ],
                            ),
                            const SizedBox(height: 16),
                          ],

                          // Duration & Participants Row
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _buildLabel('Duration (Mins)'.tr),
                                    const SizedBox(height: 8),
                                    _buildTextField(
                                      durationController,
                                      '60',
                                      isNumeric: true,
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _buildLabel('Max Participants'.tr),
                                    const SizedBox(height: 8),
                                    _buildTextField(
                                      participantsController,
                                      '100',
                                      isNumeric: true,
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 16),

                          // Date & Time Row (Only if not instant)
                          if (!isInstant) ...[
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      _buildLabel('Date'.tr),
                                      const SizedBox(height: 8),
                                      _buildPickerTrigger(
                                        text: selectedDateText,
                                        icon: Iconsax.calendar_copy,
                                        onTap: () async {
                                          final date = await showDatePicker(
                                            context: context,
                                            initialDate: DateTime.now(),
                                            firstDate: DateTime.now(),
                                            lastDate: DateTime.now().add(
                                              const Duration(days: 90),
                                            ),
                                          );
                                          if (date != null) {
                                            setSheetState(() {
                                              selectedDateText = DateFormat(
                                                'dd MMM yyyy',
                                              ).format(date);
                                              if (selectedDateTime != null) {
                                                selectedDateTime = DateTime(
                                                  date.year,
                                                  date.month,
                                                  date.day,
                                                  selectedDateTime!.hour,
                                                  selectedDateTime!.minute,
                                                );
                                              } else {
                                                selectedDateTime = DateTime(
                                                  date.year,
                                                  date.month,
                                                  date.day,
                                                );
                                              }
                                            });
                                          }
                                        },
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 16),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      _buildLabel('Time'.tr),
                                      const SizedBox(height: 8),
                                      _buildPickerTrigger(
                                        text: selectedTimeText,
                                        icon: Iconsax.clock_copy,
                                        onTap: () async {
                                          final time = await showTimePicker(
                                            context: context,
                                            initialTime: TimeOfDay.now(),
                                          );
                                          if (time != null) {
                                            final now = DateTime.now();
                                            DateTime tempDateTime;
                                            if (selectedDateTime != null) {
                                              tempDateTime = DateTime(
                                                selectedDateTime!.year,
                                                selectedDateTime!.month,
                                                selectedDateTime!.day,
                                                time.hour,
                                                time.minute,
                                              );
                                            } else {
                                              tempDateTime = DateTime(
                                                now.year,
                                                now.month,
                                                now.day,
                                                time.hour,
                                                time.minute,
                                              );
                                            }

                                            if (tempDateTime.isBefore(
                                              now.add(
                                                const Duration(minutes: 10),
                                              ),
                                            )) {
                                              CustomSnackBar.showError(
                                                'Please select a time at least 10 minutes from now',
                                              );
                                              return;
                                            }

                                            setSheetState(() {
                                              selectedTimeText = time.format(
                                                context,
                                              );
                                              selectedDateTime = tempDateTime;
                                            });
                                          }
                                        },
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 32),
                          ] else ...[
                            const SizedBox(height: 16),
                          ],

                          Obx(
                            () => CustomButton(
                              text:
                                  session != null
                                      ? 'Update Now'.tr
                                      : (isInstant
                                          ? 'Go Live Now'.tr
                                          : 'Schedule Now'.tr),
                              isLoading: _controller.isCreating.value,
                              onPressed: () {
                                if (titleController.text.trim().isEmpty) {
                                  CustomSnackBar.showError(
                                    'Please enter a session topic',
                                  );
                                  return;
                                }

                                if (descriptionController.text.trim().isEmpty) {
                                  CustomSnackBar.showError(
                                    'Please enter a session description',
                                  );
                                  return;
                                }

                                if (!isInstant) {
                                  if (selectedDateText == 'Select Date') {
                                    CustomSnackBar.showError(
                                      'Please select a date for the session',
                                    );
                                    return;
                                  }

                                  if (selectedTimeText == 'Select Time') {
                                    CustomSnackBar.showError(
                                      'Please select a time for the session',
                                    );
                                    return;
                                  }

                                  if (selectedDateTime == null) {
                                    CustomSnackBar.showError(
                                      'Invalid date and time selected',
                                    );
                                    return;
                                  }

                                  final now = DateTime.now();
                                  if (session == null &&
                                      selectedDateTime!.isBefore(
                                        now.add(const Duration(minutes: 5)),
                                      )) {
                                    CustomSnackBar.showError(
                                      'Session must be scheduled at least 5 minutes in advance',
                                    );
                                    return;
                                  }
                                }

                                final duration =
                                    int.tryParse(durationController.text) ?? 60;
                                if (duration < 15) {
                                  CustomSnackBar.showError(
                                    'Duration must be at least 15 minutes',
                                  );
                                  return;
                                }

                                final participants =
                                    int.tryParse(participantsController.text) ??
                                    100;
                                if (participants < 1) {
                                  CustomSnackBar.showError(
                                    'Max participants must be at least 1',
                                  );
                                  return;
                                }

                                Navigator.pop(context);
                                if (session != null) {
                                  _controller.updateSession(
                                    id: session.id,
                                    title: titleController.text,
                                    description: descriptionController.text,
                                    scheduledAt: selectedDateTime!,
                                    sessionType: 'public',
                                    duration: duration,
                                    maxParticipants: participants,
                                  );
                                } else {
                                  _controller.createSession(
                                    title: titleController.text,
                                    description: descriptionController.text,
                                    scheduledAt:
                                        isInstant
                                            ? DateTime.now()
                                            : selectedDateTime,
                                    sessionType: 'public',
                                    duration: duration,
                                    maxParticipants: participants,
                                    isInstant: isInstant,
                                  );
                                }
                              },
                              backgroundColor:
                                  isInstant
                                      ? Colors.red
                                      : AppColors.primaryColor,
                              borderRadius: 100,
                            ),
                          ),
                          const SizedBox(height: 20),
                        ],
                      ),
                    ),
                  ),
                ),
          ),
    );
  }

  Widget _buildLabel(String text) {
    return AppText(
      text,
      fontSize: 13,
      fontWeight: FontWeight.w600,
      color: Colors.grey.shade700,
    );
  }

  Widget _buildTextField(
    TextEditingController controller,
    String hint, {
    int maxLines = 1,
    bool isNumeric = false,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.grey.shade50,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.grey.shade200),
      ),
      child: TextField(
        controller: controller,
        maxLines: maxLines,
        keyboardType: isNumeric ? TextInputType.number : TextInputType.text,
        inputFormatters:
            isNumeric ? [FilteringTextInputFormatter.digitsOnly] : null,
        style: const TextStyle(fontSize: 14),
        decoration: InputDecoration(
          hintText: hint,
          border: InputBorder.none,
          contentPadding: const EdgeInsets.all(16),
        ),
      ),
    );
  }

  Widget _buildPickerTrigger({
    required String text,
    required IconData icon,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: Colors.grey.shade50,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.grey.shade200),
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: AppColors.primaryColor),
            const SizedBox(width: 10),
            Expanded(
              child: AppText(
                text,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color:
                    text.contains('Select')
                        ? Colors.grey
                        : const Color(0xFF2E1A47),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF9F9F9),
      appBar: CustomAppBar(title: 'Live Schedule'.tr),
      body: Column(
        children: [
          const ActiveLiveBanner(
            margin: EdgeInsets.fromLTRB(12, 12, 12, 4),
          ),
          Container(
            color: Colors.white,
            width: double.infinity,
            child: TabBar(
              controller: _tabController,
              isScrollable: false,
              dividerColor: Colors.transparent,
              labelColor: Colors.black,
              unselectedLabelColor: Colors.grey,
              indicatorColor: AppColors.primaryColor,
              indicatorSize: TabBarIndicatorSize.tab,
              labelStyle: const TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 13,
                fontFamily: 'Poppins',
              ),
              unselectedLabelStyle: const TextStyle(
                fontWeight: FontWeight.normal,
                fontSize: 13,
                fontFamily: 'Poppins',
              ),
              tabs: [Tab(text: "Upcoming".tr), Tab(text: "Completed".tr)],
            ),
          ),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [_buildUpcomingList(), _buildCompletedList()],
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showAddSessionSheet,
        backgroundColor: AppColors.primaryColor,
        icon: const Icon(Icons.add, color: Colors.white),
        label: AppText(
          'Schedule Live'.tr,
          color: Colors.white,
          fontWeight: FontWeight.w600,
          fontSize: 14,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(100)),
      ),
    );
  }

  Widget _buildUpcomingList() {
    return Obx(() {
      if (_controller.isLoading.value) {
        return const Center(child: CircularProgressIndicator());
      }
      if (_controller.upcomingSessions.isEmpty) {
        return _buildEmptyState('No upcoming live sessions'.tr);
      }
      return RefreshIndicator(
        onRefresh: () => _controller.getSessions(),
        child: ListView.builder(
          padding: const EdgeInsets.all(20),
          itemCount: _controller.upcomingSessions.length,
          itemBuilder: (context, index) {
            return _buildSessionCard(_controller.upcomingSessions[index], true);
          },
        ),
      );
    });
  }

  Widget _buildCompletedList() {
    return Obx(() {
      if (_controller.isLoading.value) {
        return const Center(child: CircularProgressIndicator());
      }
      if (_controller.completedSessions.isEmpty) {
        return _buildEmptyState('No past live sessions'.tr);
      }
      return RefreshIndicator(
        onRefresh: () => _controller.getSessions(),
        child: ListView.builder(
          padding: const EdgeInsets.all(20),
          itemCount: _controller.completedSessions.length,
          itemBuilder: (context, index) {
            return _buildSessionCard(
              _controller.completedSessions[index],
              false,
            );
          },
        ),
      );
    });
  }

  Widget _buildSessionCard(LiveSessionModel session, bool isUpcoming) {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF2E1A47).withOpacity(0.04),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
          BoxShadow(
            color: Colors.black.withOpacity(0.02),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Stack(
        children: [
          Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color:
                            session.status == 'ongoing'
                                ? Colors.red.shade50
                                : (isUpcoming
                                    ? AppColors.primaryColor.withOpacity(0.1)
                                    : Colors.grey.shade100),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Icon(
                        session.status == 'ongoing'
                            ? Iconsax.video_play_copy
                            : (isUpcoming
                                ? Iconsax.video_play_copy
                                : Iconsax.video_tick_copy),
                        color:
                            session.status == 'ongoing'
                                ? Colors.red
                                : (isUpcoming
                                    ? AppColors.primaryColor
                                    : Colors.grey.shade400),
                        size: 26,
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: AppText(
                                  session.title.tr,
                                  fontSize: 17,
                                  fontWeight: FontWeight.w800,
                                  color: const Color(0xFF2E1A47),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (session.status == 'ongoing') ...[
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.red.shade50,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: Colors.red.shade200,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 6,
                                        height: 6,
                                        decoration: const BoxDecoration(
                                          color: Colors.red,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      AppText('LIVE'.tr,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w800,
                                        color: Colors.red,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 4),
                          if (session.sessionType == 'private')
                            Row(
                              children: [
                                Icon(
                                  Iconsax.lock_copy,
                                  size: 10,
                                  color: Colors.amber.shade700,
                                ),
                                const SizedBox(width: 4),
                                AppText('Private Session'.tr,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.amber.shade700,
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (session.description != null &&
                    session.description!.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  AppText(
                    session.description!,
                    fontSize: 13,
                    color: Colors.grey.shade600,
                    maxLines: 2,
                    height: 1.5,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 18),
                  child: Divider(height: 1, thickness: 0.8),
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        _buildInfoTag(
                          Iconsax.calendar_copy,
                          DateFormat('dd MMM yyyy').format(session.scheduledAt),
                        ),
                        const SizedBox(width: 16),
                        _buildInfoTag(
                          Iconsax.clock_copy,
                          DateFormat('hh:mm a').format(session.scheduledAt),
                        ),
                      ],
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.grey.shade50,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: AppText(
                        '${session.durationMinutes}m',
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: Colors.grey.shade500,
                      ),
                    ),
                  ],
                ),
                if (session.status == 'ongoing') ...[
                  const SizedBox(height: 16),
                  CustomButton(
                    text: 'Stop Live Session'.tr,
                    backgroundColor: Colors.red,
                    onPressed: () => _confirmStop(session.id),
                    borderRadius: 12,
                  ),
                ] else if (session.status == 'upcoming') ...[
                  const SizedBox(height: 16),
                  CustomButton(
                    text: 'Start Live Session'.tr,
                    backgroundColor: Colors.green.shade600,
                    onPressed: () => _controller.startSession(session.id),
                    borderRadius: 12,
                  ),
                ],
              ],
            ),
          ),
          if (isUpcoming && session.status != 'completed')
            Positioned(
              top: 12,
              right: 12,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (session.status == 'upcoming') ...[
                    Material(
                      color: Colors.transparent,
                      child: InkWell(
                        onTap: () => _showAddSessionSheet(session: session),
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: AppColors.primaryColor.withOpacity(0.05),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            Iconsax.edit_copy,
                            color: AppColors.primaryColor,
                            size: 18,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () => _confirmDelete(session.id),
                      borderRadius: BorderRadius.circular(10),
                      child: Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.red.shade50.withOpacity(0.5),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Iconsax.trash_copy,
                          color: Colors.red.shade300,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildInfoTag(IconData icon, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: AppColors.primaryColor.withOpacity(0.8)),
        const SizedBox(width: 6),
        AppText(
          label,
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: const Color(0xFF2E1A47).withOpacity(0.7),
        ),
      ],
    );
  }

  void _confirmDelete(int sessionId) {
    showDialog(
      context: context,
      builder:
          (context) => AlertDialog(
            title: AppText('Delete Session?'.tr,
              fontWeight: FontWeight.w700,
              fontSize: 18,
            ),
            content: AppText('Are you sure you want to delete this live session? This action cannot be undone.'.tr,
            ),
            actions: [
              TextButton(
                onPressed: () => Get.back(),
                child: AppText('Cancel'.tr, color: Colors.grey),
              ),
              TextButton(
                onPressed: () {
                  Get.back();
                  _controller.deleteSession(sessionId);
                },
                child: AppText('Delete'.tr,
                  color: Colors.red,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
          ),
    );
  }

  void _confirmStop(int sessionId) {
    showDialog(
      context: context,
      builder:
          (context) => AlertDialog(
            title: AppText('Stop Live Session?'.tr,
              fontWeight: FontWeight.w700,
              fontSize: 18,
            ),
            content: AppText('Are you sure you want to stop this live session? This will complete the session.'.tr,
            ),
            actions: [
              TextButton(
                onPressed: () => Get.back(),
                child: AppText('Cancel'.tr, color: Colors.grey),
              ),
              TextButton(
                onPressed: () {
                  Get.back();
                  _controller.stopSession(sessionId);
                },
                child: AppText('Stop'.tr,
                  color: Colors.red,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
          ),
    );
  }

  Widget _buildEmptyState(String message) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Iconsax.video_slash_copy, size: 64, color: Colors.grey.shade200),
          const SizedBox(height: 16),
          AppText(
            message,
            fontSize: 14,
            color: Colors.grey.shade400,
            fontWeight: FontWeight.w500,
          ),
        ],
      ),
    );
  }
}
