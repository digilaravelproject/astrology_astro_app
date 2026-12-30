import 'package:get/get.dart';
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:astro_astrologer/core/services/storage/shared_prefs.dart';
import 'package:astro_astrologer/core/services/local_notification_service.dart';
import 'package:astro_astrologer/core/utils/custom_snackbar.dart';
import 'package:astro_astrologer/core/services/network/api_checker.dart';
import 'package:astro_astrologer/features/live/data/models/live_session_model.dart';
import 'package:astro_astrologer/features/live/domain/usecases/live_usecases.dart';
import 'package:astro_astrologer/routes/app_routes.dart';

class LiveSessionController extends GetxController {
  final GetLiveSessionsUseCase _getSessionsUseCase;
  final GetCurrentLiveSessionUseCase _getCurrentSessionUseCase;
  final GetLiveCommentsUseCase _getCommentsUseCase;

  LiveSessionController(
    this._getSessionsUseCase,
    this._getCurrentSessionUseCase,
    this._getCommentsUseCase,
  );

  final RxList<LiveSessionModel> upcomingSessions = <LiveSessionModel>[].obs;
  final RxList<LiveSessionModel> completedSessions = <LiveSessionModel>[].obs;
  final Rx<LiveSessionModel?> currentActiveSession = Rx<LiveSessionModel?>(null);
  final RxList<Map<String, dynamic>> comments = <Map<String, dynamic>>[].obs;
  
  final RxBool isLoading = false.obs;
  final RxBool isLoadingComments = false.obs;
  bool isRoomOpen = false;

  @override
  void onInit() {
    super.onInit();
    final isLoggedIn = SharedPrefs.getBool(AppConstants.isLoggedIn) ?? false;
    if (isLoggedIn) {
      getSessions();
      checkCurrentActiveSession(autoNavigate: false);
    }
  }

  void showLiveBubbleAndNotification(LiveSessionModel session) {
    if (Get.context != null) {
      LocalNotificationService.showOngoingLiveNotification(
        sessionId: session.id,
        title: 'Live Session in Progress'.tr,
        body: 'Ongoing session: ${session.title}',
        startedAtMillis: session.startedAt?.millisecondsSinceEpoch,
      );
    }
  }

  void stopLiveBubbleAndNotification(int sessionId) {
    LocalNotificationService.cancelOngoingLiveNotification(sessionId);
  }

  Future<void> checkCurrentActiveSession({bool autoNavigate = true}) async {
    try {
      final result = await _getCurrentSessionUseCase.call();
      if (result.isSuccess && result.body != null) {
        final bodyMap = result.body as Map<String, dynamic>;
        Map<String, dynamic>? sessionData;

        if (bodyMap.containsKey('id') && bodyMap['id'] != null) {
          sessionData = bodyMap;
        } else if (bodyMap['data'] is Map<String, dynamic>) {
          sessionData = bodyMap['data'];
        } else if (bodyMap['message'] is Map<String, dynamic>) {
          sessionData = bodyMap['message'];
        }

        if (sessionData != null && sessionData['status'] == 'ongoing') {
          final session = LiveSessionModel.fromJson(sessionData);
          currentActiveSession.value = session;
          print('[LIVE] Active ongoing session found: ${session.title}');
          showLiveBubbleAndNotification(session);

          if (autoNavigate && !isRoomOpen) {
            isRoomOpen = true;
            Get.toNamed(AppRoutes.liveRoomScreen, arguments: session)?.then((_) {
              isRoomOpen = false;
              // Re-sync with server instead of blindly clearing an ongoing session
              checkCurrentActiveSession(autoNavigate: false);
            });
          }
        } else {
          if (currentActiveSession.value != null) {
            stopLiveBubbleAndNotification(currentActiveSession.value!.id);
          }
          currentActiveSession.value = null;
          isRoomOpen = false;
        }
      } else {
        if (currentActiveSession.value != null) {
          stopLiveBubbleAndNotification(currentActiveSession.value!.id);
        }
        currentActiveSession.value = null;
        isRoomOpen = false;
      }
    } catch (e) {
      print('[LIVE] Exception in checkCurrentActiveSession: $e');
    }
  }

  Future<void> rejoinSession(LiveSessionModel session) async {
    if (isRoomOpen) return;
    final hasPerms = await AppPermissionService.ensureCameraAndMicPermissions(
      requireMic: true,
      cameraMessage: 'Please allow camera permission to rejoin live',
      micMessage: 'Please allow microphone permission to rejoin live',
    );
    if (!hasPerms.allGranted) return;

    currentActiveSession.value = session;
    showLiveBubbleAndNotification(session);
    isRoomOpen = true;
    Get.toNamed(
      AppRoutes.liveRoomScreen,
      arguments: session,
    )?.then((_) {
      isRoomOpen = false;
      checkCurrentActiveSession(autoNavigate: false);
    });
  }

  Future<void> getSessions() async {
    try {
      isLoading.value = true;
      print('[LIVE] Getting all sessions...');
      final result = await _getSessionsUseCase.call(filter: 'all');

      if (result.isSuccess) {
        List<LiveSessionModel> allUpcoming = [];
        List<LiveSessionModel> allCompleted = [];

        if (result.body is Map) {
          final bodyMap = result.body as Map<String, dynamic>;

          if (bodyMap.containsKey('upcoming') ||
              bodyMap.containsKey('completed')) {
            if (bodyMap['upcoming'] is Map &&
                bodyMap['upcoming']['data'] is List) {
              final List<dynamic> upcomingData = bodyMap['upcoming']['data'];
              allUpcoming =
                  upcomingData
                      .map((json) => LiveSessionModel.fromJson(json))
                      .toList();
            }
            if (bodyMap['completed'] is Map &&
                bodyMap['completed']['data'] is List) {
              final List<dynamic> completedData = bodyMap['completed']['data'];
              allCompleted =
                  completedData
                      .map((json) => LiveSessionModel.fromJson(json))
                      .toList();
            }
          } else if (bodyMap['data'] is List) {
            final List<dynamic> data = bodyMap['data'];
            final all =
                data.map((json) => LiveSessionModel.fromJson(json)).toList();
            _splitSessions(all, allUpcoming, allCompleted);
          }
        } else if (result.body is List) {
          final List<dynamic> data = result.body;
          final all =
              data.map((json) => LiveSessionModel.fromJson(json)).toList();
          _splitSessions(all, allUpcoming, allCompleted);
        }

        upcomingSessions.value = allUpcoming;
        completedSessions.value = allCompleted;

        upcomingSessions.sort((a, b) {
          if (a.status == 'ongoing' && b.status != 'ongoing') return -1;
          if (b.status == 'ongoing' && a.status != 'ongoing') return 1;
          return a.scheduledAt.compareTo(b.scheduledAt);
        });
        completedSessions.sort(
          (a, b) => b.scheduledAt.compareTo(a.scheduledAt),
        );

        print(
          '[LIVE] Loaded ${upcomingSessions.length} upcoming and ${completedSessions.length} completed sessions',
        );
      } else {
        ApiChecker.handleResponse(result);
      }
    } catch (e) {
      print('[LIVE] Exception in getSessions: $e');
      CustomSnackBar.showError('Something went wrong: $e');
    } finally {
      isLoading.value = false;
    }
  }

  void _splitSessions(
    List<LiveSessionModel> all,
    List<LiveSessionModel> upcoming,
    List<LiveSessionModel> completed,
  ) {
    for (var session in all) {
      if (session.status == 'completed') {
        completed.add(session);
      } else {
        upcoming.add(session);
      }
    }
  }

  Future<void> fetchComments(int sessionId) async {
    try {
      isLoadingComments.value = true;
      final result = await _getCommentsUseCase.call(sessionId);
      if (result.isSuccess && result.body != null) {
        final List<dynamic> data;
        if (result.body is List) {
          data = result.body;
        } else if (result.body is Map) {
          final dynamic rawData = result.body['data'];
          if (rawData is List) {
            data = rawData;
          } else if (rawData is Map && rawData['data'] is List) {
            data = rawData['data'];
          } else {
            data = [];
          }
        } else {
          data = [];
        }
        comments.value = List<Map<String, dynamic>>.from(data);
      }
    } catch (e) {
      print('[LIVE] Error fetching comments: $e');
    } finally {
      isLoadingComments.value = false;
    }
  }
}
