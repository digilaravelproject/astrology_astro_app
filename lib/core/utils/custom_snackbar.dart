import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

enum _ToastType { success, error, warning, info }

class CustomSnackBar {
  static OverlayEntry? _currentOverlay;
  static Timer? _dismissTimer;

  static void _show({
    required String message,
    required _ToastType type,
    String? description,
    String? actionLabel,
    VoidCallback? onAction,
    Duration duration = const Duration(milliseconds: 2800),
  }) {
    final context = Get.overlayContext ?? Get.context;
    final overlay = Get.key.currentState?.overlay ??
        (context != null ? Overlay.maybeOf(context) : null);

    if (overlay == null) {
      debugPrint('CustomSnackBar: Overlay not found via Get.key or context');
      return;
    }

    _dismissTimer?.cancel();
    _currentOverlay?.remove();
    _currentOverlay = null;

    if (type == _ToastType.error) {
      HapticFeedback.mediumImpact();
    } else {
      HapticFeedback.lightImpact();
    }

    late OverlayEntry newOverlay;
    newOverlay = OverlayEntry(
      builder: (context) => _SnackbarWidget(
        message: message,
        description: description,
        type: type,
        actionLabel: actionLabel,
        onAction: onAction,
        duration: duration,
        onDismiss: () {
          if (_currentOverlay == newOverlay) {
            _dismissTimer?.cancel();
            _currentOverlay?.remove();
            _currentOverlay = null;
          }
        },
      ),
    );

    _currentOverlay = newOverlay;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_currentOverlay == newOverlay) {
        overlay.insert(newOverlay);
      }
    });

    _dismissTimer = Timer(duration + const Duration(milliseconds: 600), () {
      if (_currentOverlay == newOverlay) {
        _currentOverlay?.remove();
        _currentOverlay = null;
      }
    });
  }

  static void showSuccess(
    String message, {
    String title = 'Success',
    String? description,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    _show(
      message: message,
      type: _ToastType.success,
      description: description,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  static void showError(
    String message, {
    String title = 'Error',
    bool isApiError = false,
    String? description,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    _show(
      message: message,
      type: _ToastType.error,
      description: description,
      actionLabel: actionLabel,
      onAction: onAction,
      duration: const Duration(milliseconds: 3400),
    );
  }

  static void showInfo(
    String message, {
    String title = 'Info',
    String? description,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    _show(
      message: message,
      type: _ToastType.info,
      description: description,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  static void showWarning(
    String message, {
    String title = 'Warning',
    String? description,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    _show(
      message: message,
      type: _ToastType.warning,
      description: description,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  // Dummy method to replace Get.snackbar globally
  static void disabledSnackbar(
    String title,
    String message, {
    Color? colorText,
    Duration? duration,
    dynamic snackPosition,
    Color? backgroundColor,
    EdgeInsets? margin,
    Widget? icon,
    bool shouldIconPulse = true,
    double? barBlur,
    bool isDismissible = true,
    Duration? animationDuration,
    dynamic titleText,
    dynamic messageText,
    dynamic snackStyle,
    dynamic forwardAnimationCurve,
    dynamic reverseAnimationCurve,
    dynamic onStatusChanged,
    dynamic dismissDirection,
    dynamic showProgressIndicator,
    dynamic progressIndicatorController,
    dynamic progressIndicatorBackgroundColor,
    dynamic progressIndicatorValueColor,
    dynamic overlayBlur,
    dynamic overlayColor,
    dynamic userInputForm,
    dynamic padding,
    dynamic mainButton,
    dynamic onTap,
    dynamic borderRadius,
    dynamic borderColor,
    dynamic borderWidth,
    dynamic leftBarIndicatorColor,
    dynamic iconText,
    dynamic boxShadows,
  }) {
    // Do nothing
  }
}

class _SnackbarWidget extends StatefulWidget {
  final String message;
  final String? description;
  final _ToastType type;
  final String? actionLabel;
  final VoidCallback? onAction;
  final Duration duration;
  final VoidCallback onDismiss;

  const _SnackbarWidget({
    required this.message,
    required this.type,
    required this.duration,
    required this.onDismiss,
    this.description,
    this.actionLabel,
    this.onAction,
  });

  @override
  State<_SnackbarWidget> createState() => _SnackbarWidgetState();
}

class _SnackbarWidgetState extends State<_SnackbarWidget>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<Offset> _slideAnimation;
  late final Animation<double> _fadeAnimation;
  late final Animation<double> _scaleAnimation;
  Timer? _autoTimer;
  bool _isDismissing = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 340),
      reverseDuration: const Duration(milliseconds: 220),
    );

    _slideAnimation = Tween<Offset>(
      begin: const Offset(0, -1.15),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));

    _fadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _controller,
        curve: const Interval(0.0, 0.75, curve: Curves.easeOut),
      ),
    );

    _scaleAnimation = Tween<double>(begin: 0.94, end: 1.0).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeOutBack),
    );

    _controller.forward();
    _autoTimer = Timer(widget.duration, _dismissSmoothly);
  }

  void _dismissSmoothly() {
    if (_isDismissing || !mounted) return;
    _isDismissing = true;
    _autoTimer?.cancel();
    _controller.reverse().then((_) {
      if (mounted) widget.onDismiss();
    });
  }

  @override
  void dispose() {
    _autoTimer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  Color get _accentColor {
    switch (widget.type) {
      case _ToastType.success:
        return const Color(0xFF22C55E);
      case _ToastType.error:
        return const Color(0xFFEF4444);
      case _ToastType.warning:
        return const Color(0xFFF59E0B);
      case _ToastType.info:
        return const Color(0xFF94A3B8);
    }
  }

  IconData get _icon {
    switch (widget.type) {
      case _ToastType.success:
        return Icons.check_rounded;
      case _ToastType.error:
        return Icons.close_rounded;
      case _ToastType.warning:
        return Icons.priority_high_rounded;
      case _ToastType.info:
        return Icons.info_outline_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final topPadding = MediaQuery.of(context).padding.top;
    final hasDescription =
        widget.description != null && widget.description!.trim().isNotEmpty;
    final hasAction =
        widget.actionLabel != null && widget.actionLabel!.trim().isNotEmpty;

    return Positioned(
      top: topPadding + 12,
      left: 16,
      right: 16,
      child: Material(
        color: Colors.transparent,
        child: SlideTransition(
          position: _slideAnimation,
          child: FadeTransition(
            opacity: _fadeAnimation,
            child: ScaleTransition(
              scale: _scaleAnimation,
              child: Dismissible(
                key: ValueKey('global_toast_${widget.message}_${widget.type.name}'),
                direction: DismissDirection.up,
                onDismissed: (_) => widget.onDismiss(),
                child: Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: hasDescription ? 12 : 10,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF18181B),
                    borderRadius: BorderRadius.circular(hasDescription ? 16 : 999),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.12),
                      width: 1,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.28),
                        blurRadius: 18,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.max,
                    children: [
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: _accentColor.withValues(alpha: 0.2),
                          shape: BoxShape.circle,
                        ),
                        child: Center(
                          child: Container(
                            width: 20,
                            height: 20,
                            decoration: BoxDecoration(
                              color: _accentColor,
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              _icon,
                              color: Colors.white,
                              size: 13.5,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 11),
                      Expanded(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.message,
                              maxLines: hasDescription ? 1 : 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                height: 1.25,
                              ),
                            ),
                            if (hasDescription) ...[
                              const SizedBox(height: 2),
                              Text(
                                widget.description!,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.white.withValues(alpha: 0.7),
                                  fontSize: 12,
                                  fontWeight: FontWeight.w400,
                                  height: 1.3,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (hasAction) ...[
                        const SizedBox(width: 8),
                        GestureDetector(
                          onTap: () {
                            _dismissSmoothly();
                            widget.onAction?.call();
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              widget.actionLabel!,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(width: 6),
                      GestureDetector(
                        onTap: _dismissSmoothly,
                        behavior: HitTestBehavior.opaque,
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(
                            Icons.close_rounded,
                            color: Colors.white.withValues(alpha: 0.65),
                            size: 16,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
