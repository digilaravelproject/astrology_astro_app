import 'dart:io';
import 'dart:convert';
import 'package:dio/dio.dart' hide FormData, MultipartFile;
import 'package:dio/dio.dart' as dio;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:file_picker/file_picker.dart';
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:flutter/foundation.dart';
import 'package:http_parser/http_parser.dart';
import 'package:path/path.dart';
import 'package:get/get.dart';
import 'package:astro_astrologer/core/utils/logger.dart';
import 'package:astro_astrologer/core/services/storage/token_manger.dart';
import 'api_checker.dart';
import 'multipart.dart';
import 'package:path_provider/path_provider.dart';
import 'package:dio_cache_interceptor/dio_cache_interceptor.dart';
import 'package:dio_cache_interceptor_hive_store/dio_cache_interceptor_hive_store.dart';
import 'network_info.dart';
import 'package:astro_astrologer/core/widgets/no_internet_screen.dart';
import 'response_model.dart';

class ApiClient {
  final Dio _dio;

  ApiClient() : _dio = Dio() {
    _initializeDio();
  }

  void _initializeDio() {
    _dio.options = BaseOptions(
      baseUrl: AppConstants.baseUrl,
      connectTimeout: const Duration(seconds: 60),
      receiveTimeout: const Duration(seconds: 60),
      contentType: 'application/json',
      headers: {
        'Accept': 'application/json',
        'Accept-Encoding': 'gzip, deflate, br',
      },
      validateStatus: (status) => status == null ? false : status < 500,
    );

    // Initialize Cache Interceptor
    _initCacheInterceptor();

    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          String token = '';
          if (options.headers['no_auth'] == true) {
            options.headers.remove('no_auth');
          } else {
            token = await TokenManager.getToken() ?? "";
            if (token.isNotEmpty) {
              options.headers["Authorization"] = "Bearer $token";
            }
          }
          if (ApiChecker.isLoggingOut) {
            return handler.reject(
              dio.DioException(
                requestOptions: options,
                error: 'Unauthorized/Logging Out',
                type: dio.DioExceptionType.cancel,
              ),
            );
          }

          if (options.data is! dio.FormData) {
            options.headers["Content-Type"] = "application/json";
          }
          options.headers["Accept"] = "application/json";

          if (options.path.contains('/live/')) {
            options.connectTimeout = const Duration(seconds: 60);
            options.receiveTimeout = const Duration(seconds: 90);
            Logger.d(
              '|⏱️ Timeouts increased to 60s/90s for live session endpoint: ${options.path}',
            );
          }

          // Detailed request logging
          Logger.d('━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━');
          Logger.d('|🌐 API REQUEST');
          Logger.d('|📍 URL: ${options.baseUrl}${options.path}');
          Logger.d('|🔧 Method: ${options.method}');
          Logger.d(
            '|🔑 Token: ${token.isNotEmpty ? "${token.substring(0, token.length > 20 ? 20 : token.length)}..." : "No Token"}',
          );
          Logger.d('|📋 Headers: ${options.headers}');
          if (options.queryParameters.isNotEmpty) {
            Logger.d('|🔍 Query Parameters: ${options.queryParameters}');
          }
          if (options.data != null) {
            Logger.d('|📦 Body: ${options.data}');
          }

          return handler.next(options);
        },
        onResponse: (response, handler) {
          // Detailed response logging
          Logger.d('|✅ API RESPONSE');
          Logger.d(
            '|📍 URL: ${response.requestOptions.baseUrl}${response.requestOptions.path}',
          );
          Logger.d('|📊 Status Code: ${response.statusCode}');
          Logger.d('|📨 Response: ${response.data}');
          Logger.d('━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━');

          return handler.next(response);
        },
        onError: (error, handler) async {
          // Detailed error logging
          Logger.e('|❌ API ERROR');
          Logger.e(
            '|📍 URL: ${error.requestOptions.baseUrl}${error.requestOptions.path}',
          );
          Logger.e('|🔧 Method: ${error.requestOptions.method}');
          Logger.e('|⚠️ Error Type: ${error.type}');
          Logger.e('|💬 Error Message: ${error.message}');
          if (error.response != null) {
            Logger.e('|📊 Status Code: ${error.response?.statusCode}');
            Logger.e('|📨 Response: ${error.response?.data}');
          }
          Logger.e('━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━');

          // Retry logic for connection timeout or transient network error (up to 2 retries)
          final opts = error.requestOptions;
          final currentRetry = (opts.extra['retry_count'] as int?) ?? 0;
          if ((error.type == DioExceptionType.connectionTimeout ||
                  error.type == DioExceptionType.sendTimeout ||
                  error.type == DioExceptionType.connectionError) &&
              currentRetry < 2) {
            opts.extra['retry_count'] = currentRetry + 1;
            Logger.d(
              '🔄 Retrying API Request (${currentRetry + 1}/2): ${opts.path}',
            );
            try {
              final response = await _dio.fetch(opts);
              return handler.resolve(response);
            } catch (retryError) {
              if (retryError is DioException) {
                return handler.next(retryError);
              }
            }
          }

          return handler.next(error);
        },
      ),
    );
  }

  Future<void> _initCacheInterceptor() async {
    try {
      final dir = await getTemporaryDirectory();
      final cacheOptions = CacheOptions(
        store: HiveCacheStore(dir.path),
        policy: CachePolicy.request,
        maxStale: const Duration(seconds: 30), // Cache valid for 30 seconds
        priority: CachePriority.normal,
        allowPostMethod: false,
      );
      _dio.interceptors.add(DioCacheInterceptor(options: cacheOptions));
      Logger.d('|💾 DioCacheInterceptor successfully initialized');
    } catch (e) {
      Logger.e('|❌ Failed to initialize DioCacheInterceptor: $e');
    }
  }

  Future<bool> _checkInternetConnection({bool showDialog = false}) async {
    final isConnected = await NetworkInfo.checkConnectivity();
    if (!isConnected && showDialog) {
      Get.to(() => const NoInternetScreen());
    }
    return isConnected;
  }

  Future<void> clearCache() async {
    try {
      final dir = await getTemporaryDirectory();
      await HiveCacheStore(dir.path).clean();

      final prefs = await SharedPreferences.getInstance();
      final keys = prefs.getKeys();
      for (String key in keys) {
        if (key.startsWith('silent_cache_')) {
          await prefs.remove(key);
        }
      }
      Logger.i('|🗑️ Cache cleared successfully');
    } catch (e) {
      Logger.e('|❌ Failed to clear cache: $e');
    }
  }

  Future<ResponseModel> get(
    String path, {
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    ProgressCallback? onReceiveProgress,
    Function(ResponseModel)? onCacheData,
    bool handleError = AppConstants.handleError,
    bool showToaster = AppConstants.showToaster,
    bool showErrorScreen = AppConstants.isHandleErrorScreen,
    bool showInternetScreen = AppConstants.isHandleInternetScreen,
  }) async {
    if (showInternetScreen &&
        !(await _checkInternetConnection(showDialog: showInternetScreen))) {
      return const ResponseModel(
        isSuccess: false,
        message: 'No internet connection',
      );
    }

    String cacheKey = 'silent_cache_$path';
    if (queryParameters != null) {
      cacheKey += '_${jsonEncode(queryParameters)}';
    }

    if (onCacheData != null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final cachedString = prefs.getString(cacheKey);
        if (cachedString != null) {
          final json = jsonDecode(cachedString);
          onCacheData(ResponseModel.fromJson(json, statusCode: 200));
        }
      } catch (e) {
        Logger.e('|❌ Failed to read manual cache: $e');
      }

      // Force API to bypass the 30s DioCacheInterceptor and fetch fresh data
      options = CacheOptions(store: MemCacheStore(), policy: CachePolicy.refreshForceCache).toOptions().copyWith(
        headers: options?.headers,
        sendTimeout: options?.sendTimeout,
        receiveTimeout: options?.receiveTimeout,
        extra: options?.extra,
      );
    }

    int maxRetries = 3;
    List<int> backoffs = [1, 2, 4];

    for (int attempt = 0; attempt <= maxRetries; attempt++) {
      try {
        final response = await _dio.get(
          path,
          queryParameters: queryParameters,
          options: options,
          cancelToken: cancelToken,
          onReceiveProgress: onReceiveProgress,
        );

        if (handleError) {
          final result = ApiChecker.checkResponse(
            response,
            showToaster: showToaster,
          );
          return ResponseModel.fromJson(
            result.data,
            statusCode: result.statusCode,
          );
        } else {
          return ApiChecker.checkApi(response, showToaster: showToaster);
        }
      } catch (e) {
        final isLastAttempt = attempt == maxRetries;

        bool is429 = false;
        bool is401 = false;
        bool isCancel = false;
        if (e is dio.DioException) {
          if (e.response?.statusCode == 429) is429 = true;
          if (e.response?.statusCode == 401) is401 = true;
          if (e.type == dio.DioExceptionType.cancel) isCancel = true;
        }

        if (isLastAttempt || is401 || isCancel) {
          if (!is401 && !isCancel) {
            Logger.e('|❌ Max retries reached for GET: $path. Error: $e');
          }
          return ApiChecker.handleError(
            e,
            showErrorScreen: showErrorScreen,
            showToaster: showToaster,
          );
        }

        int sleepSec = is429 && path.contains('/watch') ? 5 : backoffs[attempt];
        Logger.w(
          '|⚠️ GET request to $path failed (Attempt ${attempt + 1}/$maxRetries). Retrying in ${sleepSec}s... Error: $e',
        );
        await Future.delayed(Duration(seconds: sleepSec));
      }
    }
    return const ResponseModel(
      isSuccess: false,
      message: 'Failed after retries',
    );
  }

  Future<ResponseModel> post(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
    bool handleError = AppConstants.handleError,
    bool showToaster = AppConstants.showToaster,
    bool showErrorScreen = AppConstants.isHandleErrorScreen,
    bool showInternetScreen = AppConstants.isHandleInternetScreen,
    int maxRetries = 3,
  }) async {
    if (showInternetScreen &&
        !(await _checkInternetConnection(showDialog: showInternetScreen))) {
      return const ResponseModel(
        isSuccess: false,
        message: 'No internet connection',
      );
    }

    List<int> backoffs = [1, 2, 4];

    for (int attempt = 0; attempt <= maxRetries; attempt++) {
      try {
        final response = await _dio.post(
          path,
          data: data,
          queryParameters: queryParameters,
          options: options,
          cancelToken: cancelToken,
          onSendProgress: onSendProgress,
          onReceiveProgress: onReceiveProgress,
        );

        if (handleError) {
          final result = ApiChecker.checkResponse(
            response,
            showToaster: showToaster,
          );
          return ResponseModel.fromJson(
            result.data,
            statusCode: result.statusCode,
          );
        } else {
          return ApiChecker.checkApi(response, showToaster: showToaster);
        }
      } catch (e) {
        final isLastAttempt = attempt == maxRetries;

        bool is429 = false;
        bool is401 = false;
        bool isCancel = false;
        bool isClientError = false;
        if (e is dio.DioException) {
          final statusCode = e.response?.statusCode ?? 0;
          if (statusCode == 429) is429 = true;
          if (statusCode == 401) is401 = true;
          if (statusCode >= 400 && statusCode < 500) isClientError = true;
          if (e.type == dio.DioExceptionType.cancel) isCancel = true;
        }

        if (isLastAttempt || is401 || isCancel || (isClientError && !(is429 && path.contains('/watch')))) {
          if (!is401 && !isCancel && !isClientError) {
            Logger.e('|❌ Max retries reached for POST: $path. Error: $e');
          }
          return ApiChecker.handleError(
            e,
            showErrorScreen: showErrorScreen,
            showToaster: showToaster,
          );
        }

        int sleepSec = is429 && path.contains('/watch') ? 5 : backoffs[attempt];
        Logger.w(
          '|⚠️ POST request to $path failed (Attempt ${attempt + 1}/$maxRetries). Retrying in ${sleepSec}s... Error: $e',
        );
        await Future.delayed(Duration(seconds: sleepSec));
      }
    }
    return const ResponseModel(
      isSuccess: false,
      message: 'Failed after retries',
    );
  }

  Future<ResponseModel> postMultipartData(
    String path,
    Map<String, String> body,
    List<MultipartBody> multipartBody,
    List<MultipartDocument> otherFile, {
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
    bool fromChat = false,
    bool handleError = AppConstants.handleError,
    bool showToaster = AppConstants.showToaster,
    bool showErrorScreen = AppConstants.isHandleErrorScreen,
    bool showInternetScreen = AppConstants.isHandleInternetScreen,
  }) async {
    if (showInternetScreen &&
        !(await _checkInternetConnection(showDialog: showInternetScreen))) {
      return const ResponseModel(
        isSuccess: false,
        message: 'No internet connection',
      );
    }

    try {
      Logger.d('ApiClient() => POST Multipart request: $path');

      dio.FormData formData = dio.FormData();

      body.forEach((key, value) {
        formData.fields.add(MapEntry(key, value));
      });

      for (MultipartBody multipart in multipartBody) {
        if (multipart.file != null) {
          if (kIsWeb) {
            List<int> bytes = await multipart.file!.readAsBytes();
            formData.files.add(
              MapEntry(
                multipart.key,
                dio.MultipartFile.fromBytes(
                  bytes,
                  filename: basename(multipart.file!.path),
                  contentType: MediaType('image', 'jpg'),
                ),
              ),
            );
          } else {
            File file = File(multipart.file!.path);
            formData.files.add(
              MapEntry(
                multipart.key,
                await dio.MultipartFile.fromFile(
                  file.path,
                  filename: basename(file.path),
                ),
              ),
            );
          }
        }
      }

      if (otherFile.isNotEmpty) {
        for (MultipartDocument file in otherFile) {
          if (kIsWeb) {
            if (fromChat) {
              PlatformFile platformFile = file.file!.files.first;
              formData.files.add(
                MapEntry(
                  'image[]',
                  dio.MultipartFile.fromBytes(
                    platformFile.bytes!,
                    filename: platformFile.name,
                  ),
                ),
              );
            } else {
              var fileBytes = file.file!.files.first.bytes!;
              formData.files.add(
                MapEntry(
                  file.key,
                  dio.MultipartFile.fromBytes(
                    fileBytes,
                    filename: file.file!.files.first.name,
                  ),
                ),
              );
            }
          } else {
            File other = File(file.file!.files.single.path!);
            formData.files.add(
              MapEntry(
                file.key,
                await dio.MultipartFile.fromFile(
                  other.path,
                  filename: basename(other.path),
                ),
              ),
            );
          }
        }
      }

      final response = await _dio.post(
        path,
        data: formData,
        queryParameters: queryParameters,
        options: options,
        cancelToken: cancelToken,
        onSendProgress: onSendProgress,
        onReceiveProgress: onReceiveProgress,
      );

      Logger.d('ApiClient() => POST Multipart response: ${response.data}');

      if (handleError) {
        final result = ApiChecker.checkResponse(
          response,
          showToaster: showToaster,
        );
        return ResponseModel.fromJson(
          result.data,
          statusCode: result.statusCode,
        );
      } else {
        return ApiChecker.checkApi(response, showToaster: showToaster);
      }
    } catch (e) {
      Logger.e('ApiClient() => POST Multipart error: $e');
      return ApiChecker.handleError(e, showErrorScreen: showErrorScreen);
    }
  }

  Future<ResponseModel> put(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
    bool handleError = AppConstants.handleError,
    bool showToaster = AppConstants.showToaster,
    bool showErrorScreen = AppConstants.isHandleErrorScreen,
    bool showInternetScreen = AppConstants.isHandleInternetScreen,
  }) async {
    if (showInternetScreen &&
        !(await _checkInternetConnection(showDialog: showInternetScreen))) {
      return const ResponseModel(
        isSuccess: false,
        message: 'No internet connection',
      );
    }

    try {
      Logger.d('ApiClient() => PUT request: $path, data: $data');
      final response = await _dio.put(
        path,
        data: data,
        queryParameters: queryParameters,
        options: options,
        cancelToken: cancelToken,
        onSendProgress: onSendProgress,
        onReceiveProgress: onReceiveProgress,
      );
      Logger.d('ApiClient() => PUT response: ${response.data}');

      if (handleError) {
        final result = ApiChecker.checkResponse(
          response,
          showToaster: showToaster,
        );
        return ResponseModel.fromJson(
          result.data,
          statusCode: result.statusCode,
        );
      } else {
        return ApiChecker.checkApi(response, showToaster: showToaster);
      }
    } catch (e) {
      Logger.e('ApiClient() => PUT error: $e');
      return ApiChecker.handleError(e, showErrorScreen: showErrorScreen);
    }
  }

  Future<ResponseModel> delete(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    bool handleError = AppConstants.handleError,
    bool showToaster = AppConstants.showToaster,
    bool showErrorScreen = AppConstants.isHandleErrorScreen,
    bool showInternetScreen = AppConstants.isHandleInternetScreen,
  }) async {
    if (showInternetScreen &&
        !(await _checkInternetConnection(showDialog: showInternetScreen))) {
      return const ResponseModel(
        isSuccess: false,
        message: 'No internet connection',
      );
    }

    try {
      Logger.d('ApiClient() => DELETE request: $path');
      final response = await _dio.delete(
        path,
        data: data,
        queryParameters: queryParameters,
        options: options,
        cancelToken: cancelToken,
      );
      Logger.d('ApiClient() => DELETE response: ${response.data}');

      if (handleError) {
        final result = ApiChecker.checkResponse(
          response,
          showToaster: showToaster,
        );
        return ResponseModel.fromJson(
          result.data,
          statusCode: result.statusCode,
        );
      } else {
        return ApiChecker.checkApi(response, showToaster: showToaster);
      }
    } catch (e) {
      Logger.e('ApiClient() => DELETE error: $e');
      return ApiChecker.handleError(e, showErrorScreen: showErrorScreen);
    }
  }
}
