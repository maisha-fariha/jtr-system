import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

import '../controllers/device_activation_controller.dart';
import '../core/config/device_activation_bypass.dart';
import '../controllers/theme_controller.dart';
import '../jtr_mobile/restaurants/rapport_saved_restaurant.dart';
import '../routes/app_pages.dart';
import '../utils/app_navigation.dart';
import '../utils/app_theme.dart';
import '../utils/responsive.dart';
import '../widgets/themed_asset_image.dart';

/// Manual + QR-PNG activation screen using the app design system.
class DeviceActivationPage extends GetView<DeviceActivationController> {
  const DeviceActivationPage({super.key});

  bool get _allowBackToLogin {
    final args = Get.arguments;
    return args is Map && args['returnToLogin'] == true;
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      if (Get.isRegistered<ThemeController>()) {
        ThemeController.to.isDark.value;
      }

      return Scaffold(
        backgroundColor: AppTheme.connectBackground,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: JtrResponsive.getResponsivePadding(
                context,
                horizontal: 24,
                vertical: 24,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: JtrResponsive.getResponsiveWidth(context, 420),
                ),
                child: Column(
                  children: [
                    if (_allowBackToLogin) ...[
                      Align(
                        alignment: Alignment.centerLeft,
                        child: IconButton(
                          tooltip: 'Retour à la connexion',
                          onPressed: () {
                            AppNavigation.ensureLoginControllerForNavigation(
                              recreate: false,
                            );
                            Get.offAllNamed(AppRoutes.login);
                          },
                          icon: Icon(
                            Icons.arrow_back_rounded,
                            color: AppTheme.darkText,
                          ),
                        ),
                      ),
                      JtrResponsive.getResponsiveSpacing(context, 8),
                    ],
                    const ThemedAssetImage.logo(),
                    JtrResponsive.getResponsiveSpacing(context, 28),
                    // Rapport: pick an already-activated restaurant, no rescan.
                    if (controller.savedRestaurants.isNotEmpty) ...[
                      _SavedRestaurantsCard(controller: controller),
                      JtrResponsive.getResponsiveSpacing(context, 16),
                    ],
                    Container(
                      width: double.infinity,
                      padding: JtrResponsive.getResponsivePadding(
                        context,
                        horizontal: 28,
                        vertical: 32,
                      ),
                      decoration: BoxDecoration(
                        color: AppTheme.background,
                        borderRadius: BorderRadius.circular(
                          JtrResponsive.getResponsiveRadius(context, 24),
                        ),
                        border: Border.all(color: AppTheme.cardBorder),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(
                              alpha: Get.isDarkMode ? 0.35 : 0.06,
                            ),
                            blurRadius: JtrResponsive.getResponsiveSize(
                              context,
                              24,
                            ),
                            offset: Offset(
                              0,
                              JtrResponsive.getResponsiveHeight(context, 8),
                            ),
                          ),
                        ],
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            'Activer ce poste',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: JtrResponsive.getResponsiveFontSize(
                                context,
                                24,
                              ),
                              fontWeight: FontWeight.w800,
                              color: AppTheme.primary,
                            ),
                          ),
                          JtrResponsive.getResponsiveSpacing(context, 10),
                          Text(
                            DeviceActivationBypass.prefillBypassFields
                                ? 'Mode test (bypass) — API Goatech fixe.\n'
                                    'Code prérempli : JTR-BYPASS.\n'
                                    'Appuyez sur Activer.'
                                : (DeviceActivationBypass.qrEnabled
                                    ? 'Liez cet appareil au poste Windows (caisse).\n'
                                        'Scannez le QR ou saisissez code, schéma '
                                        'et URL / IP du poste.'
                                    : 'Liez cet appareil au poste Windows (caisse).\n'
                                        'Saisissez le code, le schéma et l\'URL / IP '
                                        'du poste, puis appuyez sur Activer.'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: JtrResponsive.getResponsiveFontSize(
                                context,
                                13,
                              ),
                              height: 1.45,
                              color: AppTheme.textSecondary.withValues(
                                alpha: 0.85,
                              ),
                            ),
                          ),
                          JtrResponsive.getResponsiveSpacing(context, 28),
                          _FieldLabel(text: 'Code d\'activation'),
                          JtrResponsive.getResponsiveSpacing(context, 8),
                          TextField(
                            controller: controller.codeController,
                            textCapitalization: TextCapitalization.characters,
                            cursorColor: AppTheme.primary,
                            style: TextStyle(color: AppTheme.darkText),
                            inputFormatters: [
                              FilteringTextInputFormatter.allow(
                                RegExp(r'[A-Za-z0-9\-]'),
                              ),
                            ],
                            decoration: _fieldDecoration(
                              context,
                              hint: DeviceActivationBypass.prefillBypassFields
                                  ? 'JTR-BYPASS'
                                  : 'JTR-ABCD-EFGH',
                            ),
                          ),
                          JtrResponsive.getResponsiveSpacing(context, 18),
                          _FieldLabel(text: 'Schéma restaurant'),
                          JtrResponsive.getResponsiveSpacing(context, 8),
                          TextField(
                            controller: controller.tenantController,
                            cursorColor: AppTheme.primary,
                            style: TextStyle(color: AppTheme.darkText),
                            decoration: _fieldDecoration(
                              context,
                              hint: DeviceActivationBypass.prefillBypassFields
                                  ? 'mocca'
                                  : 'ex. mocca',
                            ),
                          ),
                          JtrResponsive.getResponsiveSpacing(context, 18),
                          _FieldLabel(
                            text: DeviceActivationBypass.prefillBypassFields
                                ? 'URL API'
                                : 'URL / IP du poste',
                          ),
                          JtrResponsive.getResponsiveSpacing(context, 8),
                          if (DeviceActivationBypass.prefillBypassFields)
                            Obx(() {
                              if (controller.usesStaticBypassApi) {
                                return InputDecorator(
                                  decoration: _fieldDecoration(
                                    context,
                                    hint: '',
                                  ),
                                  child: Text(
                                    controller.bypassDisplayApiUrl,
                                    style:
                                        TextStyle(color: AppTheme.darkText),
                                  ),
                                );
                              }
                              return TextField(
                                controller: controller.apiBaseUrlController,
                                keyboardType: TextInputType.url,
                                cursorColor: AppTheme.primary,
                                style: TextStyle(color: AppTheme.darkText),
                                decoration: _fieldDecoration(
                                  context,
                                  hint:
                                      'ex. 192.168.1.10 ou http://192.168.1.10/api',
                                ),
                              );
                            })
                          else
                            TextField(
                              controller: controller.apiBaseUrlController,
                              keyboardType: TextInputType.url,
                              cursorColor: AppTheme.primary,
                              style: TextStyle(color: AppTheme.darkText),
                              decoration: _fieldDecoration(
                                context,
                                hint:
                                    'ex. 192.168.1.10 ou http://192.168.1.10/api',
                              ),
                            ),
                          if (DeviceActivationBypass.qrEnabled) ...[
                            JtrResponsive.getResponsiveSpacing(context, 16),
                            Obx(
                              () => ElevatedButton.icon(
                                onPressed: controller.isImportingQr.value ||
                                        controller.isScanningQr.value ||
                                        controller.isSubmitting.value
                                    ? null
                                    : controller.scanQrWithCamera,
                              icon: controller.isScanningQr.value
                                  ? SizedBox(
                                      height: JtrResponsive.getResponsiveSize(
                                        context,
                                        18,
                                      ),
                                      width: JtrResponsive.getResponsiveSize(
                                        context,
                                        18,
                                      ),
                                      child: const CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : Icon(
                                      Icons.qr_code_scanner,
                                      size: JtrResponsive.getResponsiveSize(
                                        context,
                                        22,
                                      ),
                                    ),
                              label: Text(
                                'Scanner le QR (caméra)',
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  fontSize:
                                      JtrResponsive.getResponsiveFontSize(
                                    context,
                                    14,
                                  ),
                                ),
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppTheme.primary,
                                disabledBackgroundColor:
                                    AppTheme.primary.withValues(alpha: 0.45),
                                foregroundColor: Colors.white,
                                elevation: 0,
                                padding: JtrResponsive.getResponsivePadding(
                                  context,
                                  vertical: 14,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(
                                    JtrResponsive.getResponsiveRadius(
                                      context,
                                      16,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          JtrResponsive.getResponsiveSpacing(context, 10),
                          Obx(
                            () => OutlinedButton(
                              onPressed: controller.isImportingQr.value ||
                                      controller.isScanningQr.value ||
                                      controller.isSubmitting.value
                                  ? null
                                  : controller.importQrPng,
                              style: OutlinedButton.styleFrom(
                                foregroundColor: AppTheme.primary,
                                disabledForegroundColor:
                                    AppTheme.primary.withValues(alpha: 0.4),
                                side: BorderSide(
                                  color: AppTheme.primary,
                                  width: 1.4,
                                ),
                                backgroundColor: AppTheme.lightButton,
                                padding: JtrResponsive.getResponsivePadding(
                                  context,
                                  vertical: 14,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(
                                    JtrResponsive.getResponsiveRadius(
                                      context,
                                      16,
                                    ),
                                  ),
                                ),
                              ),
                              child: controller.isImportingQr.value
                                  ? SizedBox(
                                      height: JtrResponsive.getResponsiveSize(
                                        context,
                                        18,
                                      ),
                                      width: JtrResponsive.getResponsiveSize(
                                        context,
                                        18,
                                      ),
                                      child: const CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: AppTheme.primary,
                                      ),
                                    )
                                  : Text(
                                      'Importer le QR (PNG)',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize: JtrResponsive
                                            .getResponsiveFontSize(
                                          context,
                                          14,
                                        ),
                                      ),
                                    ),
                            ),
                          ),
                          ],
                          Obx(() {
                            final message = controller.feedbackMessage.value;
                            if (message == null || message.isEmpty) {
                              return const SizedBox.shrink();
                            }
                            final isError = controller.feedbackIsError.value;
                            return Padding(
                              padding: EdgeInsets.only(
                                top: JtrResponsive.getResponsiveHeight(
                                  context,
                                  14,
                                ),
                              ),
                              child: Text(
                                message,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: isError
                                      ? AppTheme.toolbarKitchen
                                      : AppTheme.primary,
                                  fontWeight: FontWeight.w600,
                                  fontSize:
                                      JtrResponsive.getResponsiveFontSize(
                                    context,
                                    13,
                                  ),
                                ),
                              ),
                            );
                          }),
                          JtrResponsive.getResponsiveSpacing(context, 22),
                          Obx(
                            () => ElevatedButton(
                              onPressed: controller.isSubmitting.value
                                  ? null
                                  : controller.activate,
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppTheme.primary,
                                disabledBackgroundColor:
                                    AppTheme.primary.withValues(alpha: 0.45),
                                foregroundColor: Colors.white,
                                elevation: 4,
                                shadowColor:
                                    AppTheme.primary.withValues(alpha: 0.35),
                                padding: JtrResponsive.getResponsivePadding(
                                  context,
                                  vertical: 16,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(
                                    JtrResponsive.getResponsiveRadius(
                                      context,
                                      16,
                                    ),
                                  ),
                                ),
                              ),
                              child: controller.isSubmitting.value
                                  ? SizedBox(
                                      height: JtrResponsive.getResponsiveSize(
                                        context,
                                        20,
                                      ),
                                      width: JtrResponsive.getResponsiveSize(
                                        context,
                                        20,
                                      ),
                                      child: const CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : Text(
                                      'Activer',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w700,
                                        fontSize:
                                            JtrResponsive.getResponsiveFontSize(
                                          context,
                                          16,
                                        ),
                                      ),
                                    ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    });
  }

  InputDecoration _fieldDecoration(
    BuildContext context, {
    required String hint,
  }) {
    final radius = JtrResponsive.getResponsiveRadius(context, 16);
    return InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(
        color: AppTheme.textSecondary.withValues(alpha: 0.55),
      ),
      filled: true,
      fillColor: AppTheme.inactiveSurface,
      contentPadding: JtrResponsive.getResponsivePadding(
        context,
        horizontal: 16,
        vertical: 14,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(radius),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(radius),
        borderSide: BorderSide(color: AppTheme.cardBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(radius),
        borderSide: const BorderSide(color: AppTheme.primary, width: 1.6),
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: JtrResponsive.getResponsiveFontSize(context, 14),
        fontWeight: FontWeight.w700,
        color: AppTheme.darkText,
      ),
    );
  }
}

/// Rapport — restaurants already activated on this phone. Kept light and
/// compact so the activation (scan) card below stays the main action.
class _SavedRestaurantsCard extends StatelessWidget {
  const _SavedRestaurantsCard({required this.controller});

  final DeviceActivationController controller;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final busy = controller.isOpeningSavedRestaurant.value;
      final activeId = controller.activeRestaurantId.value;
      final label = TextStyle(
        fontSize: JtrResponsive.getResponsiveFontSize(context, 12),
        fontWeight: FontWeight.w700,
        letterSpacing: 1.1,
        color: AppTheme.textSecondary,
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.only(
              left: JtrResponsive.getResponsiveWidth(context, 4),
              bottom: JtrResponsive.getResponsiveHeight(context, 8),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.history_rounded,
                  size: JtrResponsive.getResponsiveSize(context, 16),
                  color: AppTheme.textSecondary,
                ),
                SizedBox(width: JtrResponsive.getResponsiveWidth(context, 6)),
                Text('RESTAURANTS RÉCENTS', style: label),
              ],
            ),
          ),
          for (final r in controller.savedRestaurants)
            _SavedRestaurantTile(
              restaurant: r,
              isActive: r.id == activeId,
              enabled: !busy,
              onTap: () => controller.openSavedRestaurant(r),
            ),
          JtrResponsive.getResponsiveSpacing(context, 6),
          Row(
            children: [
              Expanded(child: Divider(color: AppTheme.cardBorder)),
              Padding(
                padding: JtrResponsive.getResponsivePadding(
                  context,
                  horizontal: 10,
                ),
                child: Text('OU NOUVEAU RESTAURANT', style: label),
              ),
              Expanded(child: Divider(color: AppTheme.cardBorder)),
            ],
          ),
        ],
      );
    });
  }
}

class _SavedRestaurantTile extends StatelessWidget {
  const _SavedRestaurantTile({
    required this.restaurant,
    required this.isActive,
    required this.enabled,
    required this.onTap,
  });

  final RapportSavedRestaurant restaurant;
  final bool isActive;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(
      JtrResponsive.getResponsiveRadius(context, 12),
    );
    final name = (restaurant.tenantSchema.trim().isNotEmpty
            ? restaurant.tenantSchema
            : restaurant.displayName)
        .toUpperCase();
    return Padding(
      padding: EdgeInsets.only(
        bottom: JtrResponsive.getResponsiveHeight(context, 8),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: radius,
          onTap: enabled ? onTap : null,
          child: Ink(
            decoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                color: isActive
                    ? AppTheme.primary.withValues(alpha: 0.6)
                    : AppTheme.cardBorder,
              ),
            ),
            padding: JtrResponsive.getResponsivePadding(
              context,
              horizontal: 12,
              vertical: 10,
            ),
            child: Row(
              children: [
                Container(
                  width: JtrResponsive.getResponsiveSize(context, 34),
                  height: JtrResponsive.getResponsiveSize(context, 34),
                  decoration: BoxDecoration(
                    color: AppTheme.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(
                      JtrResponsive.getResponsiveRadius(context, 10),
                    ),
                  ),
                  child: Icon(
                    Icons.storefront_rounded,
                    color: AppTheme.primary,
                    size: JtrResponsive.getResponsiveSize(context, 18),
                  ),
                ),
                SizedBox(width: JtrResponsive.getResponsiveWidth(context, 12)),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.8,
                          color: AppTheme.darkText,
                          fontSize:
                              JtrResponsive.getResponsiveFontSize(context, 14),
                        ),
                      ),
                      Text(
                        isActive
                            ? 'Restaurant actuel · ${restaurant.apiBaseUrl}'
                            : restaurant.apiBaseUrl,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppTheme.textSecondary,
                          fontSize:
                              JtrResponsive.getResponsiveFontSize(context, 11),
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(width: JtrResponsive.getResponsiveWidth(context, 8)),
                Text(
                  'Ouvrir',
                  style: TextStyle(
                    color: AppTheme.primary,
                    fontWeight: FontWeight.w700,
                    fontSize: JtrResponsive.getResponsiveFontSize(context, 12),
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  color: AppTheme.primary,
                  size: JtrResponsive.getResponsiveSize(context, 20),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
