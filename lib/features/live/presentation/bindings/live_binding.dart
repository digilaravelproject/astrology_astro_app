import 'package:get/get.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/features/live/data/datasources/live_remote_data_source.dart';
import 'package:astro_astrologer/features/live/data/repositories/live_repository_impl.dart';
import 'package:astro_astrologer/features/live/domain/repositories/live_repository.dart';
import 'package:astro_astrologer/features/live/domain/usecases/live_usecases.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_controller.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_session_controller.dart';
import 'package:astro_astrologer/features/live/presentation/controllers/live_broadcast_controller.dart';

class LiveBinding extends Bindings {
  @override
  void dependencies() {
    // Data Source
    Get.lazyPut<LiveRemoteDataSource>(
      () => LiveRemoteDataSource(Get.find<ApiClient>()),
      fenix: true,
    );

    // Repository
    Get.lazyPut<LiveRepository>(
      () => LiveRepositoryImpl(Get.find<LiveRemoteDataSource>()),
      fenix: true,
    );

    // Use Cases
    Get.lazyPut<GetLiveSessionsUseCase>(
      () => GetLiveSessionsUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<GetCurrentLiveSessionUseCase>(
      () => GetCurrentLiveSessionUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<CreateLiveSessionUseCase>(
      () => CreateLiveSessionUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<DeleteLiveSessionUseCase>(
      () => DeleteLiveSessionUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<StartLiveSessionUseCase>(
      () => StartLiveSessionUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<StopLiveSessionUseCase>(
      () => StopLiveSessionUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<UpdateLiveSessionUseCase>(
      () => UpdateLiveSessionUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<StartBroadcastUseCase>(
      () => StartBroadcastUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<StopBroadcastUseCase>(
      () => StopBroadcastUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );
    Get.lazyPut<GetLiveCommentsUseCase>(
      () => GetLiveCommentsUseCase(Get.find<LiveRepository>()),
      fenix: true,
    );

    // Sub-Controllers
    Get.lazyPut<LiveSessionController>(
      () => LiveSessionController(
        Get.find<GetLiveSessionsUseCase>(),
        Get.find<GetCurrentLiveSessionUseCase>(),
        Get.find<GetLiveCommentsUseCase>(),
      ),
      fenix: true,
    );

    Get.lazyPut<LiveBroadcastController>(
      () => LiveBroadcastController(
        Get.find<CreateLiveSessionUseCase>(),
        Get.find<DeleteLiveSessionUseCase>(),
        Get.find<StartLiveSessionUseCase>(),
        Get.find<StopLiveSessionUseCase>(),
        Get.find<UpdateLiveSessionUseCase>(),
        Get.find<StartBroadcastUseCase>(),
        Get.find<StopBroadcastUseCase>(),
      ),
      fenix: true,
    );

    // Orchestrator
    Get.lazyPut<LiveController>(
      () => LiveController(),
      fenix: true,
    );
  }
}
