import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:astro_astrologer/core/services/network/response_model.dart';
import 'package:astro_astrologer/core/utils/custom_snackbar.dart';
import 'package:astro_astrologer/core/widgets/app_text.dart';
import 'package:astro_astrologer/features/auth/data/models/user_model.dart';
import 'package:astro_astrologer/routes/route_helper.dart';
import 'package:astro_astrologer/core/utils/logger.dart';
import 'package:astro_astrologer/features/auth/data/datasources/auth_service.dart';
import 'package:astro_astrologer/features/profile/model/other_details_model.dart';
import 'package:astro_astrologer/features/profile/model/skill_model.dart';
import 'package:astro_astrologer/core/services/websocket/websocket_service.dart';
import 'package:astro_astrologer/core/services/fcm_notification_service.dart';
import 'package:astro_astrologer/core/services/permissions/app_permission_service.dart';
import 'package:astro_astrologer/core/services/network/api_client.dart';
import 'package:astro_astrologer/features/auth/presentation/screens/pending_approval_screen.dart';

class AuthController extends GetxController {
  final LoginUseCase _loginUseCase;
  final RegisterUseCase _registerUseCase;
  final VerifyOtpUseCase _verifyOtpUseCase;
  final SendOtpUseCase _sendOtpUseCase;
  final LogoutUseCase _logoutUseCase;
  final CheckLoginStatusUseCase _checkLoginStatusUseCase;
  final GetUserInfoUseCase _getUserInfoUseCase;
  final AstrologerSignupUseCase _astrologerSignupUseCase;
  final ResendOtpUseCase _resendOtpUseCase;
  final UpdateProfilePhotoUseCase _updateProfilePhotoUseCase;
  final UpdateProfileUseCase _updateProfileUseCase;
  final GetProfileUseCase _getProfileUseCase;
  final DeleteAccountUseCase _deleteAccountUseCase;
  final ToggleOnlineUseCase _toggleOnlineUseCase;

  AuthController({
    required LoginUseCase loginUseCase,
    required RegisterUseCase registerUseCase,
    required VerifyOtpUseCase verifyOtpUseCase,
    required SendOtpUseCase sendOtpUseCase,
    required LogoutUseCase logoutUseCase,
    required CheckLoginStatusUseCase checkLoginStatusUseCase,
    required GetUserInfoUseCase getUserInfoUseCase,
    required AstrologerSignupUseCase astrologerSignupUseCase,
    required ResendOtpUseCase resendOtpUseCase,
    required UpdateProfilePhotoUseCase updateProfilePhotoUseCase,
    required UpdateProfileUseCase updateProfileUseCase,
    required GetProfileUseCase getProfileUseCase,
    required DeleteAccountUseCase deleteAccountUseCase,
    required ToggleOnlineUseCase toggleOnlineUseCase,
  }) : _loginUseCase = loginUseCase,
       _registerUseCase = registerUseCase,
       _verifyOtpUseCase = verifyOtpUseCase,
       _sendOtpUseCase = sendOtpUseCase,
       _logoutUseCase = logoutUseCase,
       _checkLoginStatusUseCase = checkLoginStatusUseCase,
       _getUserInfoUseCase = getUserInfoUseCase,
       _astrologerSignupUseCase = astrologerSignupUseCase,
       _resendOtpUseCase = resendOtpUseCase,
       _updateProfilePhotoUseCase = updateProfilePhotoUseCase,
       _getProfileUseCase = getProfileUseCase,
       _updateProfileUseCase = updateProfileUseCase,
       _deleteAccountUseCase = deleteAccountUseCase,
       _toggleOnlineUseCase = toggleOnlineUseCase;

  final isLoading = false.obs;
  final isSendingOtp =
      false.obs; // sirf OTP button ke liye — kabhi kabhi click nahi hota tha
  final isVerifyingOtp = false.obs;
  bool _hasVerifiedOtpSuccess = false;
  final loginError = ''.obs;
  final isAstrologerNotFound = false.obs;
  final otpError = ''.obs;
  final togglingServices = <String>{}.obs;
  final currentMobile = ''.obs;
  Rx<UserModel?> currentUser = Rx<UserModel?>(null);

  Timer? _resendTimer;
  final resendTimerSeconds = 0.obs;
  final canResendOtp = true.obs;

  Timer? _sendOtpCooldownTimer;
  final sendOtpCooldownSeconds = 0.obs;

  void startResendTimer([int seconds = 30]) {
    _resendTimer?.cancel();
    resendTimerSeconds.value = seconds;
    canResendOtp.value = false;
    _resendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (resendTimerSeconds.value > 0) {
        resendTimerSeconds.value--;
      } else {
        canResendOtp.value = true;
        timer.cancel();
      }
    });
  }

  void startSendOtpCooldown(int seconds) {
    _sendOtpCooldownTimer?.cancel();
    sendOtpCooldownSeconds.value = seconds;
    _sendOtpCooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (sendOtpCooldownSeconds.value > 0) {
        sendOtpCooldownSeconds.value--;
        if (sendOtpCooldownSeconds.value > 0) {
          loginError.value =
              'Please wait ${sendOtpCooldownSeconds.value} seconds before requesting a new OTP.';
        } else {
          loginError.value = '';
        }
      } else {
        timer.cancel();
      }
    });
  }

  int? _extractWaitSeconds(String message) {
    final match = RegExp(r'(\d+)\s*(?:second|sec|s)\b', caseSensitive: false)
        .firstMatch(message);
    if (match != null) {
      return int.tryParse(match.group(1) ?? '');
    }
    return null;
  }

  String _friendlyAuthError(String raw, {int? statusCode, int? waitSeconds}) {
    final cleaned = raw.replaceAll('Exception: ', '').trim();
    final lower = cleaned.toLowerCase();

    if (waitSeconds != null && waitSeconds > 0) {
      return 'Too many attempts. Please wait $waitSeconds seconds and try again.';
    }
    if (statusCode == 429 || lower.contains('too many')) {
      return 'Too many OTP requests. Please wait a moment and try again.';
    }
    if (lower.contains('no internet') || lower.contains('connection error') || lower.contains('socket')) {
      return 'No internet connection. Please check your network and try again.';
    }
    if (lower.contains('timeout') || statusCode == 408) {
      return 'The server is taking too long to respond. Please try again.';
    }
    if (lower.contains('failed after retries') || lower.contains('bad response') || lower.contains('dioexception')) {
      return 'We could not reach the server right now. Please try again.';
    }
    if (statusCode != null && statusCode >= 500) {
      return 'Something went wrong on our side. Please try again shortly.';
    }
    if (cleaned.isEmpty || lower == 'something went wrong') {
      return 'Unable to complete your request. Please try again.';
    }
    return cleaned;
  }

  String? _approvalStatusFromErrorCode(String? code) {
    switch (code) {
      case 'ACCOUNT_PENDING_APPROVAL':
      case 'ASTROLOGER_PENDING_APPROVAL':
        return 'pending';
      case 'ACCOUNT_REJECTED':
      case 'ASTROLOGER_REJECTED':
        return 'rejected';
      case 'ACCOUNT_SUSPENDED':
      case 'ASTROLOGER_SUSPENDED':
        return 'suspended';
      default:
        return null;
    }
  }

  void clearLoginError() {
    if (loginError.value.isNotEmpty) loginError.value = '';
    if (isAstrologerNotFound.value) isAstrologerNotFound.value = false;
  }

  final formKey = GlobalKey<FormState>();
  final nameController = TextEditingController();
  final mobileController = TextEditingController();
  final otpController = TextEditingController();
  final emailController = TextEditingController();
  final cityController = TextEditingController();
  final countryController = TextEditingController();

  @override
  void onInit() {
    super.onInit();
    checkLoginStatus();
    // Load last used mobile number for OTP screen
    final lastMobile = Get.find<AuthService>().getMobile();
    if (lastMobile != null && lastMobile.isNotEmpty) {
      currentMobile.value = lastMobile;
    }
  }

  @override
  void onClose() {
    _resendTimer?.cancel();
    _sendOtpCooldownTimer?.cancel();
    super.onClose();
  }

  Future<void> checkLoginStatus() async {
    final isLoggedIn = await _checkLoginStatusUseCase.execute();
    if (isLoggedIn) {
      final user = await _getUserInfoUseCase.execute();
      if (user != null) {
        currentUser.value = user;
        // Silent background refresh — isLoading touch nahi hoga
        _refreshProfileSilently(user.id);
      }
    }
  }

  /// Background profile refresh — login screen pe loading spinner nahi dikhega
  Future<void> _refreshProfileSilently(int id) async {
    try {
      final response = await _getProfileUseCase.execute(id);
      if (response.isSuccess && response.body != null) {
        final Map<String, dynamic> body =
            response.body is Map
                ? Map<String, dynamic>.from(response.body)
                : {};
        final Map<String, dynamic> data =
            body['data'] is Map
                ? Map<String, dynamic>.from(body['data'])
                : body;
        final userData = data['user'];
        if (userData != null) {
          UserModel user = UserModel.fromJson(userData);
          if (user.astrologer != null) {
            final otherData =
                user.astrologer?.otherDetails ??
                data['other_details'] ??
                data['other-details'];
            if (otherData != null) {
              final otherModel =
                  otherData is OtherDetailsModel
                      ? otherData
                      : OtherDetailsModel.fromJson(
                        otherData is Map
                            ? Map<String, dynamic>.from(otherData)
                            : {},
                      );
              user = user.copyWith(
                astrologer: user.astrologer!.copyWith(otherDetails: otherModel),
              );
            }
          }
          currentUser.value = user;
          await Get.find<AuthService>().saveUserInfo(user);
          Logger.d('AuthController: Silent profile refresh done.');
        }
      }
    } catch (e) {
      // Silent — user ko dikhane ki zaroorat nahi
      Logger.e('AuthController: _refreshProfileSilently error: $e');
    }
  }

  Future<void> signup() async {
    if (!formKey.currentState!.validate()) return;

    try {
      isLoading.value = true;
      final user = await _registerUseCase.execute(
        nameController.text.trim(),
        mobileController.text.trim(),
      );

      if (user != null) {
        currentUser.value = user;
        currentMobile.value = mobileController.text.trim();
        CustomSnackBar.showSuccess('OTP sent to your mobile number');
        Get.toNamed(RouteHelper.getOtpRoute());
      } else {
        CustomSnackBar.showError('Signup failed. Please try again.');
      }
    } catch (e) {
      CustomSnackBar.showError(e.toString());
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> astrologerSignup(Map<String, dynamic> data) async {
    try {
      isLoading.value = true;
      final response = await _astrologerSignupUseCase.execute(data);

      if (response.isSuccess) {
        UserModel? registeredUser;
        if (response.body is Map && response.body['user'] != null) {
          registeredUser = UserModel.fromJson(response.body['user']);
        }
        final status = registeredUser?.astrologer?.status.trim().toLowerCase() ?? 'pending';

        if (status != 'approved') {
          currentUser.value = null;
          await Get.find<AuthService>().clearUserInfo();
          Get.offAll(() => PendingApprovalScreen(
            status: status.isEmpty ? 'pending' : status,
          ));
          return;
        }

        CustomSnackBar.showSuccess(response.message);

        try {
          Get.find<WebSocketService>().connect();
          FCMNotificationService.registerDeviceToken(null);
        } catch (e) {
          print('WebSocket connect error: $e');
        }

        final hasPerms =
            await AppPermissionService.areStartupPermissionsGranted();
        Get.offAllNamed(
          hasPerms
              ? RouteHelper.getDashboardRoute()
              : RouteHelper.getPermissionRoute(),
        );
      } else {
        CustomSnackBar.showError(response.message);
      }
    } catch (e) {
      Logger.e('AuthController: astrologerSignup error: $e');
      CustomSnackBar.showError(e.toString());
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> login() async {
    if (!formKey.currentState!.validate()) return;

    try {
      isLoading.value = true;
      final user = await _loginUseCase.execute(mobileController.text.trim());

      if (user != null) {
        currentUser.value = user;
        final mobile = mobileController.text.trim();
        currentMobile.value = mobile;
        await Get.find<AuthService>().saveMobile(mobile);
        Get.toNamed(RouteHelper.getOtpRoute());
      }
    } catch (e) {
      CustomSnackBar.showError(e.toString());
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> sendOtp() async {
    if (isSendingOtp.value) return;
    if (sendOtpCooldownSeconds.value > 0) {
      loginError.value =
          'Please wait ${sendOtpCooldownSeconds.value} seconds before requesting a new OTP.';
      return;
    }

    final mobile = mobileController.text.trim();
    if (mobile.isEmpty) {
      loginError.value = 'Please enter mobile number';
      isAstrologerNotFound.value = false;
      return;
    }
    if (mobile.length != 10 || !RegExp(r'^[0-9]+$').hasMatch(mobile)) {
      loginError.value = 'Please enter valid 10-digit mobile number';
      isAstrologerNotFound.value = false;
      return;
    }

    clearLoginError();

    try {
      isSendingOtp.value = true;
      final response = await _sendOtpUseCase.execute(mobile);

      if (response.isSuccess) {
        currentMobile.value = mobile;
        await Get.find<AuthService>().saveMobile(mobile);
        _hasVerifiedOtpSuccess = false;
        isVerifyingOtp.value = false;
        startResendTimer(30);
        otpError.value = '';
        otpController.clear();
        CustomSnackBar.showSuccess(response.message);
        Get.toNamed(RouteHelper.getOtpRoute());
      } else {
        final lowerMsg = response.message.toLowerCase();
        final isNotFound =
            response.errorCode == 'ASTROLOGER_NOT_FOUND' ||
            response.statusCode == 404 ||
            lowerMsg.contains('not registered as an astrologer') ||
            lowerMsg.contains('not found');

        final statusFromErrorCode = _approvalStatusFromErrorCode(
          response.errorCode,
        );

        if (statusFromErrorCode != null) {
          clearLoginError();
          Get.offAll(() => PendingApprovalScreen(
            status: statusFromErrorCode,
            customMessage: response.message,
          ));
          return;
        }

        if (isNotFound) {
          isAstrologerNotFound.value = true;
          loginError.value =
              response.message.isNotEmpty
                  ? response.message
                  : 'This phone number is not registered as an Astrologer. Please register first.';
        } else {
          final waitSec = _extractWaitSeconds(response.message);
          if (response.statusCode == 429 && waitSec != null && waitSec > 0) {
            startSendOtpCooldown(waitSec);
          }
          loginError.value = _friendlyAuthError(
            response.message,
            statusCode: response.statusCode,
            waitSeconds: waitSec,
          );
        }
      }
    } catch (e) {
      Logger.e('AuthController: sendOtp caught exception: $e');
      loginError.value = _friendlyAuthError(e.toString());
    } finally {
      isSendingOtp.value = false;
    }
  }

  Future<void> resendOtp() async {
    if (isSendingOtp.value || isVerifyingOtp.value) return;
    if (!canResendOtp.value && resendTimerSeconds.value > 0) return;

    try {
      isSendingOtp.value = true;
      otpError.value = '';
      final response = await _resendOtpUseCase.execute(currentMobile.value);

      if (response.isSuccess) {
        startResendTimer(30);
        CustomSnackBar.showSuccess(response.message);
      } else {
        final waitSec = _extractWaitSeconds(response.message);
        if (response.statusCode == 429 && waitSec != null && waitSec > 0) {
          startResendTimer(waitSec);
        }
        otpError.value = _friendlyAuthError(
          response.message,
          statusCode: response.statusCode,
          waitSeconds: waitSec,
        );
      }
    } catch (e) {
      Logger.e('AuthController: resendOtp error: $e');
      otpError.value = _friendlyAuthError(e.toString());
    } finally {
      isSendingOtp.value = false;
    }
  }

  Future<void> updateProfilePhoto(File image) async {
    try {
      isLoading.value = true;
      final response = await _updateProfilePhotoUseCase.execute(image);

      if (response.isSuccess && response.body != null) {
        final userData = response.body['user'];
        if (userData != null) {
          currentUser.value = UserModel.fromJson(userData);
        }
        CustomSnackBar.showSuccess(response.message);
      } else {
        CustomSnackBar.showError(response.message);
      }
    } catch (e) {
      Logger.e('AuthController: updateProfilePhoto error: $e');
      CustomSnackBar.showError(e.toString());
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> updateProfile(Map<String, dynamic> data) async {
    try {
      isLoading.value = true;
      final response = await _updateProfileUseCase.execute(data);

      if (response.isSuccess && response.body != null) {
        final userData = response.body['user'];
        if (userData != null) {
          currentUser.value = UserModel.fromJson(userData);
          // Save updated user data to SharedPreferences
          await Get.find<AuthService>().saveUserInfo(currentUser.value!);
          print(
            '[AUTH_CONTROLLER] User profile updated and saved to SharedPreferences',
          );
          print(
            '[AUTH_CONTROLLER] Updated user: ${currentUser.value?.name}, Phone: ${currentUser.value?.phone}',
          );
          Get.back();
        }
        CustomSnackBar.showSuccess(response.message);
      } else {
        CustomSnackBar.showError(response.message);
      }
    } catch (e) {
      Logger.e('AuthController: updateProfile error: $e');
      CustomSnackBar.showError(e.toString());
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> getProfile(int id) async {
    try {
      isLoading.value = true;
      final response = await _getProfileUseCase.execute(id);
      if (response.isSuccess && response.body != null) {
        // Log the root to be sure
        final Map<String, dynamic> body =
            response.body is Map
                ? Map<String, dynamic>.from(response.body)
                : {};
        Logger.d(
          'AuthController: getProfile FULL BODY KEYS: ${body.keys.toList()}',
        );

        // Structure is usually {status: success, data: {user: ..., astrologer: ..., other_details: ...}}
        final Map<String, dynamic> data =
            body['data'] is Map
                ? Map<String, dynamic>.from(body['data'])
                : body;
        final userData = data['user'];

        if (userData != null) {
          UserModel user = UserModel.fromJson(userData);

          // Patch otherDetails from any available level
          if (user.astrologer != null) {
            final otherData =
                user.astrologer?.otherDetails ??
                data['other_details'] ??
                data['other-details'];
            if (otherData != null) {
              Logger.d(
                'AuthController: Successfully found other_details. Applying to model...',
              );
              final otherModel =
                  otherData is OtherDetailsModel
                      ? otherData
                      : OtherDetailsModel.fromJson(
                        otherData is Map
                            ? Map<String, dynamic>.from(otherData)
                            : {},
                      );

              user = user.copyWith(
                astrologer: user.astrologer!.copyWith(otherDetails: otherModel),
              );
            }
          }

          currentUser.value = user;

          // Save fresh data to local storage for future app starts
          await Get.find<AuthService>().saveUserInfo(user);

          Logger.d(
            'AuthController: Profile synced and saved to LocalStorage. Has otherDetails: ${currentUser.value?.astrologer?.otherDetails != null}',
          );
        }
      } else {
        CustomSnackBar.showError(response.message);
      }
    } catch (e) {
      Logger.e('AuthController: getProfile error: $e');
      CustomSnackBar.showError(e.toString());
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> verifyOtp() async {
    if (isVerifyingOtp.value || _hasVerifiedOtpSuccess) return;
    if (otpController.text.trim().length != 4) {
      otpError.value = 'Please enter valid 4-digit OTP';
      return;
    }

    isVerifyingOtp.value = true;
    try {
      isLoading.value = true;
      otpError.value = '';
      final response = await _verifyOtpUseCase.execute(
        currentMobile.value,
        otpController.text.trim(),
      );

      if (response.isSuccess && response.body != null) {
        final userData = response.body['user'];
        UserModel? parsedUser;
        if (userData != null) {
          parsedUser = UserModel.fromJson(userData);
        }

        final status = parsedUser?.astrologer?.status.trim().toLowerCase() ?? '';
        if (parsedUser == null || status != 'approved') {
          currentUser.value = null;
          otpController.clear();
          _resendTimer?.cancel();
          _hasVerifiedOtpSuccess = false;
          isVerifyingOtp.value = false;
          await Get.find<AuthService>().clearUserInfo();
          Get.offAll(() => PendingApprovalScreen(
            status: status.isEmpty ? 'pending' : status,
          ));
          return;
        }

        _hasVerifiedOtpSuccess = true;
        currentUser.value = parsedUser;
        print(
          '[AUTH_CONTROLLER] User data stored: ${currentUser.value?.name}',
        );
        otpController.clear();
        _resendTimer?.cancel();
        CustomSnackBar.showSuccess('OTP verified successfully');

        // Delay to ensure data is saved before navigation
        await Future.delayed(const Duration(milliseconds: 500));
        // Connect WebSocket & Register FCM Token after successful login
        Get.find<WebSocketService>().connect();
        FCMNotificationService.registerDeviceToken(null);
        final hasPerms =
            await AppPermissionService.areStartupPermissionsGranted();
        Get.offAllNamed(
          hasPerms
              ? RouteHelper.getDashboardRoute()
              : RouteHelper.getPermissionRoute(),
        );
      } else {
        final statusFromErrorCode = _approvalStatusFromErrorCode(
          response.errorCode,
        );

        if (statusFromErrorCode != null) {
          currentUser.value = null;
          otpController.clear();
          _resendTimer?.cancel();
          _hasVerifiedOtpSuccess = false;
          isVerifyingOtp.value = false;
          await Get.find<AuthService>().clearUserInfo();
          Get.offAll(() => PendingApprovalScreen(
            status: statusFromErrorCode,
            customMessage: response.message,
          ));
          return;
        }

        otpError.value = _friendlyAuthError(
          response.message,
          statusCode: response.statusCode,
        );
      }
    } catch (e) {
      Logger.e('AuthController: verifyOtp error: $e');
      otpError.value = _friendlyAuthError(e.toString());
    } finally {
      isLoading.value = false;
      if (!_hasVerifiedOtpSuccess) {
        isVerifyingOtp.value = false;
      }
    }
  }

  Future<void> logout() async {
    try {
      isLoading.value = true;
      try {
        await FCMNotificationService.removeDeviceToken();
      } catch (_) {}
      
      final response = await _logoutUseCase.execute();

      try {
        if (Get.isRegistered<WebSocketService>()) {
          Get.find<WebSocketService>().disconnect();
        }
      } catch (_) {}

      if (response.isSuccess) {
        await Get.find<ApiClient>().clearCache();
        currentUser.value = null;
        CustomSnackBar.showSuccess(response.message);
        Get.offAllNamed(RouteHelper.getLoginRoute());
      } else {
        CustomSnackBar.showError(response.message);
      }
    } catch (e) {
      CustomSnackBar.showError(e.toString());
      // Force logout on error
      Get.offAllNamed(RouteHelper.getLoginRoute());
    } finally {
      isLoading.value = false;
    }
  }

  Future<void> deleteAccount() async {
    Get.dialog(
      Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.red.withOpacity(0.1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.delete_forever_rounded,
                  color: Colors.red,
                  size: 32,
                ),
              ),
              const SizedBox(height: 20),
              AppText('Delete Account'.tr,
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: Color(0xFF2E1A47),
              ),
              const SizedBox(height: 12),
              AppText('Are you sure you want to delete your account? This action cannot be undone and all your data will be permanently removed.'.tr,
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: Colors.grey[600],
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 30),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Get.back(),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        side: BorderSide(color: Colors.grey[300]!),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: AppText('Cancel'.tr,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: Colors.grey[600],
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton(
                      onPressed: () async {
                        Get.back(); // Close dialog
                        try {
                          isLoading.value = true;
                          final response =
                              await _deleteAccountUseCase.execute();

                          if (response.isSuccess) {
                            currentUser.value = null;
                            currentMobile.value = '';
                            mobileController.clear();
                            otpController.clear();
                            nameController.clear();
                            Get.offAllNamed(RouteHelper.getLoginRoute());

                            Future.delayed(
                              const Duration(milliseconds: 300),
                              () {
                                CustomSnackBar.showSuccess(
                                  response.message ??
                                      'Account deleted successfully',
                                );
                              },
                            );
                          } else {
                            CustomSnackBar.showError(
                              response.message ?? 'Failed to delete account',
                            );
                          }
                        } catch (e) {
                          print('Delete account error: $e');
                          CustomSnackBar.showError(
                            'An error occurred during account deletion',
                          );
                        } finally {
                          isLoading.value = false;
                        }
                      },
                      style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        backgroundColor: Colors.red,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: AppText('Delete'.tr,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> toggleOnline(bool isOnline, String type) async {
    final originalUser = currentUser.value;
    if (originalUser == null || originalUser.astrologer == null) return;

    // Optimistic Update
    final int onlineInt = isOnline ? 1 : 0;
    AstrologerModel updatedAstro = originalUser.astrologer!;

    if (type == 'chat') {
      updatedAstro = updatedAstro.copyWith(isChatEnabled: isOnline);
    } else if (type == 'call') {
      updatedAstro = updatedAstro.copyWith(isCallEnabled: isOnline);
    }

    currentUser.value = originalUser.copyWith(astrologer: updatedAstro);

    try {
      togglingServices.add(type);
      final response = await _toggleOnlineUseCase.execute(onlineInt, type);
      if (response.isSuccess) {
        // After successful toggle, fetch fresh profile data to keep app in sync
        await getProfile(originalUser.id);
        Logger.d(
          'toggleOnline success for $type: $isOnline, Profile re-fetched.',
        );
      } else {
        // Revert on failure
        currentUser.value = originalUser;
        CustomSnackBar.showError(response.message);
      }
    } catch (e) {
      // Revert on error
      currentUser.value = originalUser;
      Logger.e('AuthController: toggleOnline error: $e');
      CustomSnackBar.showError('Something went wrong');
    } finally {
      togglingServices.remove(type);
    }
  }

  String? validateName(String? value) {
    if (value == null || value.isEmpty) {
      return 'Please enter your name';
    }
    return null;
  }

  String? validateMobile(String? value) {
    if (value == null || value.isEmpty) {
      return 'Please enter your mobile number';
    }
    if (value.length != 10 || !RegExp(r'^[0-9]+$').hasMatch(value)) {
      return 'Please enter a valid 10-digit mobile number';
    }
    return null;
  }
}

class LoginUseCase {
  final AuthService _authService;
  LoginUseCase(this._authService);
  Future<UserModel?> execute(String mobile) async {
    final response = await _authService.login(mobile);
    if (response.isSuccess && response.body != null) {
      return UserModel.fromJson(response.body);
    }
    return null;
  }
}

class VerifyOtpUseCase {
  final AuthService _authService;
  VerifyOtpUseCase(this._authService);
  Future<ResponseModel> execute(String mobile, String otp) async {
    return await _authService.verifyOtp(mobile, otp);
  }
}

class LogoutUseCase {
  final AuthService _authService;
  LogoutUseCase(this._authService);
  Future<ResponseModel> execute() async {
    return await _authService.logout();
  }
}

class CheckLoginStatusUseCase {
  final AuthService _authService;
  CheckLoginStatusUseCase(this._authService);
  Future<bool> execute() async {
    return await _authService.isLoggedIn();
  }
}

class GetUserInfoUseCase {
  final AuthService _authService;
  GetUserInfoUseCase(this._authService);
  Future<UserModel?> execute() async {
    return await _authService.getUserInfo();
  }
}

class RegisterUseCase {
  final AuthService _authService;
  RegisterUseCase(this._authService);
  Future<UserModel?> execute(String name, String mobile) async {
    final response = await _authService.signup(name, mobile);
    if (response.isSuccess && response.body != null) {
      try {
        return UserModel.fromJson(response.body);
      } catch (e) {
        Logger.e('Error parsing user data: $e');
      }
    }
    return null;
  }
}

class SendOtpUseCase {
  final AuthService _authService;
  SendOtpUseCase(this._authService);
  Future<ResponseModel> execute(String mobile) async {
    return await _authService.sendOtp(mobile);
  }
}

class AstrologerSignupUseCase {
  final AuthService _authService;
  AstrologerSignupUseCase(this._authService);
  Future<ResponseModel> execute(Map<String, dynamic> data) async {
    return await _authService.astrologerSignup(data);
  }
}

class ResendOtpUseCase {
  final AuthService _authService;
  ResendOtpUseCase(this._authService);
  Future<ResponseModel> execute(String mobile) async {
    return await _authService.resendOtp(mobile);
  }
}

class UpdateProfilePhotoUseCase {
  final AuthService _authService;
  UpdateProfilePhotoUseCase(this._authService);
  Future<ResponseModel> execute(File image) async {
    return await _authService.updateProfilePhoto(image);
  }
}

class UpdateProfileUseCase {
  final AuthService _authService;
  UpdateProfileUseCase(this._authService);
  Future<ResponseModel> execute(Map<String, dynamic> data) async {
    return await _authService.updateProfile(data);
  }
}

class GetProfileUseCase {
  final AuthService _authService;
  GetProfileUseCase(this._authService);
  Future<ResponseModel> execute(int id) async {
    return await _authService.getProfile(id);
  }
}

class DeleteAccountUseCase {
  final AuthService _authService;

  DeleteAccountUseCase(this._authService);

  Future<ResponseModel> execute() async {
    return await _authService.deleteAccount();
  }
}

class ToggleOnlineUseCase {
  final AuthService _authService;
  ToggleOnlineUseCase(this._authService);
  Future<ResponseModel> execute(int isOnline, String type) async {
    return await _authService.toggleOnline(isOnline, type);
  }
}
