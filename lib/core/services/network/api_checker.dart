import 'dart:ui';

import 'package:dio/dio.dart';
import 'package:astro_astrologer/core/services/storage/token_manger.dart';
import 'package:get/get.dart' as getx;
import 'package:astro_astrologer/routes/route_helper.dart';
import 'package:astro_astrologer/core/constants/app_constants.dart';
import 'package:astro_astrologer/core/utils/custom_snackbar.dart';
import 'package:astro_astrologer/core/utils/logger.dart';
import 'package:astro_astrologer/core/services/storage/shared_prefs.dart';
import 'response_model.dart';
import 'package:astro_astrologer/core/widgets/error_screen.dart';
import 'package:astro_astrologer/core/services/fcm_notification_service.dart' as astro_fcm;
import 'package:astro_astrologer/core/services/websocket/websocket_service.dart' as astro_ws;
import 'package:astro_astrologer/core/services/network/api_client.dart';

class ApiChecker {
  /// Centralized method to handle ResponseModel and show Snackbars
  static void handleResponse(
    ResponseModel response, {
    bool showSuccess = false,
    bool showError = true,
  }) {
    if (response.isSuccess) {
      if (showSuccess) {
        CustomSnackBar.showSuccess(response.message);
      }
    } else {
      if (showError) {
        if (response.errors != null && response.errors!.isNotEmpty) {
          CustomSnackBar.showError(
            response.errors!.first.message ?? response.message,
            isApiError: true,
          );
        } else {
          CustomSnackBar.showError(response.message, isApiError: true);
        }
      }
    }
  }

  static Response checkResponse(Response response, {bool showToaster = false}) {
    switch (response.statusCode) {
      case 200:
      case 201:
        if (response.data is Map && response.data.containsKey('auth')) {
          return response;
        }
        final res =
            (response.data['res'] ?? response.data['status'])
                ?.toString()
                .toLowerCase();
        final isSuccessBool = response.data['success'] == true;
        Logger.d(
          'ApiChecker: checkResponse 200, res/status: $res, success: $isSuccessBool',
        );
        if (res == 'success' || isSuccessBool) {
          return response;
        } else {
          Logger.d('ApiChecker: 200 case but not success, throwing exception');
          final errorMessage =
              response.data['msg'] ??
              response.data['message'] ??
              'Something went wrong';
          throw DioException(
            requestOptions: response.requestOptions,
            response: response,
            type: DioExceptionType.badResponse,
            error: errorMessage,
          );
        }
      case 401:
        _logout();
        final errorMessage = response.data is Map ? (response.data['msg'] ?? response.data['message'] ?? 'Unauthorized') : 'Unauthorized';
        throw DioException(
          requestOptions: response.requestOptions,
          response: response,
          type: DioExceptionType.badResponse,
          error: errorMessage,
        );
      case 403:
        throw DioException(
          requestOptions: response.requestOptions,
          response: response,
          type: DioExceptionType.badResponse,
          error: 'Forbidden',
        );
      case 404:
        throw DioException(
          requestOptions: response.requestOptions,
          response: response,
          type: DioExceptionType.badResponse,
          error: 'Not Found',
        );
      case 422:
        throw DioException(
          requestOptions: response.requestOptions,
          response: response,
          type: DioExceptionType.badResponse,
          error: 'Validation Error',
        );
      case 500:
        throw DioException(
          requestOptions: response.requestOptions,
          response: response,
          type: DioExceptionType.badResponse,
          error: 'Server Error',
        );
      default:
        throw DioException(
          requestOptions: response.requestOptions,
          response: response,
          type: DioExceptionType.badResponse,
          error: 'Something went wrong',
        );
    }
  }

  static ResponseModel handleError(
    dynamic error, {
    bool showErrorScreen = false,
    bool showToaster = true,
  }) {
    final responseModel = _processError(
      error,
      showErrorScreen: showErrorScreen,
    );
    if (!showErrorScreen && showToaster) {
      final isLimitError =
          responseModel.message.toLowerCase().contains('limit') ||
          (responseModel.errors != null &&
              responseModel.errors!.isNotEmpty &&
              responseModel.errors!.first.message
                  .toString()
                  .toLowerCase()
                  .contains('limit'));
      handleResponse(
        responseModel,
        showSuccess: false,
        showError: !isLimitError,
      );
    }
    return responseModel;
  }

  static ResponseModel _processError(
    dynamic error, {
    bool showErrorScreen = false,
  }) {
    if (error is DioException) {
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
          if (showErrorScreen) {
            _showErrorScreen(
              title: 'Connection Timeout',
              message: 'The connection has timed out. Please try again.',
            );
          }
          return const ResponseModel(
            isSuccess: false,
            message: 'Connection timeout',
            statusCode: 408,
          );

        case DioExceptionType.sendTimeout:
          if (showErrorScreen) {
            _showErrorScreen(
              title: 'Send Timeout',
              message: 'Request sending timed out. Please try again.',
            );
          }
          return const ResponseModel(
            isSuccess: false,
            message: 'Send timeout',
            statusCode: 408,
          );

        case DioExceptionType.receiveTimeout:
          if (showErrorScreen) {
            _showErrorScreen(
              title: 'Receive Timeout',
              message: 'Server response timed out. Please try again.',
            );
          }
          return const ResponseModel(
            isSuccess: false,
            message: 'Receive timeout',
            statusCode: 408,
          );

        case DioExceptionType.badCertificate:
          if (showErrorScreen) {
            _showErrorScreen(
              title: 'Security Error',
              message:
                  'There was a security certificate error. Please try again.',
            );
          }
          return const ResponseModel(
            isSuccess: false,
            message: 'Bad certificate',
            statusCode: 495,
          );

        case DioExceptionType.badResponse:
          if (error.response?.statusCode == 401) {
            _logout();
            final errorMessage = error.response?.data is Map ? (error.response?.data['msg'] ?? error.response?.data['message'] ?? 'Unauthorized') : 'Unauthorized';
            return ResponseModel(
              isSuccess: false,
              message: errorMessage,
              statusCode: 401,
            );
          }

          if (error.response?.data != null) {
            try {
              final responseModel = ResponseModel.fromJson(
                error.response!.data,
                statusCode: error.response!.statusCode,
              );

              if (showErrorScreen) {
                _showErrorScreen(
                  title: 'Error',
                  message:
                      responseModel.errors != null &&
                              responseModel.errors!.isNotEmpty
                          ? responseModel.errors!.first.message ??
                              responseModel.message
                          : responseModel.message,
                );
              }

              return responseModel;
            } catch (e) {
              if (showErrorScreen) {
                _showErrorScreen(
                  title: 'Error',
                  message: 'Something went wrong. Please try again.',
                );
              }
              return ResponseModel(
                isSuccess: false,
                message: 'Something went wrong',
                statusCode: error.response?.statusCode,
              );
            }
          } else {
            if (showErrorScreen) {
              _showErrorScreen(
                title: 'Bad Response',
                message: 'Received an invalid response from server.',
              );
            }
            return ResponseModel(
              isSuccess: false,
              message: 'Bad response',
              statusCode: error.response?.statusCode,
            );
          }

        case DioExceptionType.cancel:
          if (showErrorScreen) {
            _showErrorScreen(
              title: 'Request Cancelled',
              message: 'The request was cancelled.',
            );
          }
          return const ResponseModel(
            isSuccess: false,
            message: 'Request cancelled',
            statusCode: 499,
          );

        case DioExceptionType.connectionError:
          return const ResponseModel(
            isSuccess: false,
            message: 'No internet connection',
          );

        default:
          if (showErrorScreen) {
            _showErrorScreen(
              title: 'Unknown Error',
              message: 'An unexpected error occurred. Please try again.',
            );
          }
          return const ResponseModel(
            isSuccess: false,
            message: 'Something went wrong',
            statusCode: 500,
          );
      }
    } else {
      Logger.e('Error: $error');
      if (showErrorScreen) {
        _showErrorScreen(
          title: 'Error',
          message: 'Something went wrong. Please try again.',
        );
      }
    }

    return const ResponseModel(
      isSuccess: false,
      message: 'Something went wrong',
      statusCode: 500,
    );
  }

  static ResponseModel checkApi(Response response, {bool showToaster = false}) {
    final statusCode = response.statusCode ?? 500;

    if (statusCode == 401) {
      final errorMessage = response.data is Map ? (response.data['msg'] ?? response.data['message'] ?? 'Session expired. Please login again.') : 'Session expired. Please login again.';
      if (showToaster && !isLoggingOut) {
        CustomSnackBar.showError(
          errorMessage,
          isApiError: true,
        );
      }
      _logout();
      return ResponseModel(
        isSuccess: false,
        message: errorMessage,
        statusCode: 401,
      );
    }

    if (statusCode != 200) {
      if (response.data != null) {
        try {
          final responseModel = ResponseModel.fromJson(
            response.data,
            statusCode: statusCode,
          );

          if (showToaster && !isLoggingOut) {
            if (responseModel.errors != null &&
                responseModel.errors!.isNotEmpty) {
              CustomSnackBar.showError(
                responseModel.errors!.first.message ?? 'Something went wrong',
              );
            } else {
              CustomSnackBar.showError(responseModel.message, isApiError: true);
            }
          }

          return responseModel;
        } catch (e) {
          if (showToaster && !isLoggingOut) {
            CustomSnackBar.showError('Something went wrong', isApiError: true);
          }
          return ResponseModel(
            isSuccess: false,
            message: 'Something went wrong',
            statusCode: statusCode,
          );
        }
      } else {
        if (showToaster && !isLoggingOut) {
          CustomSnackBar.showError('Something went wrong', isApiError: true);
        }
        return ResponseModel(
          isSuccess: false,
          message: 'Something went wrong',
          statusCode: statusCode,
        );
      }
    }

    final isSuccessBool =
        response.data is Map && response.data['success'] == true;
    final result =
        response.data is Map &&
                ((response.data['res'] ?? response.data['status'])
                            ?.toString()
                            .toLowerCase() ==
                        'success' ||
                    isSuccessBool ||
                    response.data.containsKey('auth'))
            ? ResponseModel.fromJson(response.data, statusCode: statusCode)
            : ResponseModel(
              isSuccess: false,
              message:
                  response.data is Map
                      ? (response.data['msg']?.toString() ??
                          response.data['message']?.toString() ??
                          'Something went wrong')
                      : 'Something went wrong',
              body: response.data is Map ? response.data['data'] : null,
              statusCode: statusCode,
            );

    if (showToaster) {
      handleResponse(result, showSuccess: true, showError: true);
    }

    return result;
  }

  static void _showErrorScreen({
    required String title,
    required String message,
    VoidCallback? onRetry,
  }) {
    getx.Get.to(
      () => ErrorScreen(
        title: title,
        message: message,
        onRetry: onRetry ?? () => getx.Get.back(),
        showBackButton: true,
      ),
    );
  }

  static bool isLoggingOut = false;

  static void _logout() async {
    if (isLoggingOut) return;
    
    // Prevent logout loop and navigation if already on Login or OTP screens
    final currentRoute = getx.Get.currentRoute;
    if (currentRoute == RouteHelper.getLoginRoute() || currentRoute == RouteHelper.getOtpRoute()) {
      return;
    }

    isLoggingOut = true;

    try {
      if (getx.Get.isRegistered<astro_fcm.FCMNotificationService>()) {
        await astro_fcm.FCMNotificationService.removeDeviceToken();
      } else {
        // Since FCMNotificationService uses static methods
        await astro_fcm.FCMNotificationService.removeDeviceToken();
      }
    } catch (_) {}

    try {
      if (getx.Get.isRegistered<astro_ws.WebSocketService>()) {
        getx.Get.find<astro_ws.WebSocketService>().disconnect();
      }
    } catch (_) {}

    try {
      if (getx.Get.isRegistered<ApiClient>()) {
        await getx.Get.find<ApiClient>().clearCache();
      }
    } catch (_) {}

    await SharedPrefs.clear();
    SharedPrefs.setBool(AppConstants.isLoggedIn, false);
    TokenManager.clearToken();
    if (getx.Get.currentRoute != RouteHelper.getLoginRoute()) {
      getx.Get.offAllNamed(RouteHelper.getLoginRoute());
    }

    Future.delayed(const Duration(seconds: 2), () {
      isLoggingOut = false;
    });
  }
}
