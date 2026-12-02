import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../core/auth/pos_permissions.dart';
import '../core/network/api_exception.dart';
import '../data/mappers/order_mapper.dart';
import '../data/models/local_draft_line.dart';
import '../data/models/catalog/catalog_product_model.dart';
import '../data/models/catalog/category_tree_node.dart';
import '../data/order_optimistic_sync.dart';
import '../data/repositories/auth_repository.dart';
import '../data/repositories/catalog_repository.dart';
import '../data/repositories/order_repository.dart';
import '../data/repositories/stock_repository.dart';
import '../data/mappers/menu_mapper.dart';
import '../models/order_product.dart';
import '../models/order_display_entry.dart';
import '../models/session_order.dart';
import '../models/menu_active_selection.dart';
import '../models/menu_item.dart';
import '../models/menu_selection_submit_result.dart';
import '../routes/app_pages.dart';
import '../utils/api_log.dart';
import '../utils/app_snackbar.dart';
import '../widgets/api_debug_dialog.dart';
import '../widgets/app_confirm_dialog.dart';
import '../widgets/menu_message_typing_dialog.dart';
import '../widgets/message_groups_picker_dialog.dart';
import '../widgets/prix_libre_price_dialog.dart';
import '../widgets/stock_define_dialog.dart';
import '../widgets/stock_exhausted_dialog.dart';
import '../widgets/table_number_dialog.dart';
import '../widgets/ticket_loading_dialog.dart';
import '../widgets/ticket_success_dialog.dart';
import 'session_controller.dart';
import 'stock_visual_state.dart';

class _QueuedSimpleAdd {
  const _QueuedSimpleAdd({
    required this.product,
    this.enteredUnitPrice,
  });

  final CatalogProductModel product;
  final double? enteredUnitPrice;
}

class TableDetailsController extends GetxController {
  TableDetailsController({
    required CatalogRepository catalogRepository,
    required OrderRepository orderRepository,
    StockRepository? stockRepository,
  })  : _catalogRepository = catalogRepository,
        _orderRepository = orderRepository,
        _stockRepository = stockRepository;

  final CatalogRepository _catalogRepository;
  final OrderRepository _orderRepository;
  final StockRepository? _stockRepository;

  StockRepository? get _stockRepo =>
      _stockRepository ??
      (Get.isRegistered<StockRepository>()
          ? Get.find<StockRepository>()
          : null);

  late final StockVisualState stockVisual = StockVisualState(_stockRepo);

  OrderOptimisticSync get _optimisticSync =>
      _orderRepository.optimisticSyncFor(_optimisticSyncKey);

  final selectedCategoryIndex = 0.obs;
  final isBottomPanelExpanded = true.obs;
  final showPaymentOptions = false.obs;
  final selectedProductId = RxnInt();
  final selectedOrderLineIndex = RxnInt();
  final activeToolbarIcon = Rx<IconData?>(Icons.grid_view);
  final isCatalogLoading = false.obs;
  final isAddingProduct = false.obs;
  /// `true` = cash payment in progress, `false` = card, `null` = idle.
  final payingIsCash = Rxn<bool>();
  final payingModeId = RxnInt();
  final paymentModes = <Map<String, dynamic>>[].obs;
  final paymentModesLoading = false.obs;
  final paymentModesReady = false.obs;
  final paymentModesError = RxnString();
  String? lastPaymentModesLoadLog;
  final catalogError = RxnString();
  final categoryRoots = <CategoryTreeNode>[].obs;
  final categoryPath = <CategoryTreeNode>[].obs;
  final products = <CatalogProductModel>[].obs;

  late final String orderNumber;
  int? orderId;

  /// Floor table row id for `POST /api/orders/{id}/open` body `table_id`.
  int? tableId;

  /// When true (fresh empty create), skip blocking GET detail on open.
  bool _deferDetailFetch = false;

  /// Lines queued locally until Send All POSTs /api/orders (no seed product).
  final List<LocalDraftLine> _localDraftLines = [];

  /// After a successful kitchen Send, further sends use PUT (not POST create).
  bool _didCompleteKitchenSend = false;
  bool _isNavigatingBack = false;

  /// Lines present at last kitchen sync / remote open — waiters without
  /// `access-annulation-article` cannot delete/decrease these. Newly added
  /// local lines (before next Send) are not in this set and stay removable.
  final Set<String> _sentKitchenLineKeys = <String>{};

  bool get _isLocalDraft {
    if (orderId != null && orderId! > 0) return false;
    final current = _rawSessionOrder ?? seedOrder;
    if (current != null && current.id > 0) return false;
    if (_deferDetailFetch || _localDraftLines.isNotEmpty) return true;
    // Placeholder row (id <= 0) reopened from session after refresh.
    if (current != null && current.isLocalOnly) return true;
    return false;
  }

  /// Client requirement: table edits stay on-device until Send Order (POST/PUT).
  bool get _mutationsAreLocalOnly => true;

  /// Snapshot from navigation — avoids empty flashes and keeps latest total.
  SessionOrder? seedOrder;

  final collapsedSuivreSections = <int>{}.obs;
  final expandedMenuLineIndices = <int>{}.obs;
  final selectedSuivreSection = RxnInt();
  final suivreUiRevision = 0.obs;
  final orderUiRevision = 0.obs;

  /// Rapid simple-product taps are UI-immediate; network uses one coalesced
  /// `PUT` with every line queued since the last flush (not one PUT per tap).
  final List<_QueuedSimpleAdd> _queuedSimpleAdds = [];
  Timer? _simpleAddBatchTimer;
  SessionOrder? _simpleAddBatchRollback;
  bool _simpleAddSyncEnqueued = false;
  bool _prixLibrePromptOpen = false;
  /// Coalesce rapid taps into **one** PUT. Do not shorten this — flushing on
  /// every tap while a sync is pending causes N API calls and ANRs.
  static const _simpleAddBatchWindow = Duration(milliseconds: 400);
  DateTime? _lastOrderUiRevisionAt;
  static const _orderUiRevisionMinInterval = Duration(milliseconds: 50);

  /// Bumped on every line delete so an in-flight add sync can detect that the
  /// waiter already cleared/changed the ticket and must not PUT/apply adds.
  int _ticketMutationEpoch = 0;

  Set<int> get _suppressDeletedItemIds {
    final orderKey = orderId ?? _rawSessionOrder?.id ?? 0;
    if (orderKey <= 0) return const {};
    return _orderRepository.suppressedItemIdsFor(orderKey);
  }

  void _suppressDeletedLine(int? itemId, {required int orderId}) {
    if (orderId <= 0) return;
    _orderRepository.markPendingLocalDelete(orderId);
    _orderRepository.bumpDetailRevision(orderId);
    if (itemId != null && itemId > 0) {
      _orderRepository.suppressOrderItemIds(orderId, [itemId]);
    }
  }

  void _releaseDeletedLinesConfirmedBy(SessionOrder server) {
    if (server.id <= 0) return;
    final stillOnServer = OrderMapper.productItemIds(server.displayEntries);
    for (final id in _orderRepository.suppressedItemIdsFor(server.id)) {
      if (!stillOnServer.contains(id)) {
        _orderRepository.clearSuppressedOrderItemIds(server.id, itemId: id);
      }
    }
    if (_orderRepository.suppressedItemIdsFor(server.id).isEmpty) {
      _orderRepository.clearSuppressedOrderItemIds(server.id);
    }
  }

  void _invalidateBackgroundApplies() {
    _optimisticSync.invalidateApplies(_optimisticSyncKey);
  }

  /// Delete/cancel sync must never rebuild the visible ticket — only adopt ids
  /// and release suppress flags confirmed by the server.
  void _applyDeleteSyncSilently(SessionOrder updated) {
    if (updated.id > 0) {
      final previousId = orderId ?? _rawSessionOrder?.id ?? 0;
      orderId = updated.id;
      if (previousId > 0 && previousId != updated.id) {
        _orderRepository.clearSuppressedOrderItemIds(previousId);
        _orderRepository.clearPendingLocalDeleteFlag(previousId);
        _orderRepository.clearEmptyShellDisplay(previousId);
      }
    }

    _releaseDeletedLinesConfirmedBy(updated);

    final orderKey = updated.id > 0 ? updated.id : (orderId ?? 0);
    if (orderKey <= 0) return;

    _orderRepository.clearPendingLocalDeleteFlag(orderKey);
    final live = _rawSessionOrder;
    if (live != null && live.products.isNotEmpty) {
      _orderRepository.clearEmptyShellDisplay(orderKey);
      return;
    }
    if (live == null || live.products.isEmpty) {
      _orderRepository.rememberEmptyShellDisplay(orderKey);
    }
  }

  bool _shouldPreferLiveTicket(
    SessionOrder live,
    SessionOrder updated,
    Set<int> suppress,
  ) {
    final liveCount = OrderMapper.productEntryCount(live.displayEntries);
    final updatedCount =
        OrderMapper.productEntryCount(updated.displayEntries);

    if (OrderMapper.hasOptimisticProductEntries(live.displayEntries)) {
      return true;
    }
    if (liveCount > updatedCount) return true;
    if (suppress.isNotEmpty && liveCount <= updatedCount) return true;
    if (OrderMapper.suivreSeparatorCount(live.displayEntries) >
        OrderMapper.suivreSeparatorCount(updated.displayEntries)) {
      return true;
    }
    // Open À SUIVRE with lines under it — API often still parks them on
    // course 1; never let sync flatten them above the divider.
    if (OrderMapper.layoutHasProductsUnderPendingSuivre(live.displayEntries)) {
      return true;
    }
    return false;
  }

  bool _liveItemIdsDiffer(SessionOrder before, SessionOrder after) {
    List<int> orderedIds(List<OrderDisplayEntry> entries) => [
          for (final entry in entries)
            if (entry.type == OrderDisplayEntryType.product)
              entry.itemId ?? 0,
        ];
    final beforeIds = orderedIds(before.displayEntries);
    final afterIds = orderedIds(after.displayEntries);
    if (beforeIds.length != afterIds.length) return true;
    for (var i = 0; i < beforeIds.length; i++) {
      if (beforeIds[i] != afterIds[i]) return true;
    }
    return false;
  }

  /// Apply a background sync result without flashing stale server data.
  ///
  /// Local ticket wins while deletes/adds race. Suppressed item ids are always
  /// stripped from whatever the API returns before it touches the UI.
  void _applySyncedOrder(SessionOrder updated) {
    // Always adopt a real server id from sync — delete-all may recreate the
    // order and a stale live.id must not win (causes ORDER ID not found).
    if (updated.id > 0) {
      final previousId = orderId ?? _rawSessionOrder?.id ?? 0;
      orderId = updated.id;
      _deferDetailFetch = false;
      if (previousId > 0 && previousId != updated.id) {
        _orderRepository.clearSuppressedOrderItemIds(previousId);
        _orderRepository.clearPendingLocalDeleteFlag(previousId);
        _orderRepository.clearEmptyShellDisplay(previousId);
      }
    }

    final live = _rawSessionOrder;
    final suppress = _suppressDeletedItemIds;
    final orderKey = updated.id > 0 ? updated.id : (live?.id ?? 0);
    final pendingDelete = orderKey > 0 &&
        _orderRepository.hasPendingLocalDelete(orderKey);
    final liveCount = live == null
        ? 0
        : OrderMapper.productEntryCount(live.displayEntries);
    final updatedCount =
        OrderMapper.productEntryCount(updated.displayEntries);
    final adoptingNewServerLines = suppress.isEmpty &&
        !pendingDelete &&
        live != null &&
        updatedCount > liveCount &&
        (OrderMapper.sectionDividerCount(live.displayEntries) > 0 ||
            OrderMapper.hasOptimisticProductEntries(live.displayEntries) ||
            OrderMapper.layoutHasTrailingPendingSuivre(live.displayEntries) ||
            OrderMapper.layoutHasProductsUnderPendingSuivre(
              live.displayEntries,
            ));

    // Waiter's current ticket wins — patch server ids only, never relayout.
    if (live != null && _shouldPreferLiveTicket(live, updated, suppress)) {
      _releaseDeletedLinesConfirmedBy(updated);
      if (orderKey > 0) {
        _orderRepository.clearPendingLocalDeleteFlag(orderKey);
        if (live.products.isNotEmpty) {
          _orderRepository.clearEmptyShellDisplay(orderKey);
        }
      }

      final patched = OrderMapper.mergeLiveWithPendingSuivreAdds(
        server: updated,
        live: live,
        selectedSuivreSectionIndex: selectedSuivreSection.value,
        preferAdoptingNewServerLines: adoptingNewServerLines,
        suppressItemIds: suppress,
      );
      if (_liveItemIdsDiffer(live, patched) ||
          OrderMapper.suivreSeparatorCount(live.displayEntries) !=
              OrderMapper.suivreSeparatorCount(patched.displayEntries)) {
        _syncOrderInSession(
          patched,
          orderNumber,
          displayEntriesOverride: patched.displayEntries,
        );
      }
      return;
    }

    // No-op when the visible ticket already matches — avoid GetX rebuild storms.
    if (live != null &&
        live.id == updated.id &&
        liveCount == updatedCount &&
        suppress.isEmpty &&
        !pendingDelete &&
        OrderMapper.suivreSeparatorCount(live.displayEntries) ==
            OrderMapper.suivreSeparatorCount(updated.displayEntries) &&
        OrderMapper.demandeSeparatorCount(live.displayEntries) ==
            OrderMapper.demandeSeparatorCount(updated.displayEntries) &&
        live.total == updated.total &&
        !_liveItemIdsDiffer(live, updated)) {
      _releaseDeletedLinesConfirmedBy(updated);
      return;
    }

    // Live ticket already empty after delete — never refill from a stale GET
    // while delete suppress ids are still active.
    final emptyShell = orderKey > 0 &&
        _orderRepository.shouldDisplayAsEmptyCreateShell(orderKey);
    if (liveCount == 0 &&
        (suppress.isNotEmpty || pendingDelete) &&
        updatedCount > 0) {
      return;
    }
    if (liveCount == 0 && emptyShell && updatedCount > 0) {
      _orderRepository.clearEmptyShellDisplay(orderKey);
    }
    if (liveCount == 0 && (suppress.isNotEmpty || pendingDelete)) {
      if (updatedCount == 0) {
        _releaseDeletedLinesConfirmedBy(updated);
        _orderRepository.clearSuppressedOrderItemIds(orderKey);
        _orderRepository.clearPendingLocalDeleteFlag(orderKey);
        final empty = updated.copyWith(
          products: const [],
          displayEntries: const [],
          itemCount: 0,
          total: OrderMapper.formatPrice('0'),
        );
        _syncOrderInSession(
          empty,
          orderNumber,
          displayEntriesOverride: empty.displayEntries,
        );
      }
      return;
    }

    // Prefer live when it already has newer adds and the sync payload is empty.
    SessionOrder base;
    if (updatedCount == 0 && liveCount > 0) {
      base = live!;
    } else {
      base = OrderMapper.mergeLiveWithPendingSuivreAdds(
        server: updated,
        live: live ?? updated,
        selectedSuivreSectionIndex: selectedSuivreSection.value,
        preferAdoptingNewServerLines: adoptingNewServerLines,
        suppressItemIds: suppress,
      );
      if (suppress.isNotEmpty) {
        base = OrderMapper.mergeLiveOptimisticDetail(
          server: base,
          live: live ?? base,
          suppressItemIds: suppress,
        );
      }
    }
    // Hard guarantee: deleted ids never re-enter the ticket from any response.
    var toShow = base;

    if (toShow.products.isEmpty && toShow.id > 0) {
      _orderRepository.rememberEmptyShellDisplay(toShow.id);
    } else if (toShow.id > 0) {
      _orderRepository.clearEmptyShellDisplay(toShow.id);
    }

    _releaseDeletedLinesConfirmedBy(updated);

    // Skip rebuild when layout already matches live (prevents jump).
    if (live != null &&
        OrderMapper.productEntryCount(live.displayEntries) ==
            OrderMapper.productEntryCount(toShow.displayEntries) &&
        OrderMapper.suivreSeparatorCount(live.displayEntries) ==
            OrderMapper.suivreSeparatorCount(toShow.displayEntries) &&
        OrderMapper.demandeSeparatorCount(live.displayEntries) ==
            OrderMapper.demandeSeparatorCount(toShow.displayEntries) &&
        !_liveItemIdsDiffer(live, toShow)) {
      return;
    }

    _syncOrderInSession(
      toShow,
      orderNumber,
      displayEntriesOverride: toShow.displayEntries,
    );
  }

  /// Session row without empty-shell masking (sync/merge must see real lines).
  SessionOrder? get _rawSessionOrder {
    if (Get.isRegistered<SessionController>()) {
      final raw = Get.find<SessionController>().findOrder(
        orderNumber: orderNumber,
        orderId: orderId,
      );
      if (raw != null) return raw;
    }
    return seedOrder;
  }

  /// Lift empty-shell lock before an optimistic add.
  ///
  /// Do **not** clear suppressed delete ids here — a quick add must not let a
  /// racing GET/PUT resurrect a line the waiter just removed.
  void _prepareForNewAdd() {
    final id = orderId ?? _rawSessionOrder?.id ?? seedOrder?.id;
    if (id == null || id <= 0) return;
    _orderRepository.clearEmptyShellDisplay(id);
    _orderRepository.clearPendingLocalDeleteFlag(id);
    _orderRepository.bumpDetailRevision(id);
  }

  /// Drop in-flight delete applies when the waiter starts adding after deletes.
  void _invalidateDeleteAppliesIfNeeded() {
    final id = orderId ?? _rawSessionOrder?.id ?? 0;
    if (id > 0 &&
        (_orderRepository.hasPendingLocalDelete(id) ||
            _suppressDeletedItemIds.isNotEmpty)) {
      _invalidateBackgroundApplies();
    }
  }

  /// Keep catalog highlight in sync with the real ticket.
  void _reconcileCatalogSelection({SessionOrder? source}) {
    final current = source ?? _rawSessionOrder;
    if (current == null || current.products.isEmpty) {
      selectedProductId.value = null;
      selectedOrderLineIndex.value = null;
      return;
    }

    final selectedId = selectedProductId.value;
    if (selectedId != null) {
      final stillInOrder = current.products.any((line) {
        final catalog = catalogProductByName(line.name);
        return catalog?.id == selectedId;
      });
      if (!stillInOrder) {
        selectedProductId.value = null;
      }
    }

    final lineIndex = selectedOrderLineIndex.value;
    if (lineIndex != null &&
        (lineIndex < 0 || lineIndex >= current.products.length)) {
      selectedOrderLineIndex.value = null;
    }
  }

  bool isSuivreSectionCollapsed(int sectionIndex) =>
      collapsedSuivreSections.contains(sectionIndex);

  bool isMenuLineExpanded(int lineIndex) =>
      expandedMenuLineIndices.contains(lineIndex);

  void toggleMenuLineExpansion(int lineIndex) {
    if (expandedMenuLineIndices.contains(lineIndex)) {
      expandedMenuLineIndices.remove(lineIndex);
    } else {
      expandedMenuLineIndices.add(lineIndex);
    }
    expandedMenuLineIndices.refresh();
    orderUiRevision.value++;
  }

  /// Tap on a product row: select it, and toggle menu choices expand/collapse.
  void onOrderLineRowTap(int lineIndex, OrderProduct product) {
    selectOrderLine(lineIndex, product);
    if (product.hasMenuItems) {
      toggleMenuLineExpansion(lineIndex);
    }
  }

  Future<void> editOrderLineComment(
    int lineIndex, {
    BuildContext? context,
  }) async {
    if (_blockIfOrderOffered()) return;
    if (!canEditOrderLineComment(lineIndex)) {
      AppSnackbar.show(
        'Message verrouillé',
        'Le message ne peut plus être modifié après l\'envoi en cuisine.',
        snackPosition: SnackPosition.BOTTOM,
        duration: const Duration(seconds: 3),
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final current = order;
    if (current == null ||
        lineIndex < 0 ||
        lineIndex >= current.products.length) {
      return;
    }

    final product = current.products[lineIndex];
    await MenuMessageTypingDialog.show(
      context: context,
      itemLabel: product.name,
      initialMessage: product.message ?? '',
      onSave: (message) => unawaited(
        _saveOrderLineComment(lineIndex: lineIndex, comment: message),
      ),
    );
  }



  // ── Seat tabs ────────────────────────────────────────────────────────────

  /// Seat that receives new items (`seat_orders[].seat_number`).
  final selectedSeat = 1.obs;

  /// Seats added in the UI that have no item yet (the API drops empty seats,
  /// so they are created with their first item).
  final extraSeats = <int>{}.obs;

  List<int> get seatNumbers {
    final seats = <int>{1, ...extraSeats};
    for (final product in order?.products ?? const <OrderProduct>[]) {
      if (product.seatNumber > 0) seats.add(product.seatNumber);
    }
    return seats.toList()..sort();
  }

  bool get hasMultipleSeats => seatNumbers.length > 1;

  bool seatHasItems(int seat) {
    for (final product in order?.products ?? const <OrderProduct>[]) {
      if (product.seatNumber == seat) return true;
    }
    return false;
  }

  /// New items follow the selected seat only once a second seat exists, so
  /// single-seat tickets behave exactly as before.
  /// Menu choices / pending flag / seat changed on a line (same totals).
  bool _lineMenuOrSeatDiffer(SessionOrder a, SessionOrder b) {
    for (var i = 0; i < a.products.length && i < b.products.length; i++) {
      final left = a.products[i];
      final right = b.products[i];
      if (left.seatNumber != right.seatNumber ||
          left.isStillMenuMissing != right.isStillMenuMissing ||
          left.menuItems.length != right.menuItems.length) {
        return true;
      }
    }
    return false;
  }

  void _applySeatPreference() {
    if (!seatNumbers.contains(selectedSeat.value)) selectedSeat.value = 1;
    OrderMapper.preferredSeatNumber =
        hasMultipleSeats ? selectedSeat.value : null;
  }

  void selectSeat(int seat) {
    if (!seatNumbers.contains(seat)) return;
    selectedSeat.value = seat;
    _applySeatPreference();
    orderUiRevision.value++;
  }

  /// "Add seat": next `seat_number`, starting at Course 1. Allowed only when
  /// the previous seat already holds at least one item.
  void addSeat() {
    if (_blockIfOrderOffered()) return;
    final seats = seatNumbers;
    final last = seats.last;
    if (!seatHasItems(last)) {
      AppSnackbar.show(
        'Siège vide',
        'Ajoutez d\'abord un article au siège $last avant d\'ajouter un siège.',
        snackPosition: SnackPosition.BOTTOM,
        duration: const Duration(seconds: 3),
        margin: const EdgeInsets.all(16),
      );
      return;
    }
    final next = last + 1;
    extraSeats.add(next);
    selectedSeat.value = next;
    _applySeatPreference();
    orderUiRevision.value++;
  }

  /// Rows of the selected seat only (dividers kept where they frame its lines).
  List<OrderDisplayEntry> entriesForSelectedSeat(
    List<OrderDisplayEntry> entries,
  ) {
    if (!hasMultipleSeats) return entries;
    final seat = selectedSeat.value;
    final result = <OrderDisplayEntry>[];
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      if (entry.isSectionDivider) {
        var ownProducts = 0;
        var anyProducts = 0;
        var isLastDivider = true;
        for (var j = i + 1; j < entries.length; j++) {
          final next = entries[j];
          if (next.isSectionDivider) {
            isLastDivider = false;
            break;
          }
          if (next.type == OrderDisplayEntryType.product) {
            anyProducts++;
            if ((next.product?.seatNumber ?? 1) == seat) ownProducts++;
          }
        }
        if (ownProducts > 0 || (isLastDivider && anyProducts == 0)) {
          result.add(entry);
        }
        continue;
      }
      if (entry.type == OrderDisplayEntryType.product &&
          (entry.product?.seatNumber ?? 1) != seat) {
        continue;
      }
      result.add(entry);
    }
    return result;
  }

  /// Only unsent lines can change seat.
  bool canMoveLineToSeat(int lineIndex) =>
      hasMultipleSeats && !_orderOfferedCached && !_isSentKitchenLine(lineIndex);

  /// Index of the local draft behind an unsynced line (same product, in order).
  int? _draftIndexForLine(SessionOrder current, int lineIndex, int productId) {
    var ordinal = 0;
    for (final e in current.displayEntries) {
      if (e.type != OrderDisplayEntryType.product) continue;
      if ((e.itemId ?? 0) > 0) continue;
      final idx = e.lineIndex;
      if (idx == null || idx >= lineIndex) continue;
      final other = e.product ?? current.products[idx];
      if (catalogProductByName(other.name)?.id == productId) ordinal++;
    }
    var seen = 0;
    for (var d = 0; d < _localDraftLines.length; d++) {
      if (_localDraftLines[d].productId != productId) continue;
      if (seen == ordinal) return d;
      seen++;
    }
    return null;
  }

  /// Latest course already used on [seat] (1 for an empty seat).
  int _latestCourseForSeat(int seat) {
    var latest = 0;
    for (final e in order?.displayEntries ?? const <OrderDisplayEntry>[]) {
      if (e.type != OrderDisplayEntryType.product) continue;
      if ((e.product?.seatNumber ?? 1) != seat) continue;
      final course = e.courseNumber ?? 1;
      if (course > latest) latest = course;
    }
    return latest > 0 ? latest : 1;
  }

  /// Move an unsent line to [seat] (courses restart per seat).
  void moveLineToSeat(int lineIndex, int seat) {
    if (_blockIfOrderOffered()) return;
    final current = order;
    if (current == null ||
        lineIndex < 0 ||
        lineIndex >= current.products.length ||
        !seatNumbers.contains(seat)) {
      return;
    }
    final line = current.products[lineIndex];
    if (line.seatNumber == seat) return;
    if (!canMoveLineToSeat(lineIndex)) {
      AppSnackbar.show(
        'Déplacement impossible',
        'Un article déjà envoyé ne peut pas changer de siège.',
        snackPosition: SnackPosition.BOTTOM,
        duration: const Duration(seconds: 3),
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final catalog = catalogProductByName(line.name);
    final draftIndex = catalog == null
        ? null
        : _draftIndexForLine(current, lineIndex, catalog.id);
    if (draftIndex == null) {
      AppSnackbar.show('Erreur', 'Article introuvable pour le déplacement.');
      return;
    }

    _localDraftLines[draftIndex] = _localDraftLines[draftIndex].copyWith(
      seatNumber: seat,
      courseNumber: _latestCourseForSeat(seat),
    );
    final predicted = OrderMapper.predictAfterSeatChangeAtIndex(
      current: current,
      lineIndex: lineIndex,
      seatNumber: seat,
    );
    _syncOrderInSession(
      predicted,
      orderNumber,
      displayEntriesOverride: predicted.displayEntries,
    );
    orderUiRevision.value++;
  }

  /// "Choix en attente": reopen a composed line's menu and add missing choices.
  ///
  /// Choices already on the server (sent) are locked — only additions are
  /// allowed. The full `menu_selections` list is re-sent (backend replace-sync)
  /// with a recalculated `is_still_menu_missing`.
  Future<void> openPendingMenuChoices(int lineIndex) async {
    if (_blockIfOrderOffered()) return;
    final current = order;
    if (current == null ||
        lineIndex < 0 ||
        lineIndex >= current.products.length) {
      return;
    }
    final line = current.products[lineIndex];

    OrderDisplayEntry? entry;
    for (final e in current.displayEntries) {
      if (e.type == OrderDisplayEntryType.product && e.lineIndex == lineIndex) {
        entry = e;
        break;
      }
    }

    final catalog = catalogProductByName(line.name);
    final serverOrderId = resolvedOrderId;
    final serverBacked = (entry?.itemId ?? 0) > 0 &&
        serverOrderId != null &&
        serverOrderId > 0 &&
        !current.isLocalOnly;

    int? productId = catalog?.id;
    var existing = <Map<String, dynamic>>[];
    int? draftIndex;

    if (serverBacked) {
      try {
        final detail = await _orderRepository.readOrderDetailMap(serverOrderId);
        final item = OrderMapper.visibleLineItemAtIndex(detail, lineIndex);
        if (item == null) {
          AppSnackbar.show('Erreur', 'Article introuvable sur la commande.');
          return;
        }
        final product = item['product'];
        final serverProductId = product is Map
            ? (product['id'] as num?)?.toInt()
            : (item['product_id'] as num?)?.toInt();
        if (serverProductId == null ||
            (productId != null && serverProductId != productId)) {
          AppSnackbar.show(
            'Erreur',
            'La commande a changé. Réessayez dans un instant.',
          );
          return;
        }
        productId = serverProductId;
        final raw = item['menu_selections'];
        existing = raw is List
            ? raw.whereType<Map>().map(Map<String, dynamic>.from).toList()
            : <Map<String, dynamic>>[];
      } on ApiException catch (e) {
        AppSnackbar.show('Erreur', e.message);
        return;
      } catch (_) {
        AppSnackbar.show('Erreur', 'Impossible de charger les choix du menu.');
        return;
      }
    } else {
      if (productId == null) {
        AppSnackbar.show('Erreur', 'Menu introuvable pour cet article.');
        return;
      }
      draftIndex = _draftIndexForLine(current, lineIndex, productId);
      if (draftIndex == null) {
        AppSnackbar.show('Erreur', 'Choix du menu introuvables pour cet article.');
        return;
      }
      existing = List<Map<String, dynamic>>.from(
        _localDraftLines[draftIndex].menuSelections,
      );
    }

    CatalogProductModel menuProduct = catalog != null && catalog.id == productId
        ? catalog
        : products.firstWhere(
            (p) => p.id == productId,
            orElse: () => CatalogProductModel(
              id: productId!,
              name: line.name,
              price: '0',
              categoryId: 0,
              categoryName: '',
              isComposed: true,
              isActive: true,
            ),
          );
    try {
      if (menuProduct.menuCategories.isEmpty) {
        menuProduct = await _catalogRepository.resolveProductWithMenuCategories(
          productId,
        );
      }
    } catch (_) {
      AppSnackbar.show('Erreur', 'Impossible de charger le menu.');
      return;
    }
    if (menuProduct.menuCategories.isEmpty) {
      AppSnackbar.show('Erreur', 'Ce menu n\'a pas de catégories configurées.');
      return;
    }

    final preset = MenuMapper.presetFromProduct(menuProduct, badgeNumber: 1);
    String keyOf(Object? categoryId, Object? productId) =>
        '${(categoryId as num?)?.toInt()}_${(productId as num?)?.toInt()}';

    final existingKeys = {
      for (final s in existing)
        keyOf(s['menu_category_id'], s['selected_product_id']),
    };
    final initial = <int, List<MenuItem>>{};
    final presetKeys = <String>{};
    for (final category in preset.categories) {
      for (final item in category.items) {
        final key = keyOf(item.menuCategoryId, item.productId);
        presetKeys.add(key);
        if (existingKeys.contains(key)) {
          initial.putIfAbsent(category.number, () => <MenuItem>[]).add(item);
        }
      }
    }

    final result = await Get.toNamed(
      AppRoutes.menu,
      arguments: {
        'table': orderNumber,
        'presetMenu': preset,
        'choiceNumber': 1,
        'returnToSelection': true,
        'initialSelections': initial,
        // Sent choices stay: only additions are allowed.
        if (serverBacked) 'lockedSelections': initial,
      },
    );
    if (result is! MenuActiveSelection) return;

    for (final category in result.menu.categories) {
      if (category.items.isEmpty) continue;
      final count = result.selectedItemsByCourse[category.number]?.length ?? 0;
      if (!category.allowsSelectionCount(count)) {
        final min = category.effectiveMin;
        final max = category.effectiveMax;
        final range = max == null
            ? 'au moins $min'
            : (min == max ? '$min' : '$min–$max');
        AppSnackbar.show(
          'Sélection incomplète',
          'Choisissez $range article(s) pour ${category.label}.',
        );
        return;
      }
    }

    final chosen = result.allSelectedItems;
    final chosenKeys = {
      for (final i in chosen) keyOf(i.menuCategoryId, i.productId),
    };
    final kept = [
      for (final s in existing)
        if (!presetKeys.contains(
              keyOf(s['menu_category_id'], s['selected_product_id']),
            ) ||
            chosenKeys.contains(
              keyOf(s['menu_category_id'], s['selected_product_id']),
            ))
          s,
    ];
    final added = MenuMapper.menuSelectionsFromItems(
      chosen.where(
        (i) => !existingKeys.contains(keyOf(i.menuCategoryId, i.productId)),
      ),
    );
    if (added.isEmpty && kept.length == existing.length) return;

    final finalSelections = [...kept, ...added];
    double supplementOf(List<Map<String, dynamic>> list) => list.fold<double>(
          0,
          (sum, s) => sum + MenuMapper.selectionSupplement(preset, s),
        );
    final deltaPerUnit = supplementOf(finalSelections) - supplementOf(existing);
    final stillMissing = MenuMapper.hasPendingChoices(preset, finalSelections);
    final qty = int.tryParse(line.quantity) ?? 1;

    final labels = serverBacked
        ? [...line.menuItems, ...OrderMapper.menuSelectionLabelsFromMaps(added)]
        : OrderMapper.menuSelectionLabelsFromMaps(finalSelections);

    _prepareForNewAdd();
    final snapshot = OrderOptimisticSync.deepSnapshot(current);
    final predicted = OrderMapper.predictAfterMenuChoicesAtIndex(
      current: current,
      lineIndex: lineIndex,
      menuItems: labels,
      deltaTotal: deltaPerUnit * (qty < 1 ? 1 : qty),
      isStillMenuMissing: stillMissing,
    );
    _syncOrderInSession(
      predicted,
      orderNumber,
      displayEntriesOverride: predicted.displayEntries,
    );
    orderUiRevision.value++;

    if (!serverBacked) {
      final d = draftIndex!;
      _localDraftLines[d] = _localDraftLines[d].copyWith(
        menuSelections: finalSelections,
        unitPrice: _localDraftLines[d].unitPrice + deltaPerUnit,
        isStillMenuMissing: stillMissing,
      );
      return;
    }

    final id = serverOrderId;
    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: snapshot,
      apply: (updated) {
        if (updated.id > 0) orderId = updated.id;
        _syncOrderInSession(updated, orderNumber);
      },
      sync: () async {
        final updated =
            await _orderRepository.updateOrderLineMenuSelectionsAtIndex(
          orderId: id,
          lineIndex: lineIndex,
          expectedProductId: productId!,
          menuSelections: finalSelections,
          supplementDeltaPerUnit: deltaPerUnit,
          isStillMenuMissing: stillMissing,
        );
        if (updated.id > 0) orderId = updated.id;
        return updated;
      },
      recover: (snap) async {
        try {
          return await _orderRepository.getOrderDetail(
            id,
            previousDisplayEntries: snap.displayEntries,
          );
        } catch (_) {
          return snap;
        }
      },
      onError: (error) =>
          _showOptimisticMutationError('ajouter les choix du menu', error),
    );
  }

  Future<void> _saveOrderLineComment({
    required int lineIndex,
    required String comment,
  }) async {
    if (!canEditOrderLineComment(lineIndex)) return;
    final current = order;
    if (current == null ||
        lineIndex < 0 ||
        lineIndex >= current.products.length) {
      return;
    }

    final trimmed = comment.trim();
    final snapshot = OrderOptimisticSync.deepSnapshot(current);
    final updatedProducts = [...current.products];
    updatedProducts[lineIndex] = current.products[lineIndex].copyWith(
      message: trimmed.isEmpty ? null : trimmed,
      clearMessage: trimmed.isEmpty,
    );
    final updatedEntries = [
      for (final entry in current.displayEntries)
        if (entry.type == OrderDisplayEntryType.product &&
            entry.lineIndex == lineIndex &&
            entry.product != null)
          OrderDisplayEntry.product(
            product: entry.product!.copyWith(
              message: trimmed.isEmpty ? null : trimmed,
              clearMessage: trimmed.isEmpty,
            ),
            lineIndex: lineIndex,
            sectionIndex: entry.sectionIndex ?? 0,
            courseNumber: entry.courseNumber,
            itemId: entry.itemId,
          )
        else
          entry,
    ];
    final optimistic = current.copyWith(
      products: updatedProducts,
      displayEntries: updatedEntries,
    );

    _syncOrderInSession(
      optimistic,
      orderNumber,
      displayEntriesOverride: updatedEntries,
    );

    if (lineIndex >= 0 && lineIndex < _localDraftLines.length) {
      _localDraftLines[lineIndex] = _localDraftLines[lineIndex].copyWith(
        comment: trimmed,
      );
    }

    if (_mutationsAreLocalOnly || _isLocalDraft) return;

    final id = resolvedOrderId ?? await _ensureResolvedOrderId();
    if (id == null || id <= 0) return;

    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: snapshot,
      apply: (updated) {
        if (updated.id > 0) orderId = updated.id;
        _syncOrderInSession(updated, orderNumber);
      },
      sync: () async {
        final updated = await _orderRepository.updateOrderLineCommentAtIndex(
          orderId: id,
          lineIndex: lineIndex,
          comment: trimmed,
        );
        if (updated.id > 0) orderId = updated.id;
        return updated;
      },
      recover: (snap) async {
        try {
          return await _orderRepository.getOrderDetail(
            id,
            previousDisplayEntries: snap.displayEntries,
          );
        } catch (_) {
          return snap;
        }
      },
      onError: (error) =>
          _showOptimisticMutationError('enregistrer le message', error),
    );
  }

  bool isSuivreSectionSelected(int sectionIndex) =>
      selectedSuivreSection.value == sectionIndex;

  bool isSelectedSectionRequestable(List<OrderDisplayEntry> entries) {
    final sectionIndex = selectedSuivreSection.value;
    if (sectionIndex == null || sectionIndex <= 0) return false;

    for (final entry in entries) {
      if (entry.type == OrderDisplayEntryType.suivreSeparator &&
          entry.sectionIndex == sectionIndex) {
        return true;
      }
      if (entry.type == OrderDisplayEntryType.demandeSeparator &&
          entry.sectionIndex == sectionIndex) {
        return false;
      }
    }

    return false;
  }

  void selectSuivreSection(int sectionIndex) {
    selectedSuivreSection.value = sectionIndex;
    collapsedSuivreSections.remove(sectionIndex);
    collapsedSuivreSections.refresh();
    suivreUiRevision.value++;
  }

  void toggleSuivreSection(int sectionIndex) {
    if (collapsedSuivreSections.contains(sectionIndex)) {
      collapsedSuivreSections.remove(sectionIndex);
    } else {
      collapsedSuivreSections.add(sectionIndex);
    }
    collapsedSuivreSections.refresh();
    suivreUiRevision.value++;
  }

  @override
  void onInit() {
    super.onInit();
    OrderMapper.preferredSeatNumber = null;
    final args = Get.arguments;
    orderNumber = (args is Map ? args['orderNumber'] as String? : null) ?? '';
    final rawId = args is Map ? args['orderId'] : null;
    orderId = rawId is int ? rawId : (rawId is num ? rawId.toInt() : null);
    final rawTableId = args is Map ? args['tableId'] : null;
    tableId = rawTableId is int
        ? rawTableId
        : (rawTableId is num ? rawTableId.toInt() : null);
    _deferDetailFetch = args is Map && args['deferDetailFetch'] == true;
    final rawSeed = args is Map ? args['seedOrder'] : null;
    if (rawSeed is SessionOrder) {
      seedOrder = rawSeed;
      if ((orderId == null || orderId! <= 0) && rawSeed.id > 0) {
        orderId = rawSeed.id;
      }
      if (orderNumber.isEmpty) {
        orderNumber = rawSeed.number;
      }
      if ((orderId == null || orderId! <= 0) && rawSeed.isLocalOnly) {
        _deferDetailFetch = true;
      }
      // Remote ticket already exists on the server (prior Send) → later Send
      // uses PUT. Lock existing lines; newly added local lines stay removable.
      if (!rawSeed.isLocalOnly) {
        _didCompleteKitchenSend = true;
        _rememberSentKitchenLines(
          OrderMapper.ensureSessionDisplayHydrated(rawSeed),
        );
      }
    }
    if (_deferDetailFetch) {
      _didCompleteKitchenSend = false;
      _sentKitchenLineKeys.clear();
    }
    logOrderFlow(
      'TableDetailsController.onInit table=$orderNumber '
      'orderId=${orderId ?? 'none'} tableId=${tableId ?? 'none'} '
      'deferDetailFetch=$_deferDetailFetch '
      'hasSeed=${seedOrder != null}',
    );

    _loadCatalog();
    unawaited(stockVisual.loadLimits());
    // Seed path: resolve offered flag once without waiting for network.
    if (orderId != null && orderId! > 0) {
      _refreshOrderOfferedCache();
    }
    unawaited(_bootstrapOrder());
  }

  Future<void> _bootstrapOrder() async {
    // New local draft (create → details): never resolve a stale remote id.
    // That GET often returns "The order id not found" (e.g. after offer/retire).
    if (_deferDetailFetch || _isLocalDraft) return;

    await _ensureResolvedOrderId();
    final resolved = resolvedOrderId;
    if (resolved != null && resolved > 0) {
      await _refreshOrder(openSession: true);
      _refreshKitchenSentFlag(order);
      return;
    }
    await _refreshOrder();
    _refreshKitchenSentFlag(order);
  }

  Future<void> _loadCatalog() async {
    isCatalogLoading.value = true;
    catalogError.value = null;

    try {
      final loadedTree = await _catalogRepository.getCategoryTree();
      // Cache-first — full products/list refresh runs in background.
      final loadedProducts = await _catalogRepository.getProducts();
      categoryRoots.assignAll(loadedTree);
      products.assignAll(loadedProducts);
      // Cache can be stale (menu added/changed in back office): swap in the
      // fresh list once the background refresh lands.
      final pendingRefresh = _catalogRepository.lastProductsRefresh;
      if (pendingRefresh != null) {
        unawaited(pendingRefresh.then((fresh) {
          if (fresh != null && fresh.isNotEmpty) products.assignAll(fresh);
        }));
      }
      categoryPath.clear();
      if (selectedCategoryIndex.value >= currentLevelCategories.length) {
        selectedCategoryIndex.value = 0;
      }
    } on ApiException catch (e) {
      catalogError.value = e.message;
    } catch (_) {
      catalogError.value = 'Impossible de charger le menu.';
    } finally {
      isCatalogLoading.value = false;
    }
  }

  Future<void> _refreshOrder({
    List<OrderDisplayEntry>? layoutBeforeNav,
    bool openSession = false,
  }) async {
    // Don't refresh over a debounce window that hasn't POSTed yet.
    if (!_mutationsAreLocalOnly && _queuedSimpleAdds.isNotEmpty) {
      _flushQueuedSimpleAddsNow();
    }
    if (_optimisticSync.hasPending(_optimisticSyncKey)) return;
    // Local delete still syncing — don't pull a fatter stale ticket over it.
    final liveId = orderId ?? _rawSessionOrder?.id;
    if (liveId != null &&
        liveId > 0 &&
        _orderRepository.hasPendingLocalDelete(liveId)) {
      return;
    }
    if (isAddingProduct.value) return;
    if (!Get.isRegistered<SessionController>()) return;

    final current = order;
    // Local-only shell has no remote detail yet.
    if (current != null && current.isLocalOnly) return;

    if (current != null && current.id > 0) {
      orderId = current.id;
    }

    // Session list rows are lightweight (total only, no lines). Opening the
    // ticket uses POST /api/orders/:id/open when [openSession] is true.
    await Get.find<SessionController>().loadOrderDetails(
      orderNumber,
      orderId: orderId,
      forceRefresh: true,
      previousDisplayEntries: layoutBeforeNav ?? order?.displayEntries,
      openSession: openSession,
      tableId: tableId,
    );
  }

  /// Presentation-only: empty-shell lock after delete-all (not create-seed hiding).
  SessionOrder forDisplay(SessionOrder raw) {
    var order = raw;
    if (order.id > 0 &&
        Get.isRegistered<OrderRepository>() &&
        _orderRepository.shouldDisplayAsEmptyCreateShell(order.id)) {
      final hasLines =
          order.products.isNotEmpty || order.displayEntries.isNotEmpty;
      if (!hasLines) return order;
      // Optimistic add already wrote lines — do not hide them again.
      _orderRepository.clearEmptyShellDisplay(order.id);
    }

    // Never show DEMANDÉE course rows with no items under them.
    final cleaned = OrderMapper.withoutEmptyDemandeSeparators(
      order.displayEntries,
    );
    if (!identical(cleaned, order.displayEntries) &&
        cleaned.length != order.displayEntries.length) {
      order = order.copyWith(displayEntries: cleaned);
    }
    return order;
  }

  SessionOrder? get order {
    SessionOrder? raw;
    if (Get.isRegistered<SessionController>()) {
      raw = Get.find<SessionController>().findOrder(
        orderNumber: orderNumber,
        orderId: orderId,
      );
    }
    raw ??= seedOrder;
    if (raw == null) return null;
    return forDisplay(OrderMapper.ensureSessionDisplayHydrated(raw));
  }

  int? get resolvedOrderId {
    if (orderId != null && orderId! > 0) return orderId;
    final current = order;
    if (current != null && current.id > 0) return current.id;
    return null;
  }

  /// Cached API order id — no network verification (hot path for optimistic UI).
  int? get _fastResolvedOrderId => resolvedOrderId;

  int get _optimisticSyncKey => orderNumber.hashCode;

  /// Table number as written in the ticket label (keeps leading zeros).
  String? get _parsedTableKey => OrderMapper.tableKeyFromRaw(orderNumber);

  int get _parsedTableNumber {
    final normalized = orderNumber.replaceFirst(RegExp(r'^T'), '').trim();
    return int.tryParse(normalized) ?? 0;
  }

  int get _currentWaiterId {
    if (Get.isRegistered<AuthRepository>()) {
      return Get.find<AuthRepository>().cachedSession?.user.id ?? 0;
    }
    return 0;
  }

  /// Waiter id for send/update payloads.
  ///
  /// Backend: keep the original assigned waiter. Managers adding items must
  /// still send that id (only an explicit waiter change may replace it).
  int get _orderWaiterIdForWrite {
    final fromLive = _rawSessionOrder?.waiterId;
    if (fromLive != null && fromLive > 0) return fromLive;
    final fromSeed = seedOrder?.waiterId;
    if (fromSeed != null && fromSeed > 0) return fromSeed;
    return _currentWaiterId;
  }

  Future<int?> _ensureResolvedOrderId() async {
    if (orderId != null && orderId! > 0) {
      if (await _verifyOrderExists(orderId!)) return orderId;
      // Keep the known id for local-first edits — a flaky GET must not wipe it
      // (that blocked menu add with "Commande introuvable").
      if (_mutationsAreLocalOnly) return orderId;
      orderId = null;
    }

    final current = order;
    if (current != null && current.id > 0) {
      if (await _verifyOrderExists(current.id)) {
        orderId = current.id;
        return orderId;
      }
      if (_mutationsAreLocalOnly) {
        orderId = current.id;
        return orderId;
      }
    }

    final resolved =
        await _orderRepository.resolveOrderIdForTableNumber(orderNumber);
    if (resolved == null || resolved <= 0) return null;

    try {
      final previous = order;
      final detail = await _orderRepository.getOrderDetail(
        resolved,
        previousDisplayEntries: previous?.displayEntries,
      );
      orderId = resolved;
      _syncOrderInSession(detail, detail.number);
      return orderId;
    } catch (_) {
      if (_mutationsAreLocalOnly && resolved > 0) {
        orderId = resolved;
        return orderId;
      }
      orderId = null;
      return null;
    }
  }

  Future<bool> _verifyOrderExists(int id) async {
    try {
      await _orderRepository.getOrderDetail(
        id,
        previousDisplayEntries: order?.displayEntries,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  List<CategoryTreeNode> get currentLevelCategories {
    if (categoryPath.isEmpty) return categoryRoots;
    return categoryPath.last.children;
  }

  CategoryTreeNode? get selectedCategory {
    final level = currentLevelCategories;
    if (level.isEmpty) return null;
    final index = selectedCategoryIndex.value;
    if (index < 0 || index >= level.length) return level.first;
    return level[index];
  }

  bool get canNavigateCategoryBack {
    if (categoryPath.isNotEmpty) return true;
    final selected = selectedCategory;
    if (selected == null) return false;
    return _findAncestorChain(selected.id).isNotEmpty;
  }

  List<CategoryTreeNode> _findAncestorChain(int categoryId) {
    List<CategoryTreeNode>? search(
      List<CategoryTreeNode> nodes,
      List<CategoryTreeNode> ancestors,
    ) {
      for (final node in nodes) {
        if (node.id == categoryId) return ancestors;
        if (node.children.isEmpty) continue;
        final found = search(node.children, [...ancestors, node]);
        if (found != null) return found;
      }
      return null;
    }

    return search(categoryRoots.toList(), const []) ?? const [];
  }

  void _applyCategoryLevel({
    required List<CategoryTreeNode> path,
    required CategoryTreeNode selected,
  }) {
    categoryPath.assignAll(path);
    final siblings = path.isEmpty ? categoryRoots : path.last.children;
    final index = siblings.indexWhere((node) => node.id == selected.id);
    selectedCategoryIndex.value = index >= 0 ? index : 0;
  }

  bool get showingChildCategories {
    final category = selectedCategory;
    return category != null && category.hasChildren;
  }

  List<CategoryTreeNode> get childCategoriesForGrid {
    final category = selectedCategory;
    if (category == null || !category.hasChildren) return const [];
    return category.children;
  }

  List<CatalogProductModel> get currentProducts {
    final category = selectedCategory;
    if (category == null || category.hasChildren) return const [];
    return _catalogRepository.productsForCategory(products, category.id);
  }

  CatalogProductModel? catalogProductByName(String orderLineName) {
    final normalized = orderLineName.trim().toUpperCase();
    if (normalized.isEmpty) return null;

    for (final product in products) {
      if (product.name.trim().toUpperCase() == normalized) return product;
    }
    return null;
  }

  CatalogProductModel? get selectedCatalogProduct {
    final id = selectedProductId.value;
    if (id == null) return null;
    for (final product in products) {
      if (product.id == id) return product;
    }
    return null;
  }

  int productQuantityInOrder(
    CatalogProductModel product, {
    SessionOrder? source,
  }) {
    final currentOrder = source ?? order;
    if (currentOrder == null) return 0;
    final normalized = product.name.toUpperCase();
    var total = 0;
    for (final line in currentOrder.products) {
      if (line.name.toUpperCase() == normalized) {
        total += int.tryParse(line.quantity) ?? 0;
      }
    }
    return total;
  }

  bool isProductSelected(CatalogProductModel product) =>
      selectedProductId.value == product.id;

  bool isOrderLineSelected(int lineIndex) =>
      selectedOrderLineIndex.value == lineIndex;

  void selectOrderLine(int lineIndex, OrderProduct line) {
    final catalog = catalogProductByName(line.name);
    if (catalog == null) {
      AppSnackbar.show(
        'Article non sélectionnable',
        'Cet article ne peut pas être modifié via le clavier.',
        snackPosition: SnackPosition.BOTTOM,
        duration: const Duration(seconds: 2),
      );
      return;
    }
    selectedProductId.value = catalog.id;
    selectedOrderLineIndex.value = lineIndex;
  }

  void selectCatalogProduct(CatalogProductModel product) {
    selectedProductId.value = product.id;
    selectedOrderLineIndex.value = null;
  }

  void selectCategory(int index) {
    if (index < 0 || index >= currentLevelCategories.length) return;
    selectedCategoryIndex.value = index;
  }

  void openChildCategory(CategoryTreeNode child) {
    final parent = selectedCategory;
    if (parent == null) return;

    _applyCategoryLevel(
      path: [...categoryPath, parent],
      selected: child,
    );
  }

  void navigateCategoryBack() {
    if (categoryPath.isNotEmpty) {
      final parent = categoryPath.removeLast();
      _applyCategoryLevel(path: categoryPath.toList(), selected: parent);
      return;
    }

    final selected = selectedCategory;
    if (selected == null) return;

    final ancestors = _findAncestorChain(selected.id);
    if (ancestors.isEmpty) return;

    final parent = ancestors.last;
    _applyCategoryLevel(
      path: ancestors.sublist(0, ancestors.length - 1),
      selected: parent,
    );
  }

  /// Category hierarchy first; only leaves the table when already at root.
  Future<void> openMenuSelection() async {
    if (_blockIfOrderOffered()) return;

    showPaymentOptions.value = false;
    final layoutBeforeNav = order?.displayEntries == null
        ? null
        : List<OrderDisplayEntry>.from(order!.displayEntries);
    final suivreSectionBeforeNav = selectedSuivreSection.value;
    // Local-first: keep known orderId even if a verify GET fails. Menu submit
    // is optimistic and must not be blocked by "Commande introuvable".
    final id = resolvedOrderId ?? orderId ?? seedOrder?.id;
    if (id == null || id <= 0) {
      unawaited(_ensureResolvedOrderId());
    }

    final menuResult = await Get.toNamed(
      AppRoutes.menuSelection,
      arguments: {
        'orderNumber': orderNumber,
        if ((resolvedOrderId ?? orderId ?? seedOrder?.id) != null &&
            (resolvedOrderId ?? orderId ?? seedOrder?.id)! > 0)
          'orderId': resolvedOrderId ?? orderId ?? seedOrder?.id,
      },
    );

    if (menuResult is MenuSelectionSubmitResult) {
      unawaited(
        _applyMenuSelectionFromToolbar(
          menuResult,
          suivreSectionIndex: suivreSectionBeforeNav,
        ),
      );
      orderUiRevision.value++;
      return;
    }

    _restoreDisplayLayoutIfNeeded(layoutBeforeNav);
    orderUiRevision.value++;
  }

  Future<void> _applyMenuSelectionFromToolbar(
    MenuSelectionSubmitResult submit, {
    int? suivreSectionIndex,
  }) async {
    _prepareForNewAdd();
    _invalidateDeleteAppliesIfNeeded();

    final product = CatalogProductModel(
      id: submit.productId,
      name: submit.productName,
      price: submit.basePrice.toStringAsFixed(2),
      categoryId: 0,
      categoryName: '',
      isComposed: true,
      isActive: true,
    );

    final allowed = await _ensureStockAllowsAdd(product);
    if (!allowed) return;

    final layoutHints = _rawSessionOrder?.displayEntries ?? order?.displayEntries;
    final rollbackSnapshot = _rawSessionOrder != null
        ? OrderOptimisticSync.deepSnapshot(_rawSessionOrder!)
        : (order != null ? OrderOptimisticSync.deepSnapshot(order!) : null);
    final effectiveSuivreSection =
        suivreSectionIndex ?? selectedSuivreSection.value;

    _applyAddComposedProductToUi(
      product: product,
      menuSelections: submit.menuSelections,
      quantity: submit.quantity < 1 ? 1 : submit.quantity,
      layoutHints: layoutHints,
      comment: submit.comment,
      selectedSuivreSectionIndex: effectiveSuivreSection,
      isStillMenuMissing: submit.isStillMenuMissing,
    );
    _trackLocalDraftAddComposed(
      product: product,
      menuSelections: submit.menuSelections,
      quantity: submit.quantity < 1 ? 1 : submit.quantity,
      comment: submit.comment,
      isStillMenuMissing: submit.isStillMenuMissing,
    );
    stockVisual.consumeLocally(
      product.id,
      submit.quantity < 1 ? 1 : submit.quantity,
    );
    // Local-first: no PUT until Send (same as catalog composed adds).
    if (_mutationsAreLocalOnly || _isLocalDraft) return;

    unawaited(
      _syncAddComposedProductInBackground(
        product: product,
        menuSelections: submit.menuSelections,
        quantity: submit.quantity < 1 ? 1 : submit.quantity,
        rollbackSnapshot: rollbackSnapshot,
        layoutHints: layoutHints,
        comment: submit.comment,
        selectedSuivreSectionIndex: effectiveSuivreSection,
        isStillMenuMissing: submit.isStillMenuMissing,
      ),
    );
  }

  void _restoreDisplayLayoutIfNeeded(List<OrderDisplayEntry>? layout) {
    if (layout == null || layout.isEmpty) return;

    final current = order;
    if (current == null) return;

    final currentSuivreCount =
        OrderMapper.suivreSeparatorCount(current.displayEntries);
    final savedSuivreCount = OrderMapper.suivreSeparatorCount(layout);
    if (savedSuivreCount <= currentSuivreCount) return;

    _syncOrderInSession(
      current.copyWith(displayEntries: layout),
      orderNumber,
      displayEntriesOverride: layout,
    );
  }

  /// Android system back — return to session list (not category navigation).
  /// Menu category up uses the toolbar ↩ icon only.
  Future<void> navigateBackOrExitTable() async {
    if (_isNavigatingBack) return;

    if (showPaymentOptions.value) {
      showPaymentOptions.value = false;
      isBottomPanelExpanded.value = true;
      activeToolbarIcon.value = Icons.grid_view;
      return;
    }

    _isNavigatingBack = true;
    final snapshot = order;
    FocusManager.instance.primaryFocus?.unfocus();
    Get.back();
    _isNavigatingBack = false;

    // Order lines are synced on each edit via [_syncOrderInSession]. Patch the
    // session row after navigation so Android back is not blocked by a heavy
    // list rebuild while the table page is still mounted.
    if (snapshot != null && Get.isRegistered<SessionController>()) {
      scheduleMicrotask(() {
        if (!Get.isRegistered<SessionController>()) return;
        Get.find<SessionController>().updateOrderRow(
          snapshot,
          replaceDetail: true,
        );
      });
    }
  }

  /// After a successful kitchen send / payment, return to the session list.
  void _returnToSessionPage({
    bool skipOrderSnapshot = false,
    bool scrollListToTop = false,
  }) {
    if (!skipOrderSnapshot) {
      final currentOrder = order;
      if (Get.isRegistered<SessionController>() && currentOrder != null) {
        Get.find<SessionController>().updateOrderRow(
          currentOrder,
          replaceDetail: true,
        );
      }
    }
    if (scrollListToTop && Get.isRegistered<SessionController>()) {
      Get.find<SessionController>().listScrollSignal.value++;
    }

    // Prefer popping back to the existing session route. Avoid lone Get.back()
    // after a snackbar — that only dismisses the snackbar.
    if (Get.currentRoute == AppRoutes.session) return;

    Get.until(
      (route) =>
          route.settings.name == AppRoutes.session || route.isFirst,
    );
    if (Get.currentRoute != AppRoutes.session) {
      Get.offNamed(AppRoutes.session);
    }
  }

  void toggleBottomPanel() {
    isBottomPanelExpanded.value = !isBottomPanelExpanded.value;
    if (isBottomPanelExpanded.value) {
      showPaymentOptions.value = false;
      activeToolbarIcon.value = Icons.grid_view;
    } else if (!showPaymentOptions.value) {
      activeToolbarIcon.value = null;
    }
  }

  void togglePaymentOptions() {
    if (!hasPaymentAccess) return;
    final show = !showPaymentOptions.value;
    showPaymentOptions.value = show;
    if (show) {
      stockVisual.isStockVisualMode.value = false;
      isBottomPanelExpanded.value = false;
      activeToolbarIcon.value = Icons.payments_outlined;
      unawaited(_loadPaymentModes(forceRefresh: true));
    } else {
      isBottomPanelExpanded.value = true;
      activeToolbarIcon.value = Icons.grid_view;
    }
  }

  Future<void> _loadPaymentModes({bool forceRefresh = false}) async {
    paymentModesLoading.value = true;
    paymentModesError.value = null;
    try {
      final modes = await _orderRepository.getPaymentModes(
        forceRefresh: forceRefresh,
      );
      paymentModes.assignAll(modes);
      paymentModesReady.value = modes.isNotEmpty;
      if (modes.isEmpty) {
        paymentModesError.value = 'Aucun mode de paiement configuré.';
      }
    } on ApiException catch (e) {
      paymentModesReady.value = false;
      paymentModes.clear();
      paymentModesError.value = e.message;
      lastPaymentModesLoadLog = _orderRepository.lastPaymentModesLog;
    } catch (e) {
      paymentModesReady.value = false;
      paymentModes.clear();
      paymentModesError.value =
          'Impossible de charger les modes de paiement.';
      lastPaymentModesLoadLog =
          '${_orderRepository.lastPaymentModesLog ?? ''}\n$e';
    } finally {
      paymentModesLoading.value = false;
    }
  }

  Future<void> reloadPaymentModes() =>
      _loadPaymentModes(forceRefresh: true);

  String get payableTotalLabel {
    final id = resolvedOrderId;
    if (id != null && id > 0) {
      final fromCache = _orderRepository.payableAmountForOrder(id);
      if (fromCache != null && fromCache > 0) {
        return OrderMapper.formatPaymentAmountDisplay(fromCache);
      }
    }
    return order?.total ?? '—';
  }

  bool get isPaying =>
      payingIsCash.value != null || payingModeId.value != null;

  bool get isPayingCash => payingIsCash.value == true;

  bool get isPayingCard => payingIsCash.value == false;

  bool isPayingMode(int modeId) => payingModeId.value == modeId;

  /// Cash/Card enabled when there is a sent/server ticket, or a local draft in a
  /// zone that allows pay without Send (`require_send_before_payment: false`).
  bool get canPay {
    if (!hasPaymentAccess ||
        isPaying ||
        paymentModesLoading.value ||
        (order?.products.isEmpty ?? true)) {
      return false;
    }

    final entries = order?.displayEntries ?? const <OrderDisplayEntry>[];
    final kitchenReady =
        _didCompleteKitchenSend || _layoutHasServerItemIds(entries);
    final hasServerOrder = (resolvedOrderId ?? 0) > 0;

    if (!Get.isRegistered<SessionController>()) {
      return hasServerOrder && kitchenReady;
    }
    final zone = Get.find<SessionController>().selectedSalesZone.value;
    if (zone != null && zone.requireSendBeforePayment) {
      return hasServerOrder && kitchenReady;
    }

    // Flag false / unknown: local draft can pay (server create runs on confirm).
    return true;
  }

  /// True when cached API detail has `status: "offered"`.
  ///
  /// Kept as a field so ticket-row Obx rebuilds never hit Hive/`jsonDecode`.
  bool _orderOfferedCached = false;

  bool get isOrderOffered => _orderOfferedCached;

  bool get canModifyOrder => !_orderOfferedCached;

  /// True after kitchen send (this session or a reopened remote ticket).
  ///
  /// Remote orders (`id > 0`) count as sent even when display lines lack
  /// server item ids — otherwise waiters without permission still see an
  /// enabled decrease button on API tickets.
  bool get orderSentToKitchen {
    if (_didCompleteKitchenSend) return true;
    if (_deferDetailFetch || _isLocalDraft) return false;
    final current = _rawSessionOrder ?? seedOrder;
    if (current != null && !current.isLocalOnly) return true;
    if ((orderId ?? 0) > 0) return true;
    return false;
  }

  /// `access-annulation-article` — delete/decrease **sent** kitchen lines.
  bool get hasCancelArticleAccess {
    if (!Get.isRegistered<AuthRepository>()) return false;
    return PosPermissions.canCancelSentArticle(
      Get.find<AuthRepository>().cachedSession?.user,
    );
  }

  /// `access-annulation-seat` — cancel À SUIVRE / seat with sent items.
  bool get hasCancelSeatAccess {
    if (!Get.isRegistered<AuthRepository>()) return false;
    return PosPermissions.canCancelSeat(
      Get.find<AuthRepository>().cachedSession?.user,
    );
  }

  /// `access-stock-visual` (or superuser) — manager Stock Visuel UI.
  bool get hasStockVisualAccess {
    if (!Get.isRegistered<AuthRepository>()) return false;
    return PosPermissions.canAccessStockVisual(
      Get.find<AuthRepository>().cachedSession?.user,
    );
  }

  /// `access-print-button` (or superuser) — ticket print control.
  bool get hasPrintTicketAccess {
    if (!Get.isRegistered<AuthRepository>()) return false;
    return PosPermissions.canPrintTicket(
      Get.find<AuthRepository>().cachedSession?.user,
    );
  }

  /// `access-payment-button` (or superuser) — payment toolbar control.
  bool get hasPaymentAccess {
    if (!Get.isRegistered<AuthRepository>()) return false;
    return PosPermissions.canAccessPayment(
      Get.find<AuthRepository>().cachedSession?.user,
    );
  }

  /// `access-offert` (or superuser) — line / table offer.
  bool get hasOffertAccess {
    if (!Get.isRegistered<AuthRepository>()) return false;
    return PosPermissions.canAccessOffert(
      Get.find<AuthRepository>().cachedSession?.user,
    );
  }

  /// Stock Visuel toggle: hidden without permission; disabled when payment open.
  bool get canToggleStockVisual =>
      hasStockVisualAccess && !showPaymentOptions.value && !isOrderOffered;

  bool get isStockVisualMode => stockVisual.isStockVisualMode.value;

  void toggleStockVisualMode() {
    if (!hasStockVisualAccess) return;
    if (showPaymentOptions.value || isOrderOffered) {
      stockVisual.isStockVisualMode.value = false;
      return;
    }
    final next = !stockVisual.isStockVisualMode.value;
    stockVisual.isStockVisualMode.value = next;
    if (next) {
      showPaymentOptions.value = false;
      unawaited(stockVisual.loadLimits());
    }
  }

  int? stockBadgeForProduct(int productId) => stockVisual.badgeFor(productId);

  bool isProductStockBlocked(int productId) =>
      stockVisual.isBlocked(productId);

  static Color stockBadgeColor(int remaining) {
    if (remaining <= 0) return const Color(0xFFE74C3C);
    if (remaining <= 3) return const Color(0xFFE67E22);
    if (remaining <= 5) return const Color(0xFFF1C40F);
    return const Color(0xFF27AE60);
  }

  /// Before send / unsent lines: everyone.
  /// Sent kitchen lines: `access-annulation-article`.
  bool canDeleteOrDecreaseLine(int productIndex) {
    if (!orderSentToKitchen) return true;
    if (!_isSentKitchenLine(productIndex)) return true;
    return hasCancelArticleAccess;
  }

  /// True when [sectionIndex] still contains at least one sent kitchen line.
  bool _suivreSectionHasSentItems(int sectionIndex) {
    final current = order;
    if (current == null) return false;
    for (final entry in current.displayEntries) {
      if (entry.type != OrderDisplayEntryType.product) continue;
      if ((entry.sectionIndex ?? 0) != sectionIndex) continue;
      final line = entry.lineIndex;
      if (line != null && _isSentKitchenLine(line)) return true;
      if ((entry.itemId ?? 0) > 0) return true;
    }
    return false;
  }

  /// Cancel À SUIVRE section: unsent-only sections are free; sent need seat perm.
  bool canCancelSuivreSection(int sectionIndex) {
    if (!_suivreSectionHasSentItems(sectionIndex)) return true;
    return hasCancelSeatAccess;
  }

  /// Message add/edit only for lines not yet sent to kitchen.
  /// Editing a sent line's comment reprints the product on the POS ticket.
  bool canEditOrderLineComment(int productIndex) {
    if (_orderOfferedCached) return false;
    return !_isSentKitchenLine(productIndex);
  }

  bool _blockIfCannotDeleteOrDecreaseAfterSend(int productIndex) {
    if (canDeleteOrDecreaseLine(productIndex)) return false;
    AppSnackbar.show(
      'Action non autorisée',
      'Permission « access-annulation-article » requise pour annuler un '
      'article déjà envoyé en cuisine.',
      snackPosition: SnackPosition.BOTTOM,
      duration: const Duration(seconds: 3),
      margin: const EdgeInsets.all(16),
    );
    return true;
  }

  bool _blockIfCannotCancelSuivreSection(int sectionIndex) {
    if (canCancelSuivreSection(sectionIndex)) return false;
    AppSnackbar.show(
      'Action non autorisée',
      'Permission « access-annulation-seat » requise pour annuler une suite '
      'déjà envoyée en cuisine.',
      snackPosition: SnackPosition.BOTTOM,
      duration: const Duration(seconds: 3),
      margin: const EdgeInsets.all(16),
    );
    return true;
  }

  void _rememberSentKitchenLines(SessionOrder ticket) {
    final hydrated = OrderMapper.ensureSessionDisplayHydrated(ticket);
    _sentKitchenLineKeys
      ..clear()
      ..addAll(_kitchenLineKeysFor(hydrated));
    // Seed sometimes has products but empty/partial display — lock by index.
    if (_sentKitchenLineKeys.isEmpty && hydrated.products.isNotEmpty) {
      for (var i = 0; i < hydrated.products.length; i++) {
        final name = hydrated.products[i].name.trim().toUpperCase();
        _sentKitchenLineKeys.add('local:$i:$name');
      }
    }
  }

  Iterable<String> _kitchenLineKeysFor(SessionOrder ticket) sync* {
    for (final entry in ticket.displayEntries) {
      if (entry.type != OrderDisplayEntryType.product) continue;
      final key = _kitchenLineKey(entry);
      if (key != null) yield key;
    }
  }

  String? _kitchenLineKey(OrderDisplayEntry entry) {
    if (entry.type != OrderDisplayEntryType.product) return null;
    final id = entry.itemId ?? 0;
    if (id > 0) return 'id:$id';
    final name = entry.product?.name.trim().toUpperCase() ?? '';
    final line = entry.lineIndex ?? -1;
    if (name.isEmpty && line < 0) return null;
    // Index + name: distinguishes a new local "COCA" from a prior sent "COCA".
    return 'local:$line:$name';
  }

  bool _isSentKitchenLine(int productIndex) {
    final current = order;
    if (current == null) return false;
    OrderDisplayEntry? entry;
    for (final e in current.displayEntries) {
      if (e.type == OrderDisplayEntryType.product &&
          e.lineIndex == productIndex) {
        entry = e;
        break;
      }
    }
    if (entry == null) return false;
    final id = entry.itemId ?? 0;
    if (id > 0) return true;
    final key = _kitchenLineKey(entry);
    if (key == null) return false;
    return _sentKitchenLineKeys.contains(key);
  }

  void _refreshKitchenSentFlag(SessionOrder? source) {
    final current = source ?? order;
    if (current == null) return;
    final wasSent = _didCompleteKitchenSend;
    if (!current.isLocalOnly ||
        _layoutHasServerItemIds(current.displayEntries)) {
      _didCompleteKitchenSend = true;
      // Refresh locks for synced ids; keep prior local keys so we don't unlock
      // remote lines that still lack itemIds, and don't lock brand-new adds.
      for (final key in _kitchenLineKeysFor(current)) {
        if (key.startsWith('id:')) {
          _sentKitchenLineKeys.add(key);
        }
      }
      if (_sentKitchenLineKeys.isEmpty) {
        _rememberSentKitchenLines(current);
      }
    }
    if (!wasSent && _didCompleteKitchenSend) {
      orderUiRevision.value++;
    }
  }

  void _refreshOrderOfferedCache({Map<String, dynamic>? detail}) {
    final id = resolvedOrderId;
    var next = false;
    if (id != null && id > 0) {
      final raw = detail ?? _orderRepository.cachedOrderDetail(id);
      final status = raw?['status']?.toString().trim().toLowerCase();
      next = status == 'offered';
    }
    // Local table-offer (no remote status yet): all lines marked offered.
    if (!next) {
      final current = order;
      next = current != null &&
          current.products.isNotEmpty &&
          current.products.every((product) => product.isOffered);
    }
    if (_orderOfferedCached == next) return;
    _orderOfferedCached = next;
    // Toolbar / menu / slidables read this outside a dedicated Rx — bump.
    orderUiRevision.value++;
  }

  /// Re-read offered lock after session-level table offer.
  void refreshOfferedLock() => _refreshOrderOfferedCache();

  bool _blockIfOrderOffered() {
    if (!isOrderOffered) return false;
    AppSnackbar.show(
      'Table offerte',
      'Modification impossible sur une commande offerte.',
      snackPosition: SnackPosition.BOTTOM,
      duration: const Duration(seconds: 2),
      margin: const EdgeInsets.all(16),
    );
    return true;
  }

  bool get canSendToKitchen {
    final currentOrder = order;
    if (currentOrder == null) return false;
    if (currentOrder.products.isEmpty) return false;
    if (isAddingProduct.value) return false;
    return true;
  }

  OrderProduct? get selectedOrderLine {
    final currentOrder = order;
    final lineIndex = selectedOrderLineIndex.value;
    if (currentOrder == null || lineIndex == null) return null;
    if (lineIndex < 0 || lineIndex >= currentOrder.products.length) return null;
    return currentOrder.products[lineIndex];
  }

  void showQuantityDialog({required BuildContext context}) {
    if (_blockIfOrderOffered()) return;

    final line = selectedOrderLine;
    if (line == null) {
      isBottomPanelExpanded.value = true;
      showPaymentOptions.value = false;
      AppSnackbar.show(
        'Sélectionnez une ligne',
        'Touchez une ligne dans la commande avant le clavier.',
        snackPosition: SnackPosition.BOTTOM,
        duration: const Duration(seconds: 3),
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final currentQty = int.tryParse(line.quantity) ?? 0;

    TableNumberDialog.show(
      context: context,
      title: line.name.toUpperCase(),
      initialValue: currentQty > 0 ? '$currentQty' : null,
      integerOnly: true,
      maxDigits: 3,
      onConfirm: (value) {
        final parsed = int.tryParse(value.trim());
        if (parsed == null || parsed < 0) return;

        final selectedLineIndex = selectedOrderLineIndex.value;
        if (selectedLineIndex == null) return;

        unawaited(_setOrderLineQuantity(selectedLineIndex, parsed));
      },
    );
  }

  void onToolbarIconTap(IconData icon, {required BuildContext context}) {
    if (!isToolbarIconEnabled(icon)) {
      if (icon == Icons.send_outlined) {
        AppSnackbar.show(
          'Envoi indisponible',
          order?.products.isEmpty ?? true
              ? 'Ajoutez au moins un article avant l\'envoi.'
              : 'Ajoutez des articles à une commande active avant l\'envoi.',
          snackPosition: SnackPosition.BOTTOM,
          duration: const Duration(seconds: 2),
          margin: const EdgeInsets.all(16),
        );
      }
      return;
    }

    if (icon == Icons.keyboard_return_outlined) {
      if (canNavigateCategoryBack) {
        navigateCategoryBack();
        activeToolbarIcon.value = Icons.grid_view;
      }
      return;
    }

    if (icon == Icons.grid_view) {
      showPaymentOptions.value = false;
      isBottomPanelExpanded.value = true;
      activeToolbarIcon.value = Icons.grid_view;
      showQuantityDialog(context: context);
      return;
    }

    if (icon == Icons.menu_book) {
      activeToolbarIcon.value = Icons.menu_book;
      unawaited(openMenuSelection());
      return;
    }

    if (icon == Icons.restaurant) {
      activeToolbarIcon.value = Icons.restaurant;
      unawaited(addSuivreAfterLatestItems());
      return;
    }

    if (icon == Icons.restaurant_menu) {
      activeToolbarIcon.value = Icons.restaurant_menu;
      requestNextCourse(context: context);
      return;
    }

    if (icon == Icons.inventory_2_outlined) {
      toggleStockVisualMode();
      activeToolbarIcon.value = isStockVisualMode
          ? Icons.inventory_2_outlined
          : Icons.grid_view;
      return;
    }

    if (icon == Icons.receipt_long_outlined) {
      if (!hasPrintTicketAccess) return;
      printTicket(context: context);
      return;
    }

    if (icon == Icons.send_outlined) {
      sendToKitchen(context: context);
      return;
    }

    if (icon == Icons.payments_outlined) {
      if (!hasPaymentAccess) return;
      togglePaymentOptions();
      return;
    }

    activeToolbarIcon.value = icon;
  }

  bool isToolbarIconActive(IconData icon) => activeToolbarIcon.value == icon;

  bool isToolbarIconEnabled(IconData icon) {
    // Offered order: only ticket, payment, and send stay available.
    if (isOrderOffered) {
      if (icon == Icons.receipt_long_outlined) return hasPrintTicketAccess;
      if (icon == Icons.payments_outlined) return hasPaymentAccess;
      if (icon == Icons.send_outlined) return canSendToKitchen;
      return false;
    }
    if (icon == Icons.receipt_long_outlined) {
      return hasPrintTicketAccess;
    }
    if (icon == Icons.payments_outlined) {
      return hasPaymentAccess;
    }
    if (icon == Icons.inventory_2_outlined) {
      return canToggleStockVisual || isStockVisualMode;
    }
    if (icon == Icons.send_outlined) {
      return canSendToKitchen;
    }
    if (icon == Icons.keyboard_return_outlined) {
      return canNavigateCategoryBack;
    }
    return true;
  }

  Future<void> printTicket({required BuildContext context}) async {
    if (!hasPrintTicketAccess) return;
    final id = await _ensureResolvedOrderId();
    if (id == null || id <= 0) {
      AppSnackbar.show('Erreur', 'Commande introuvable pour cette table.');
      return;
    }

    activeToolbarIcon.value = Icons.receipt_long_outlined;
    showPaymentOptions.value = false;

    if (!context.mounted) return;
    showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: false,
      barrierColor: Colors.black.withValues(alpha: 0.45),
      builder: (_) => const TicketLoadingDialog(),
    );

    try {
      final updated = await _orderRepository.markOrderPrinted(
        id,
        previousDisplayEntries: order?.displayEntries,
      );
      _syncOrderInSession(updated, orderNumber);

      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        await showDialog<void>(
          context: context,
          useRootNavigator: true,
          barrierDismissible: false,
          barrierColor: Colors.black.withValues(alpha: 0.45),
          builder: (_) => const TicketSuccessDialog(),
        );
      }
    } on ApiException catch (e) {
      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
      AppSnackbar.show('Erreur', e.message);
    } catch (_) {
      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
      AppSnackbar.show('Erreur', 'Impossible d\'imprimer le ticket.');
    }
  }

  Future<void> sendToKitchen({required BuildContext context}) async {
    final currentOrder = order;
    if (currentOrder == null) return;

    if (currentOrder.products.isEmpty) {
      AppSnackbar.show(
        'Envoi impossible',
        'Ajoutez au moins un article avant l\'envoi.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    _sendLocalDraftToKitchen(currentOrder: currentOrder);
  }

  void _sendLocalDraftToKitchen({
    required SessionOrder currentOrder,
  }) {
    final live = order ?? currentOrder;
    if (live.products.isEmpty) {
      AppSnackbar.show(
        'Envoi impossible',
        'Ajoutez au moins un article avant l\'envoi.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    var layout = OrderMapper.stripEmptySuivreSectionsForCreate(
      live.displayEntries,
    );
    if (layout.length != live.displayEntries.length ||
        OrderMapper.suivreSeparatorCount(layout) !=
            OrderMapper.suivreSeparatorCount(live.displayEntries)) {
      _syncOrderInSession(
        live.copyWith(displayEntries: layout),
        orderNumber,
        displayEntriesOverride: layout,
      );
    }

    final draftLines = _buildDraftLinesForSend(
      layout: layout,
      source: live,
    );
    final layoutProductCount = layout
        .where((e) => e.type == OrderDisplayEntryType.product)
        .length;
    if (draftLines.isEmpty) {
      AppSnackbar.show(
        'Envoi impossible',
        live.products.isEmpty
            ? 'Ajoutez au moins un article avant l\'envoi.'
            : 'Impossible de préparer tous les articles pour l\'envoi. Réessayez.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }
    if (draftLines.length < layoutProductCount) {
      AppSnackbar.show(
        'Envoi impossible',
        'Le ticket n\'est pas complet pour l\'envoi '
        '(${draftLines.length}/$layoutProductCount). Réessayez.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    activeToolbarIcon.value = Icons.send_outlined;
    showPaymentOptions.value = false;
    selectedSuivreSection.value = null;

    final layoutBeforeSend = List<OrderDisplayEntry>.from(layout);
    final snapshot = OrderOptimisticSync.deepSnapshot(
      live.copyWith(displayEntries: layout),
    );
    final guests = int.tryParse(live.couverts) ?? 1;

    final sendOrderId = orderId ?? live.id;
    // First Send: no kitchen sync yet and no server item ids → one POST.
    // Later Send (edit/add on existing order) → exactly one PUT.
    final isFirstKitchenCreate = !_didCompleteKitchenSend &&
        !_layoutHasServerItemIds(layout) &&
        (live.isLocalOnly || sendOrderId <= 0 || _deferDetailFetch);
    logOrderFlow(
      'UI SEND tap table=$orderNumber orderId=$sendOrderId '
      'products=${live.products.length} draftLines=${draftLines.length} '
      'firstCreate=$isFirstKitchenCreate didSend=$_didCompleteKitchenSend',
    );
    if (sendOrderId > 0 && !isFirstKitchenCreate) {
      unawaited(
        _orderRepository.persistSuivreLayoutHints(sendOrderId, layout),
      );
    }

    int? salesZoneId;
    var skipTableOpen = false;
    if (Get.isRegistered<SessionController>()) {
      final session = Get.find<SessionController>();
      salesZoneId = session.selectedSalesZoneId;
      skipTableOpen = !session.selectedZoneUsesTableFlow;
    }
    String? waiterName;
    if (Get.isRegistered<AuthRepository>()) {
      final user = Get.find<AuthRepository>().cachedSession?.user;
      waiterName = user?.name;
    }

    // Completes with server order id when Send finishes (for single-order refresh).
    final sentOrderId = Completer<int?>();
    void completeSentOrderId(int? id) {
      if (!sentOrderId.isCompleted) {
        sentOrderId.complete(id != null && id > 0 ? id : null);
      }
    }

    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: snapshot,
      apply: (updated) {
        // Prefer the session ticket *now* (may be thinner after a quick
        // re-enter + delete). Never force the closed-over pre-Send snapshot
        // back onto the UI — that makes deleted lines flash back.
        SessionOrder? liveNow;
        if (Get.isRegistered<SessionController>()) {
          liveNow = Get.find<SessionController>().findOrder(
            orderNumber: orderNumber,
            orderId: updated.id > 0 ? updated.id : orderId,
          );
        }
        liveNow ??= _rawSessionOrder;
        final baseLive = liveNow ?? snapshot;
        final orderKey = updated.id > 0
            ? updated.id
            : (baseLive.id > 0 ? baseLive.id : 0);
        final suppress = orderKey > 0
            ? _orderRepository.suppressedItemIdsFor(orderKey)
            : const <int>{};

        final toApply = OrderMapper.patchServerItemIdsOntoLive(
          live: baseLive,
          server: updated,
          suppressItemIds: suppress,
        );
        if (toApply.id > 0) {
          orderId = toApply.id;
          seedOrder = toApply;
          _localDraftLines.clear();
          _deferDetailFetch = false;
          _didCompleteKitchenSend = true;
          _rememberSentKitchenLines(toApply);
          orderUiRevision.value++;
        }
        completeSentOrderId(toApply.id);
        if (Get.isRegistered<SessionController>()) {
          final session = Get.find<SessionController>();
          final labeled = toApply.id > 0 &&
                  !session.selectedZoneUsesTableFlow
              ? toApply.copyWith(
                  number: OrderMapper.freeZoneTicketLabelForOrderId(toApply.id),
                )
              : toApply;
          session.promoteOrderToTop(
            labeled,
            replaceDetail: true,
            replaceLocalDraftNumber: orderNumber,
            selectForActions: true,
          );
        }
        try {
          _applySyncedOrder(toApply);
        } catch (_) {}
      },
      sync: () async {
        logOrderFlow(
          'SEND sync running orderId=$sendOrderId lines=${draftLines.length}',
        );
        final pendingStockDeltas = stockVisual.pendingDeltas();
        Future<void>? stockDeltasFuture;
        final repo = _stockRepo;
        if (repo != null && pendingStockDeltas.isNotEmpty) {
          stockDeltasFuture = repo.applyDeltas(pendingStockDeltas);
        }
        try {
          final sent = await _orderRepository.createAndSendLocalDraft(
            tableNumber: orderNumber,
            numberOfGuests: guests,
            waiterId: _orderWaiterIdForWrite,
            lines: draftLines,
            salesZoneId: salesZoneId,
            customerId: live.customerId ?? seedOrder?.customerId,
            skipTableOpen: skipTableOpen,
            waiterName: waiterName,
            previousDisplayEntries: layoutBeforeSend,
            // Only pass id for 2nd+ Send (order already has API lines).
            existingOrderId: (!isFirstKitchenCreate && sendOrderId > 0)
                ? sendOrderId
                : null,
            localTicketBeforeSend: snapshot,
            isFirstKitchenCreate: isFirstKitchenCreate,
          );
          orderId = sent.id;
          seedOrder = sent;
          _localDraftLines.clear();
          _deferDetailFetch = false;
          _didCompleteKitchenSend = true;
          _rememberSentKitchenLines(sent);

          if (stockDeltasFuture != null) {
            try {
              await stockDeltasFuture;
              stockVisual.clearDeltas();
            } on ApiException catch (e) {
              logOrderFlow('SEND apply-deltas failed: ${e.message}');
            } catch (e) {
              logOrderFlow('SEND apply-deltas failed: $e');
            }
          } else {
            stockVisual.clearDeltas();
          }
          unawaited(stockVisual.loadLimits());

          final log = _orderRepository.lastKitchenSendLog ??
              _orderRepository.lastCreateOrderLog;
          if (log != null) {
            debugPrint(log);
          }
          logOrderFlow('SEND sync OK orderId=${sent.id}');
          return sent;
        } catch (e) {
          final log = _orderRepository.lastKitchenSendLog ??
              _orderRepository.lastCreateOrderLog;
          if (log != null) {
            debugPrint(log);
          }
          logOrderFlow('SEND sync FAILED: $e');
          rethrow;
        }
      },
      recover: (snap) async {
        final recovered = await _orderRepository.tryRecoverCreatedOrder(
          tableNumber: orderNumber,
          salesZoneId: salesZoneId,
          waiterId: _orderWaiterIdForWrite,
        );
        if (recovered != null && recovered.order.id > 0) {
          var recoveredOrder = recovered.order;
          final freeZone = Get.isRegistered<SessionController>() &&
              !Get.find<SessionController>().selectedZoneUsesTableFlow;
          if (freeZone ||
              OrderMapper.isFreeZoneTicketOrDraftLabel(orderNumber)) {
            recoveredOrder = recoveredOrder.copyWith(
              number: OrderMapper.freeZoneTicketLabelForOrderId(
                recoveredOrder.id,
              ),
            );
          }
          if (Get.isRegistered<SessionController>()) {
            Get.find<SessionController>().promoteOrderToTop(
              recoveredOrder,
              replaceDetail: true,
              replaceLocalDraftNumber: orderNumber,
              selectForActions: true,
            );
          }
          return recoveredOrder;
        }
        return snap;
      },
      onError: (error) async {
        final log = _orderRepository.lastKitchenSendLog ??
            _orderRepository.lastCreateOrderLog;
        if (log != null) {
          debugPrint(log);
        }
        final recovered = await _orderRepository.tryRecoverCreatedOrder(
          tableNumber: orderNumber,
          salesZoneId: salesZoneId,
          waiterId: _orderWaiterIdForWrite,
        );
        if (recovered != null && recovered.order.id > 0) {
          var recoveredOrder = recovered.order;
          if (OrderMapper.isFreeZoneTicketOrDraftLabel(orderNumber) ||
              (Get.isRegistered<SessionController>() &&
                  !Get.find<SessionController>().selectedZoneUsesTableFlow)) {
            recoveredOrder = recoveredOrder.copyWith(
              number: OrderMapper.freeZoneTicketLabelForOrderId(
                recoveredOrder.id,
              ),
            );
          }
          if (Get.isRegistered<SessionController>()) {
            Get.find<SessionController>().promoteOrderToTop(
              recoveredOrder,
              replaceDetail: true,
              replaceLocalDraftNumber: orderNumber,
              selectForActions: true,
            );
          }
          completeSentOrderId(recoveredOrder.id);
          return;
        }
        // Free-zone: order often exists even when table-based recover fails —
        // avoid a false "Impossible de créer… C13" snack.
        if (OrderMapper.isFreeZoneTicketOrDraftLabel(orderNumber)) {
          completeSentOrderId(null);
          return;
        }
        completeSentOrderId(null);
        _showKitchenMutationError(
          title: 'Erreur envoi',
          action: 'envoyer en cuisine',
          error: error,
        );
      },
    );

    if (Get.isRegistered<SessionController>()) {
      final session = Get.find<SessionController>();
      // Highlight + keep local total immediately (free-zone included).
      session.promoteOrderToTop(
        order ?? live,
        replaceDetail: true,
        replaceLocalDraftNumber: orderNumber,
        selectForActions: true,
      );
      unawaited(
        session.refreshSentOrderFromApi(
          tableNumber: orderNumber,
          orderIdFuture: sentOrderId.future,
        ),
      );
    }
    _returnToSessionPage(skipOrderSnapshot: true);
  }

  Future<void> payOrder({
    required BuildContext context,
    bool isCash = true,
    int? preferredModeId,
  }) async {
    final entries = order?.displayEntries ?? const <OrderDisplayEntry>[];
    final notSentToKitchen =
        !_didCompleteKitchenSend && !_layoutHasServerItemIds(entries);

    final zone = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>().selectedSalesZone.value
        : null;
    final requireSend = zone?.requireSendBeforePayment == true;

    // true → must Send first (current Sur place flow).
    if (requireSend && notSentToKitchen) {
      AppSnackbar.show(
        'Paiement indisponible',
        'Envoyez la commande en cuisine avant le paiement.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final currentOrder = order;
    if (currentOrder == null || currentOrder.products.isEmpty) {
      AppSnackbar.show(
        'Paiement indisponible',
        'Aucun article à encaisser sur cette commande.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    if (!paymentModesReady.value) {
      await _loadPaymentModes();
      if (!paymentModesReady.value) {
        AppSnackbar.show(
          'Paiement indisponible',
          paymentModesError.value ??
              'Les modes de paiement ne sont pas chargés.',
          snackPosition: SnackPosition.BOTTOM,
          margin: const EdgeInsets.all(16),
        );
        return;
      }
    }

    if (!context.mounted) return;

    final existingId = resolvedOrderId;
    final ticketLabel = OrderMapper.ticketDisplayLabel(
      id: existingId ?? 0,
      number: orderNumber,
    );
    // Prefer remaining_amount (partial pay) over ticket total_price.
    final cachedPayable = existingId != null && existingId > 0
        ? _orderRepository.payableAmountForOrder(existingId)
        : null;
    final amount = OrderMapper.formatPaymentAmount(
      cachedPayable != null && cachedPayable > 0
          ? cachedPayable
          : _parseFormattedLineTotal(currentOrder.total),
    );
    if (amount <= 0) {
      AppSnackbar.show(
        'Paiement indisponible',
        'Aucun montant restant à encaisser.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    payingIsCash.value = isCash;
    payingModeId.value = preferredModeId;
    try {
      var id = existingId;
      final needsServerSync = id == null ||
          id <= 0 ||
          (!_didCompleteKitchenSend &&
              !_layoutHasServerItemIds(
                order?.displayEntries ?? currentOrder.displayEntries,
              ));
      if (needsServerSync) {
        if (requireSend) {
          AppSnackbar.show(
            'Paiement indisponible',
            'Envoyez la commande en cuisine avant le paiement.',
            snackPosition: SnackPosition.BOTTOM,
            margin: const EdgeInsets.all(16),
          );
          return;
        }
        id = await _createLocalDraftOnServerForPayment(currentOrder);
        if (id == null || id <= 0) {
          AppSnackbar.show(
            'Erreur',
            'Impossible de créer la commande pour le paiement.',
            snackPosition: SnackPosition.BOTTOM,
            margin: const EdgeInsets.all(16),
          );
          return;
        }
      }
      if (!context.mounted) return;
      final result = await Get.toNamed(
        AppRoutes.payment,
        arguments: {
          'orderId': id,
          'ticketLabel': ticketLabel,
          'preferCash': isCash,
          'preferredModeId': preferredModeId,
          'localSnapshot': order ?? currentOrder,
          'usesTableFlow': Get.isRegistered<SessionController>()
              ? Get.find<SessionController>().selectedZoneUsesTableFlow
              : false,
        },
      );
      if (result == 'fully_paid') {
        showPaymentOptions.value = false;
        isBottomPanelExpanded.value = true;
        activeToolbarIcon.value = Icons.grid_view;
        if (Get.isSnackbarOpen) {
          Get.closeCurrentSnackbar();
        }
        _returnToSessionPage(skipOrderSnapshot: true, scrollListToTop: true);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          AppSnackbar.show(
            'Paiement enregistré',
            'Table payée — retirée de la liste des tables ouvertes.',
            snackPosition: SnackPosition.BOTTOM,
            duration: const Duration(seconds: 2),
            margin: const EdgeInsets.all(16),
          );
        });
      } else if (result == 'updated') {
        showPaymentOptions.value = true;
      }
    } on ApiException catch (e) {
      AppSnackbar.show(
        'Erreur paiement',
        e.message,
        snackPosition: SnackPosition.BOTTOM,
        duration: const Duration(seconds: 4),
        margin: const EdgeInsets.all(16),
      );
    } catch (e) {
      AppSnackbar.show(
        'Erreur',
        'Impossible d\'ouvrir le paiement.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
    } finally {
      payingIsCash.value = null;
      payingModeId.value = null;
    }
  }

  /// Creates a local draft on the server so `/api/payments/process` has a real order id.
  ///
  /// Used when [SalesZoneInfo.requireSendBeforePayment] is false — pay is
  /// allowed without an explicit kitchen Send, but the API still needs the
  /// ticket created/synced first.
  Future<int?> _createLocalDraftOnServerForPayment(SessionOrder live) async {
    final layout = OrderMapper.stripEmptySuivreSectionsForCreate(
      live.displayEntries,
    );
    final draftLines = _buildDraftLinesForSend(layout: layout, source: live);
    if (draftLines.isEmpty) {
      logOrderFlow('PAY create-draft: no draft lines');
      return null;
    }

    int? salesZoneId;
    var skipTableOpen = false;
    if (Get.isRegistered<SessionController>()) {
      final session = Get.find<SessionController>();
      salesZoneId = session.selectedSalesZoneId;
      skipTableOpen = !session.selectedZoneUsesTableFlow;
    }
    String? waiterName;
    if (Get.isRegistered<AuthRepository>()) {
      waiterName = Get.find<AuthRepository>().cachedSession?.user.name;
    }

    final guests = int.tryParse(live.couverts) ?? 1;
    final snapshot = OrderOptimisticSync.deepSnapshot(
      live.copyWith(displayEntries: layout),
    );
    final existingId = resolvedOrderId;
    final isFirstKitchenCreate =
        !_didCompleteKitchenSend && !_layoutHasServerItemIds(layout);

    logOrderFlow(
      'PAY create-draft table=$orderNumber lines=${draftLines.length} '
      'zone=$salesZoneId skipTableOpen=$skipTableOpen '
      'existingId=${existingId ?? 'none'}',
    );

    SessionOrder sent;
    try {
      sent = await _orderRepository.createAndSendLocalDraft(
        tableNumber: orderNumber,
        numberOfGuests: guests,
        waiterId: _orderWaiterIdForWrite,
        lines: draftLines,
        salesZoneId: salesZoneId,
        customerId: live.customerId ?? seedOrder?.customerId,
        skipTableOpen: skipTableOpen,
        waiterName: waiterName,
        previousDisplayEntries: layout,
        existingOrderId:
            (!isFirstKitchenCreate && existingId != null && existingId > 0)
                ? existingId
                : null,
        localTicketBeforeSend: snapshot,
        isFirstKitchenCreate: isFirstKitchenCreate,
      );
    } catch (e) {
      logOrderFlow('PAY create-draft failed: $e — trying recover');
      final recovered = await _orderRepository.tryRecoverCreatedOrder(
        tableNumber: orderNumber,
        salesZoneId: salesZoneId,
        waiterId: _orderWaiterIdForWrite,
      );
      if (recovered == null || recovered.order.id <= 0) rethrow;
      sent = recovered.order;
    }

    if (sent.id <= 0) return null;

    final labeled = Get.isRegistered<SessionController>() &&
            !Get.find<SessionController>().selectedZoneUsesTableFlow
        ? sent.copyWith(
            number: OrderMapper.freeZoneTicketLabelForOrderId(sent.id),
          )
        : sent;

    orderId = labeled.id;
    seedOrder = labeled;
    _localDraftLines.clear();
    _deferDetailFetch = false;
    _didCompleteKitchenSend = true;
    _rememberSentKitchenLines(labeled);
    orderUiRevision.value++;
    if (Get.isRegistered<SessionController>()) {
      Get.find<SessionController>().promoteOrderToTop(
        labeled,
        replaceDetail: true,
        replaceLocalDraftNumber: orderNumber,
        selectForActions: true,
      );
    }
    try {
      _applySyncedOrder(labeled);
    } catch (_) {}
    logOrderFlow('PAY create-draft OK orderId=${labeled.id}');
    return labeled.id;
  }

  Future<void> addSuivreAfterLatestItems() async {
    if (_blockIfOrderOffered()) return;
    if (isAddingProduct.value) {
      AppSnackbar.show(
        'À SUIVRE',
        'Veuillez patienter pendant l\'annulation de la suite.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final currentOrder = _rawSessionOrder ?? order;
    if (currentOrder == null) {
      AppSnackbar.show('Erreur', 'Commande introuvable pour cette table.');
      return;
    }

    if (currentOrder.products.isEmpty) {
      AppSnackbar.show(
        'À SUIVRE',
        'Ajoutez d\'abord un article avant d\'ouvrir la suite.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    // Drop empty À SUIVRE ghosts left after delete/sync so create adds exactly one.
    final cleaned = OrderMapper.stripEmptySuivreSectionsForCreate(
      currentOrder.displayEntries,
    );

    final beforeCount = OrderMapper.suivreSeparatorCount(cleaned);
    final displayEntries = OrderMapper.appendSuivreSeparatorAfterRequest(cleaned);
    final afterCount = OrderMapper.suivreSeparatorCount(displayEntries);

    if (afterCount <= beforeCount) {
      AppSnackbar.show(
        'À SUIVRE',
        'La suite est déjà ouverte.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final suivreEntry = displayEntries.lastWhere(
      (entry) => entry.type == OrderDisplayEntryType.suivreSeparator,
    );
    final sectionIndex = suivreEntry.sectionIndex ?? 0;

    collapsedSuivreSections.remove(sectionIndex);
    collapsedSuivreSections.refresh();
    suivreUiRevision.value++;
    showPaymentOptions.value = false;
    isBottomPanelExpanded.value = true;
    activeToolbarIcon.value = Icons.restaurant;
    selectedSuivreSection.value = sectionIndex;

    final id = resolvedOrderId;
    // Invalidate + bump BEFORE any await — a late cancel/sync must not wipe
    // this newly opened À SUIVRE (or items added under it).
    _invalidateBackgroundApplies();
    if (id != null && id > 0) {
      _orderRepository.bumpDetailRevision(id);
    }

    _syncOrderInSession(
      currentOrder.copyWith(displayEntries: displayEntries),
      orderNumber,
      displayEntriesOverride: displayEntries,
    );

    if (id != null && id > 0) {
      unawaited(
        _orderRepository.persistSuivreLayoutHints(id, displayEntries),
      );
    }
  }

  Future<void> requestNextCourse({BuildContext? context}) async {
    if (_blockIfOrderOffered()) return;

    if (_isLocalDraft) {
      AppSnackbar.show(
        'Envoi requis',
        'Envoyez d\'abord la commande avant une demande.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final id = await _ensureResolvedOrderId();
    if (id == null || id <= 0) {
      AppSnackbar.show(
        'Envoi requis',
        'Envoyez d\'abord la commande avant une demande.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final sectionIndex = selectedSuivreSection.value;
    if (sectionIndex == null || sectionIndex <= 0) {
      AppSnackbar.show(
        'Sélection requise',
        'Sélectionnez un À SUIVRE avant de demander.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final currentOrder = order;
    if (currentOrder != null &&
        !isSelectedSectionRequestable(currentOrder.displayEntries)) {
      selectedSuivreSection.value = null;
      AppSnackbar.show(
        'Sélection invalide',
        'Ce service est déjà demandé. Sélectionnez un À SUIVRE ouvert.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    // Empty À SUIVRE (no products under the divider) cannot be demanded.
    if (currentOrder != null &&
        OrderMapper.productEntriesUnderSection(
          currentOrder.displayEntries,
          sectionIndex,
        ).isEmpty) {
      AppSnackbar.show(
        'Articles requis',
        'Ajoutez au moins un article sous ce À SUIVRE avant de demander.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    final courseNumber = currentOrder == null
        ? null
        : OrderMapper.resolveCourseNumberForSuivreSection(
            currentOrder.displayEntries,
            sectionIndex,
          );
    // À SUIVRE divider stores the "course above" number used to route new
    // items into the next course. When user taps Demande for that divider,
    // we must request the follow-up service (= courseNumber + 1).
    final demandeCourseNumber = courseNumber != null ? courseNumber + 1 : null;

    if (demandeCourseNumber == null || demandeCourseNumber <= 0) {
      AppSnackbar.show(
        'Erreur',
        'Impossible d\'identifier le service à demander.',
        snackPosition: SnackPosition.BOTTOM,
        margin: const EdgeInsets.all(16),
      );
      return;
    }

    AppConfirmDialog.show(
      context: context,
      title: 'Demande',
      message:
          'Envoyer en cuisine le service sélectionné (course $demandeCourseNumber) ?',
      onConfirm: () {
        final orderSnapshot = order;
        if (orderSnapshot == null) return;

        activeToolbarIcon.value = Icons.restaurant_menu;
        showPaymentOptions.value = false;

        final snapshot = OrderOptimisticSync.deepSnapshot(orderSnapshot);
        final layoutBefore = List<OrderDisplayEntry>.from(
          orderSnapshot.displayEntries,
        );
        final demandeTimeLabel = _freshDemandeTimeLabel();
        final predicted = _predictAfterSuivreDemande(
          current: orderSnapshot,
          sectionIndex: sectionIndex,
          demandeTimeLabel: demandeTimeLabel,
        );

        if (selectedSuivreSection.value == sectionIndex) {
          selectedSuivreSection.value = null;
        }
        collapsedSuivreSections.clear();
        collapsedSuivreSections.refresh();

        _syncOrderInSession(
          predicted,
          orderNumber,
          displayEntriesOverride: predicted.displayEntries,
        );
        AppSnackbar.show(
          'Demande envoyée',
          'Le service a été envoyé en cuisine.',
          snackPosition: SnackPosition.BOTTOM,
          duration: const Duration(seconds: 2),
          margin: const EdgeInsets.all(16),
        );

        _optimisticSync.enqueue(
          syncKey: _optimisticSyncKey,
          snapshot: snapshot,
          apply: (updated) {
            final merged = OrderMapper.rebuildOrderAfterSuivreDemande(
              serverOrder: updated,
              liveLayout: predicted.displayEntries,
              suivreSectionIndex: sectionIndex,
              demandeTimeLabel: demandeTimeLabel,
            );
            _syncOrderInSession(
              merged,
              orderNumber,
              displayEntriesOverride: merged.displayEntries,
            );
          },
          sync: () async {
            // Prefer pre-demande layout — live ticket was flipped optimistically.
            var layoutForDemande =
                OrderMapper.coalesceLayoutHints(layoutBefore) ??
                    OrderMapper.coalesceLayoutHints(
                      (_rawSessionOrder ?? snapshot).displayEntries,
                    );

            try {
              final serverOrder = await _orderRepository.getOrderDetail(
                id,
                previousDisplayEntries: layoutForDemande,
              );
              layoutForDemande = OrderMapper.patchServerItemIdsOntoLive(
                live: snapshot,
                server: serverOrder,
                suppressItemIds: _suppressDeletedItemIds,
              ).displayEntries;
            } catch (_) {}

            return _orderRepository.requestCourseForSuivreSection(
              id,
              courseNumber: demandeCourseNumber,
              previousDisplayEntries: layoutForDemande ?? layoutBefore,
              suivreSectionIndex: sectionIndex,
            );
          },
          recover: (snap) async {
            try {
              return await _orderRepository.getOrderDetail(
                id,
                previousDisplayEntries: snap.displayEntries,
              );
            } catch (_) {
              return snap;
            }
          },
          onError: (error) {
            _syncOrderInSession(snapshot, orderNumber);
            _showKitchenMutationError(
              title: 'Erreur demande',
              action: 'envoyer la demande',
              error: error,
            );
          },
        );
      },
    );
  }

  void onProductTap(CatalogProductModel product) {
    if (_blockIfOrderOffered()) return;

    if (isStockVisualMode) {
      if (!hasStockVisualAccess) return;
      unawaited(openDefineStockModal(product));
      return;
    }

    logOrderFlow(
      'onProductTap product=${product.id} ${product.name} table=$orderNumber',
    );

    _prepareForNewAdd();
    _invalidateDeleteAppliesIfNeeded();

    if (product.isComposed) {
      unawaited(_handleComposedProductTap(product));
      return;
    }

    unawaited(_handleSimpleProductTap(product));
  }

  Future<void> _handleSimpleProductTap(CatalogProductModel product) async {
    // Free-priced only when products/list `price_type` is free — never by price.
    if (product.requiresCashierPrice) {
      await _addPrixLibreSimpleProduct(product);
      return;
    }
    await _addSimpleProductWithStockGate(product);
  }

  Future<void> _addPrixLibreSimpleProduct(CatalogProductModel product) async {
    if (_prixLibrePromptOpen) return;
    _prixLibrePromptOpen = true;
    try {
      final entered = await PrixLibrePriceDialog.askUnitPrice(
        productName: product.name,
      );
      if (entered == null || entered <= 0) return;
      await _addSimpleProductWithStockGate(
        product,
        enteredUnitPrice: entered,
      );
    } finally {
      _prixLibrePromptOpen = false;
    }
  }

  Future<void> _addSimpleProductWithStockGate(
    CatalogProductModel product, {
    int qty = 1,
    double? enteredUnitPrice,
  }) async {
    final allowed = await _ensureStockAllowsAdd(product, qty: qty);
    if (!allowed) return;
    _queueSimpleProductAdd(product, enteredUnitPrice: enteredUnitPrice);
    if (qty > 1) {
      // Extra units beyond the first queued add.
      for (var i = 1; i < qty; i++) {
        _queueSimpleProductAdd(product, enteredUnitPrice: enteredUnitPrice);
      }
    }
    stockVisual.consumeLocally(product.id, qty);
  }

  /// Returns false when add must be aborted.
  Future<bool> _ensureStockAllowsAdd(
    CatalogProductModel product, {
    int qty = 1,
  }) async {
    if (!stockVisual.isTracked(product.id)) return true;
    if (stockVisual.canAdd(product.id, qty: qty)) return true;

    final action = await StockExhaustedDialog.show(productName: product.name);
    switch (action) {
      case StockExhaustedAction.forbid:
      case null:
        return false;
      case StockExhaustedAction.force:
        return true;
      case StockExhaustedAction.freeAndSell:
        final repo = _stockRepo;
        if (repo == null) return true;
        try {
          await repo.freeProduct(product.id);
          await stockVisual.loadLimits();
          return true;
        } on ApiException catch (e) {
          AppSnackbar.show('Stock', e.message);
          return false;
        } catch (_) {
          AppSnackbar.show('Stock', 'Impossible de remettre en vente.');
          return false;
        }
    }
  }

  Future<void> openDefineStockModal(CatalogProductModel product) async {
    final repo = _stockRepo;
    if (repo == null || !hasStockVisualAccess) return;

    try {
      final status = await repo.getProductStatus(product.id);
      final result = await StockDefineDialog.show(
        productName: product.name,
        initialQuantity: status.currentStock,
      );
      if (result == null) return;

      switch (result.action) {
        case StockDefineAction.cancel:
          return;
        case StockDefineAction.save:
          final qty = result.quantity;
          if (qty == null || qty < 1) return;
          await repo.setLimit(productId: product.id, dailyLimit: qty);
          await stockVisual.loadLimits();
          return;
        case StockDefineAction.removeTracking:
          await repo.removeLimit(product.id);
          await stockVisual.loadLimits();
          return;
        case StockDefineAction.block:
          await repo.blockProduct(product.id);
          stockVisual.applyBlockedLocally(
            product.id,
            productName: product.name,
          );
          await stockVisual.loadLimits();
          return;
      }
    } on ApiException catch (e) {
      AppSnackbar.show('Stock Visuel', e.message);
    } catch (_) {
      AppSnackbar.show('Stock Visuel', 'Impossible de définir le stock.');
    }
  }

  void _queueSimpleProductAdd(
    CatalogProductModel product, {
    double? enteredUnitPrice,
  }) {
    final unitPrice = _resolveSimpleAddUnitPrice(product, enteredUnitPrice);
    // Snapshot once per burst — empty-shell must not poison rollback.
    _simpleAddBatchRollback ??= _rawSessionOrder != null
        ? OrderOptimisticSync.deepSnapshot(_rawSessionOrder!)
        : null;
    _applyAddSimpleProductToUi(product, unitPrice: unitPrice);
    if (isProductInOrder(product, source: _rawSessionOrder)) {
      selectedProductId.value = product.id;
      selectedOrderLineIndex.value = null;
    }
    _trackLocalDraftAddSimple(
      product,
      enteredUnitPrice: enteredUnitPrice,
    );
    if (_mutationsAreLocalOnly) return;
    if (_isLocalDraft) {
      return;
    }
    _queuedSimpleAdds.add(
      _QueuedSimpleAdd(
        product: product,
        enteredUnitPrice: enteredUnitPrice,
      ),
    );
    // Always debounce. Never flush-on-pending — that spawned one sync job per
    // tap and froze the UI. One in-flight batch drains the whole queue after.
    if (!_simpleAddSyncEnqueued) {
      _scheduleCoalescedSimpleAddSync();
    }
  }

  /// Drop debounced/queued adds — waiter deleted; do not PUT them later.
  void _discardPendingSimpleAdds() {
    _simpleAddBatchTimer?.cancel();
    _simpleAddBatchTimer = null;
    _queuedSimpleAdds.clear();
    _simpleAddBatchRollback = null;
  }

  /// True when a background add must not hit the API / UI (ticket cleared).
  bool _shouldAbortBackgroundAdd() {
    final live = _rawSessionOrder;
    final id = orderId ?? live?.id ?? 0;
    if (id > 0 && _orderRepository.shouldDisplayAsEmptyCreateShell(id)) {
      return true;
    }
    if (live != null &&
        live.products.isEmpty &&
        id > 0 &&
        _orderRepository.hasPendingLocalDelete(id)) {
      return true;
    }
    return false;
  }

  SessionOrder _emptyTicketShell(SessionOrder template) {
    return template.copyWith(
      products: const [],
      displayEntries: const [],
      itemCount: 0,
      total: OrderMapper.formatPrice('0'),
    );
  }

  void _scheduleCoalescedSimpleAddSync() {
    _simpleAddBatchTimer?.cancel();
    _simpleAddBatchTimer = Timer(_simpleAddBatchWindow, () {
      _enqueueCoalescedSimpleAddSync();
    });
  }

  void _flushQueuedSimpleAddsNow() {
    _simpleAddBatchTimer?.cancel();
    _simpleAddBatchTimer = null;
    if (_queuedSimpleAdds.isEmpty) return;
    _enqueueCoalescedSimpleAddSync();
  }

  /// At most one sync job; it loops until the tap queue is empty so a burst
  /// becomes a few batched PUTs — never one HTTP call per tap.
  void _enqueueCoalescedSimpleAddSync() {
    if (_queuedSimpleAdds.isEmpty) return;
    if (_simpleAddSyncEnqueued) return;
    _simpleAddSyncEnqueued = true;

    final snapshot = _simpleAddBatchRollback ??
        _rawSessionOrder ??
        OrderMapper.buildSessionPlaceholderOrder(
          tableNumber: _parsedTableNumber,
          numberOfGuests: 1,
          tableKey: _parsedTableKey,
        );
    _simpleAddBatchRollback = null;

    final epochAtEnqueue = _ticketMutationEpoch;
    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: snapshot,
      apply: _applySyncedOrder,
      sync: () async {
        SessionOrder? lastResult;
        try {
          // Drain in rounds: each round = 1 GET+PUT with every line queued
          // since the previous round (or debounce). UI stays responsive.
          while (true) {
            await Future<void>.delayed(const Duration(milliseconds: 40));

            if (epochAtEnqueue != _ticketMutationEpoch ||
                _shouldAbortBackgroundAdd()) {
              logOrderFlow(
                'abort coalescedSimpleBatch — ticket cleared '
                '(epoch $epochAtEnqueue→$_ticketMutationEpoch)',
              );
              _queuedSimpleAdds.clear();
              return _rawSessionOrder ??
                  lastResult ??
                  _emptyTicketShell(snapshot);
            }

            if (_queuedSimpleAdds.isEmpty) {
              // Brief settle so taps mid-flight join this same job.
              await Future<void>.delayed(const Duration(milliseconds: 120));
              if (_queuedSimpleAdds.isEmpty ||
                  epochAtEnqueue != _ticketMutationEpoch ||
                  _shouldAbortBackgroundAdd()) {
                break;
              }
            }

            final batch = List<_QueuedSimpleAdd>.from(_queuedSimpleAdds);
            _queuedSimpleAdds.clear();
            if (batch.isEmpty) break;

            logOrderFlow(
              'coalescedSimpleBatch count=${batch.length} '
              'products=${batch.map((a) => a.product.id).join(',')}',
            );

            final lines = [
              for (final add in batch)
                SimpleProductBatchLine(
                  productId: add.product.id,
                  unitPrice: _resolveSimpleAddUnitPrice(
                    add.product,
                    add.enteredUnitPrice,
                  ),
                  enteredPrice: _enteredPriceFor(
                    add.product,
                    add.enteredUnitPrice,
                  ),
                ),
            ];
            final live = _rawSessionOrder;
            final reopeningEmpty = live == null ||
                live.products.isEmpty ||
                (lastResult == null && snapshot.products.isEmpty);
            final layoutHints = live != null && live.displayEntries.isNotEmpty
                ? live.displayEntries
                : lastResult?.displayEntries ??
                    (snapshot.displayEntries.isNotEmpty
                        ? snapshot.displayEntries
                        : null);

            final id = await _resolveOrderIdForBackgroundSync();
            if (epochAtEnqueue != _ticketMutationEpoch ||
                _shouldAbortBackgroundAdd()) {
              return _rawSessionOrder ??
                  lastResult ??
                  _emptyTicketShell(snapshot);
            }

            if (id == null || id <= 0) {
              final first = batch.first;
              final rest = lines.sublist(1);
              final created =
                  await _orderRepository.createOrderWithFirstSimpleProduct(
                tableNumber: orderNumber,
                waiterId: _orderWaiterIdForWrite,
                productId: first.product.id,
                unitPrice: _resolveSimpleAddUnitPrice(
                  first.product,
                  first.enteredUnitPrice,
                ),
                enteredPrice: _enteredPriceFor(
                  first.product,
                  first.enteredUnitPrice,
                ),
                qty: 1,
                numberOfGuests: int.tryParse(snapshot.couverts),
              );
              if (epochAtEnqueue != _ticketMutationEpoch ||
                  _shouldAbortBackgroundAdd()) {
                return _rawSessionOrder ?? _emptyTicketShell(created);
              }
              orderId = created.id;
              lastResult = created;
              if (rest.isNotEmpty) {
                lastResult =
                    await _orderRepository.addSimpleProductsBatchToOrder(
                  orderId: created.id,
                  items: rest,
                  layoutHints: created.displayEntries,
                  selectedSuivreSectionIndex: selectedSuivreSection.value,
                  tableNumber: orderNumber,
                  waiterId: _orderWaiterIdForWrite,
                );
                orderId = lastResult.id;
              }
            } else {
              orderId = id;
              lastResult =
                  await _orderRepository.addSimpleProductsBatchToOrder(
                orderId: id,
                items: lines,
                layoutHints: layoutHints,
                selectedSuivreSectionIndex: selectedSuivreSection.value,
                tableNumber: orderNumber,
                waiterId: _orderWaiterIdForWrite,
                expectEmptyShell: reopeningEmpty,
              );
              if (epochAtEnqueue != _ticketMutationEpoch ||
                  _shouldAbortBackgroundAdd()) {
                return _rawSessionOrder ?? _emptyTicketShell(lastResult);
              }
              orderId = lastResult.id;
            }

            // Yield so frames can paint between batch rounds.
            await Future<void>.delayed(Duration.zero);
          }

          return _rawSessionOrder ?? lastResult ?? snapshot;
        } finally {
          _simpleAddSyncEnqueued = false;
          if (_queuedSimpleAdds.isNotEmpty && !_shouldAbortBackgroundAdd()) {
            // More taps after we finished — one more job, no per-tap APIs.
            _scheduleCoalescedSimpleAddSync();
          }
        }
      },
      recover: (snap) async {
        _simpleAddSyncEnqueued = false;
        if (_queuedSimpleAdds.isNotEmpty && !_shouldAbortBackgroundAdd()) {
          _scheduleCoalescedSimpleAddSync();
        } else {
          _queuedSimpleAdds.clear();
        }
        final live = _rawSessionOrder;
        if (live != null) return live;
        return _emptyTicketShell(snap);
      },
      onError: (error) =>
          _showOptimisticMutationError('ajouter les articles', error),
    );
  }

  Future<void> _handleComposedProductTap(CatalogProductModel product) async {
    try {
      final allowed = await _ensureStockAllowsAdd(product);
      if (!allowed) return;

      // Food list: always qty 1 — waiter adjusts quantity later on the ticket.
      const quantity = 1;

      final layoutHints = order?.displayEntries;
      // Prefer nested menu_categories from products/list (same as toolbar menus).
      CatalogProductModel detail = product;
      if (detail.menuCategories.isEmpty) {
        detail = await _catalogRepository.resolveProductWithMenuCategories(
          product.id,
        );
      }
      if (detail.menuCategories.isEmpty && detail.messageGroups.isEmpty) {
        // Some list rows omit message_groups — fetch the detail once more.
        detail = await _catalogRepository.getProductDetail(
          product.id,
          forceRefresh: true,
        );
      }
      if (detail.menuCategories.isEmpty && detail.messageGroups.isNotEmpty) {
        // Text options only (e.g. Cuisson): no menu screen, send item_messages.
        final messages = await MessageGroupsPickerDialog.show(detail);
        if (messages == null) return;
        await _addComposedWithSelections(
          detail: detail,
          selections: messages,
          quantity: quantity,
          layoutHints: layoutHints,
        );
        return;
      }
      if (detail.menuCategories.isEmpty) {
        AppSnackbar.show(
          'Erreur',
          'Ce menu n\'a pas de catégories configurées.',
        );
        return;
      }

      final presetMenu = MenuMapper.presetFromProduct(
        detail,
        badgeNumber: 1,
      );

      final result = await Get.toNamed(
        AppRoutes.menu,
        arguments: {
          'table': orderNumber,
          'presetMenu': presetMenu,
          'choiceNumber': quantity,
          'returnToSelection': false,
        },
      );

      if (result is! MenuActiveSelection) return;

      // Validate CHOIX against this product's min/max before inserting.
      for (final category in result.menu.categories) {
        if (category.items.isEmpty) continue;
        final count =
            result.selectedItemsByCourse[category.number]?.length ?? 0;
        if (!category.allowsSelectionCount(count)) {
          final min = category.effectiveMin;
          final max = category.effectiveMax;
          final range = max == null
              ? 'au moins $min'
              : (min == max ? '$min' : '$min–$max');
          AppSnackbar.show(
            'Sélection incomplète',
            'Choisissez $range article(s) pour ${category.label}.',
          );
          return;
        }
      }

      final menuSelections = MenuMapper.menuSelectionsFromItems(
        result.allSelectedItems,
      );
      if (menuSelections.isEmpty) return;

      await _addComposedWithSelections(
        detail: detail,
        selections: menuSelections,
        quantity: quantity,
        layoutHints: layoutHints,
      );
    } on ApiException catch (e) {
      debugPrint(_orderRepository.lastAddItemLog);
      ApiDebugDialog.show(title: 'Erreur ajout article', body: e.message);
    } catch (_) {
      AppSnackbar.show('Erreur', 'Impossible d\'ajouter l\'article.');
    }
  }

  /// Shared tail of the composed-add flow (menu categories or message groups).
  Future<void> _addComposedWithSelections({
    required CatalogProductModel detail,
    required List<Map<String, dynamic>> selections,
    required int quantity,
    required List<OrderDisplayEntry>? layoutHints,
  }) async {
    final rollbackSnapshot =
        order != null ? OrderOptimisticSync.deepSnapshot(order!) : null;

    _applyAddComposedProductToUi(
      product: detail,
      menuSelections: selections,
      quantity: quantity,
      layoutHints: layoutHints,
    );
    _trackLocalDraftAddComposed(
      product: detail,
      menuSelections: selections,
      quantity: quantity,
    );
    stockVisual.consumeLocally(detail.id, quantity);
    if (_mutationsAreLocalOnly) return;
    if (_isLocalDraft) return;
    unawaited(
      _syncAddComposedProductInBackground(
        product: detail,
        menuSelections: selections,
        quantity: quantity,
        rollbackSnapshot: rollbackSnapshot,
        layoutHints: layoutHints,
      ),
    );
  }

  void _applyAddSimpleProductToUi(
    CatalogProductModel product, {
    required double unitPrice,
  }) {
    _prepareForNewAdd();
    var current = _rawSessionOrder ?? order;
    if (current == null) {
      current = OrderMapper.buildSessionPlaceholderOrder(
        tableNumber: _parsedTableNumber,
        numberOfGuests: 1,
        tableKey: _parsedTableKey,
      );
    }
    current = OrderMapper.ensureSessionDisplayHydrated(current);
    if (current.products.isEmpty) {
      current = current.copyWith(
        products: const [],
        displayEntries: const [],
        itemCount: 0,
      );
    }

    final predicted = OrderMapper.predictAppendSimpleProductFast(
      current: current,
      productName: product.name,
      unitPrice: unitPrice,
      selectedSuivreSectionIndex: selectedSuivreSection.value,
    );
    _syncOrderInSession(
      predicted,
      orderNumber,
      displayEntriesOverride: predicted.displayEntries,
      throttleUiRevision: true,
    );
  }

  void _applyAddComposedProductToUi({
    required CatalogProductModel product,
    required List<Map<String, dynamic>> menuSelections,
    int quantity = 1,
    List<OrderDisplayEntry>? layoutHints,
    String comment = '',
    int? selectedSuivreSectionIndex,
    bool isStillMenuMissing = false,
  }) {
    _prepareForNewAdd();
    var current = _rawSessionOrder ?? order;
    if (current == null) {
      current = OrderMapper.buildSessionPlaceholderOrder(
        tableNumber: _parsedTableNumber,
        numberOfGuests: 1,
        tableKey: _parsedTableKey,
      );
    }
    current = OrderMapper.ensureSessionDisplayHydrated(current);
    if (current.products.isEmpty) {
      current = current.copyWith(
        products: const [],
        displayEntries: const [],
        itemCount: 0,
      );
    }

    final hints = layoutHints ?? current.displayEntries;
    final suivreCount = OrderMapper.suivreSeparatorCount(hints);
    final suivreSplits = OrderMapper.suivreSplitPositions(hints);
    final fastId = _fastResolvedOrderId;
    final cached =
        fastId != null ? _orderRepository.cachedOrderDetail(fastId) : null;
    final suivreTarget =
        selectedSuivreSectionIndex ?? selectedSuivreSection.value;
    final qty = quantity < 1 ? 1 : quantity;

    final predicted = OrderMapper.predictAfterAppendComposedProduct(
      current: current,
      cachedDetail: cached,
      productId: product.id,
      productName: product.name,
      basePrice: product.unitPrice,
      menuSelections: menuSelections,
      quantity: qty,
      comment: comment,
      suivreSectionCount: suivreCount,
      suivreSplitHints: suivreSplits,
      layoutHints: hints,
      selectedSuivreSectionIndex: suivreTarget,
      isStillMenuMissing: isStillMenuMissing,
    );
    _syncOrderInSession(
      predicted,
      orderNumber,
      displayEntriesOverride: predicted.displayEntries,
    );
    if (predicted.products.isNotEmpty) {
      selectedProductId.value = product.id;
      selectedOrderLineIndex.value = predicted.products.length - 1;
      final newLineIndex = predicted.products.length - 1;
      expandedMenuLineIndices.add(newLineIndex);
      expandedMenuLineIndices.refresh();
      orderUiRevision.value++;
    }
  }

  Future<void> _syncAddComposedProductInBackground({
    required CatalogProductModel product,
    required List<Map<String, dynamic>> menuSelections,
    int quantity = 1,
    SessionOrder? rollbackSnapshot,
    List<OrderDisplayEntry>? layoutHints,
    String comment = '',
    int? selectedSuivreSectionIndex,
    bool isStillMenuMissing = false,
  }) async {
    final snapshot = rollbackSnapshot ??
        _rawSessionOrder ??
        OrderMapper.buildSessionPlaceholderOrder(
          tableNumber: _parsedTableNumber,
          numberOfGuests: 1,
          tableKey: _parsedTableKey,
        );
    final effectiveLayoutHints = layoutHints ?? snapshot.displayEntries;
    final epochAtEnqueue = _ticketMutationEpoch;
    final qty = quantity < 1 ? 1 : quantity;

    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: snapshot,
      apply: _applySyncedOrder,
      sync: () async {
        if (epochAtEnqueue != _ticketMutationEpoch ||
            _shouldAbortBackgroundAdd()) {
          return _rawSessionOrder ?? _emptyTicketShell(snapshot);
        }
        final id = await _resolveOrderIdForBackgroundSync();
        if (epochAtEnqueue != _ticketMutationEpoch ||
            _shouldAbortBackgroundAdd()) {
          return _rawSessionOrder ?? _emptyTicketShell(snapshot);
        }
        final hints =
            _rawSessionOrder?.displayEntries ?? effectiveLayoutHints;
        if (id == null || id <= 0) {
          final created =
              await _orderRepository.createOrderWithFirstComposedProduct(
            tableNumber: orderNumber,
            waiterId: _orderWaiterIdForWrite,
            productId: product.id,
            basePrice: product.unitPrice,
            menuSelections: menuSelections,
            quantity: qty,
            numberOfGuests: int.tryParse(snapshot.couverts),
            isStillMenuMissing: isStillMenuMissing,
          );
          if (epochAtEnqueue != _ticketMutationEpoch ||
              _shouldAbortBackgroundAdd()) {
            return _rawSessionOrder ?? _emptyTicketShell(created);
          }
          orderId = created.id;
          return created;
        }

        orderId = id;
        final suivreTarget =
            selectedSuivreSectionIndex ?? selectedSuivreSection.value;
        final updated = await _orderRepository.addComposedProductToOrder(
          orderId: id,
          productId: product.id,
          basePrice: product.unitPrice,
          menuSelections: menuSelections,
          quantity: qty,
          comment: comment,
          layoutHints: hints,
          selectedSuivreSectionIndex: suivreTarget,
          tableNumber: orderNumber,
          waiterId: _orderWaiterIdForWrite,
          expectEmptyShell: snapshot.products.isEmpty,
          isStillMenuMissing: isStillMenuMissing,
        );
        if (epochAtEnqueue != _ticketMutationEpoch ||
            _shouldAbortBackgroundAdd()) {
          return _rawSessionOrder ?? _emptyTicketShell(updated);
        }
        orderId = updated.id;
        return updated;
      },
      recover: (snap) async {
        final live = _rawSessionOrder;
        if (live != null) return live;
        return _emptyTicketShell(snap);
      },
      onError: (error) =>
          _showOptimisticMutationError('ajouter le menu', error),
    );
  }

  Future<int?> _resolveOrderIdForBackgroundSync() async {
    final live = _rawSessionOrder;
    final liveEmpty = live == null || live.products.isEmpty;
    final fast = _fastResolvedOrderId;

    // After delete-all the cached id may be cancelled/gone. Prefer the table's
    // live active order so re-add / Demande use a real id.
    if (liveEmpty || fast == null || fast <= 0) {
      final resolved =
          await _orderRepository.resolveOrderIdForTableNumber(orderNumber);
      if (resolved != null && resolved > 0) {
        if (orderId != resolved) {
          orderId = resolved;
        }
        return resolved;
      }
    }

    if (fast != null && fast > 0) return fast;

    // Local session-only shell (id <= 0): create with the first selected item
    // instead of attaching whatever order the table list might still reference.
    final current = order;
    if (orderId == null || orderId! <= 0) {
      if (current == null || current.isLocalOnly) {
        return null;
      }
    }

    final resolved =
        await _orderRepository.resolveOrderIdForTableNumber(orderNumber);
    if (resolved != null && resolved > 0) {
      orderId = resolved;
      return resolved;
    }

    // Prefer the id we already opened with (create / seedOrder) when tables
    // list has not yet published the new active order.
    if (orderId != null && orderId! > 0) return orderId;
    if (current != null && current.id > 0 && !current.isLocalOnly) {
      return current.id;
    }
    return null;
  }

  Future<void> _setOrderLineQuantity(int lineIndex, int qty) async {
    final id = resolvedOrderId;
    final current = order;
    if (current == null) return;

    final currentQty = int.tryParse(current.products[lineIndex].quantity) ?? 1;
    if (qty < currentQty &&
        _blockIfCannotDeleteOrDecreaseAfterSend(lineIndex)) {
      return;
    }

    final productId = _productIdForLineIndex(lineIndex, current);
    if (productId != null && qty > currentQty) {
      final catalog = catalogProductByName(current.products[lineIndex].name) ??
          CatalogProductModel(
            id: productId,
            name: current.products[lineIndex].name,
            price: '0',
            categoryId: 0,
            categoryName: '',
            isComposed: false,
            isActive: true,
          );
      final delta = qty - currentQty;
      final allowed = await _ensureStockAllowsAdd(catalog, qty: delta);
      if (!allowed) return;
    }

    if (id == null || id <= 0 || _mutationsAreLocalOnly) {
      if (!_mutationsAreLocalOnly && !_isLocalDraft) return;
      if (qty <= 0) {
        cancelOrderLine(lineIndex);
        return;
      }
      final predicted = OrderMapper.predictAfterSetLineQuantityAtIndex(
        current: current,
        lineIndex: lineIndex,
        qty: qty,
      );
      _syncOrderInSession(predicted, orderNumber);
      _setLocalDraftLineQtyAt(lineIndex, qty);
      _adjustStockDeltaForQtyChange(
        productId: productId,
        fromQty: currentQty,
        toQty: qty,
      );
      return;
    }

    await _optimisticSetLineQuantity(
      orderId: id,
      current: current,
      lineIndex: lineIndex,
      qty: qty,
    );
    _adjustStockDeltaForQtyChange(
      productId: productId,
      fromQty: currentQty,
      toQty: qty,
    );
  }

  void _adjustStockDeltaForQtyChange({
    required int? productId,
    required int fromQty,
    required int toQty,
  }) {
    if (productId == null || productId <= 0) return;
    final diff = toQty - fromQty;
    if (diff > 0) {
      stockVisual.consumeLocally(productId, diff);
    } else if (diff < 0) {
      stockVisual.restoreLocally(productId, -diff);
    }
  }

  int? _productIdForLineIndex(int lineIndex, SessionOrder current) {
    if (lineIndex < 0 || lineIndex >= current.products.length) return null;
    if (lineIndex < _localDraftLines.length) {
      final draftId = _localDraftLines[lineIndex].productId;
      if (draftId > 0) return draftId;
    }
    return catalogProductByName(current.products[lineIndex].name)?.id;
  }

  void _syncOrderInSession(
    SessionOrder updated,
    String displayNumber, {
    List<OrderDisplayEntry>? displayEntriesOverride,
    bool throttleUiRevision = false,
  }) {
    if (!Get.isRegistered<SessionController>()) return;

    // Refresh offered flag once per sync (not per ticket-row Obx rebuild).
    if (updated.id > 0) {
      orderId ??= updated.id;
      _refreshOrderOfferedCache();
    }

    var displayEntries = displayEntriesOverride ?? updated.displayEntries;
    final synced = updated.copyWith(
      displayEntries: displayEntries,
      itemCount: updated.products.isNotEmpty
          ? updated.products.length
          : updated.itemCount,
    );

    // Skip identical writes — rapid bg sync must not thrash Obx rebuilds.
    // Also require the same under-suivre product count so a flattened sync
    // cannot be ignored while the visible suite layout is wrong.
    // Session list shows impression / couverts / poste — those must sync too.
    final existing = _rawSessionOrder;
    if (existing != null &&
        existing.id == synced.id &&
        existing.total == synced.total &&
        existing.impressionCount == synced.impressionCount &&
        existing.couverts == synced.couverts &&
        existing.poste == synced.poste &&
        existing.profitCenter == synced.profitCenter &&
        existing.products.length == synced.products.length &&
        OrderMapper.productEntryCount(existing.displayEntries) ==
            OrderMapper.productEntryCount(synced.displayEntries) &&
        OrderMapper.suivreSeparatorCount(existing.displayEntries) ==
            OrderMapper.suivreSeparatorCount(synced.displayEntries) &&
        OrderMapper.demandeSeparatorCount(existing.displayEntries) ==
            OrderMapper.demandeSeparatorCount(synced.displayEntries) &&
        OrderMapper.layoutHasProductsUnderPendingSuivre(
              existing.displayEntries) ==
            OrderMapper.layoutHasProductsUnderPendingSuivre(
              synced.displayEntries) &&
        !_liveItemIdsDiffer(existing, synced) &&
        !_lineMenuOrSeatDiffer(existing, synced) &&
        !OrderMapper.orderLineMessagesDiffer(existing, synced)) {
      _reconcileCatalogSelection(source: synced);
      return;
    }

    // Always write the real ticket; never mask an optimistic add/delete.
    if (synced.id > 0) {
      _orderRepository.bumpDetailRevision(synced.id);
      if (synced.products.isNotEmpty || displayEntries.isNotEmpty) {
        _orderRepository.clearEmptyShellDisplay(synced.id);
      }
    }

    // Keep seed in sync so back-navigation always has the latest total.
    if (seedOrder != null &&
        (seedOrder!.id == synced.id ||
            seedOrder!.number == synced.number ||
            seedOrder!.number == displayNumber)) {
      seedOrder = synced;
    }

    Get.find<SessionController>().updateOrderRow(
      synced,
      replaceDetail: true,
    );
    _refreshKitchenSentFlag(synced);
    _reconcileCatalogSelection(source: synced);
    _applySeatPreference();

    final now = DateTime.now();
    final shouldBumpRevision = !throttleUiRevision ||
        _lastOrderUiRevisionAt == null ||
        now.difference(_lastOrderUiRevisionAt!) >= _orderUiRevisionMinInterval;
    if (shouldBumpRevision) {
      _lastOrderUiRevisionAt = now;
      orderUiRevision.value++;
    }

    final id = synced.id;
    if (id > 0 && Get.isRegistered<OrderRepository>()) {
      unawaited(
        Get.find<OrderRepository>().persistSuivreLayoutHints(
          id,
          displayEntries,
        ),
      );
    }
  }

  bool isProductInOrder(
    CatalogProductModel product, {
    SessionOrder? source,
  }) {
    return productQuantityInOrder(product, source: source) > 0;
  }

  Future<void> incrementProduct(int productIndex) async {
    if (_blockIfOrderOffered()) return;
    await _mutateLineQuantity(productIndex, 1);
  }

  Future<void> decrementProduct(int productIndex) async {
    if (_blockIfOrderOffered()) return;
    await _mutateLineQuantity(productIndex, -1);
  }

  void _applyLocalProductOffer(SessionOrder currentOrder, int productIndex) {
    final offered = currentOrder.products[productIndex].copyWith(
      isOffered: true,
      price: '0,00',
    );
    final updatedProducts = [...currentOrder.products];
    updatedProducts[productIndex] = offered;
    final updatedEntries = [
      for (final entry in currentOrder.displayEntries)
        if (entry.type == OrderDisplayEntryType.product &&
            entry.lineIndex == productIndex &&
            entry.product != null)
          OrderDisplayEntry.product(
            product: entry.product!.copyWith(
              isOffered: true,
              price: '0,00',
            ),
            lineIndex: productIndex,
            sectionIndex: entry.sectionIndex ?? 0,
            courseNumber: entry.courseNumber,
            itemId: entry.itemId,
          )
        else
          entry,
    ];
    // Keep draft in sync so Send PUT includes `is_offer`.
    if (productIndex >= 0 && productIndex < _localDraftLines.length) {
      _localDraftLines[productIndex] = _localDraftLines[productIndex].copyWith(
        isOffered: true,
        unitPrice: 0,
      );
    }
    _syncOrderInSession(
      currentOrder.copyWith(
        products: updatedProducts,
        displayEntries: updatedEntries,
      ),
      orderNumber,
      displayEntriesOverride: updatedEntries,
    );
    AppSnackbar.show(
      'Offert',
      '${currentOrder.products[productIndex].name} a été offert.',
      snackPosition: SnackPosition.BOTTOM,
      margin: const EdgeInsets.all(16),
      duration: const Duration(seconds: 2),
    );
  }

  bool _isOrderIdNotFoundError(Object error) {
    if (error is! ApiException) return false;
    final msg = error.message.toLowerCase();
    return error.statusCode == 404 ||
        msg.contains('order id not found') ||
        msg.contains('the order id not found') ||
        msg.contains('commande introuvable') ||
        (msg.contains('order') && msg.contains('not found')) ||
        (msg.contains('order') && msg.contains('introuvable'));
  }

  Future<void> offerProduct(int productIndex) async {
    if (!hasOffertAccess) return;
    if (_blockIfOrderOffered()) return;

    final currentOrder = order;
    if (currentOrder == null ||
        productIndex < 0 ||
        productIndex >= currentOrder.products.length) {
      return;
    }

    // Optimistic UI + draft flag for next Send (local-first tickets).
    _applyLocalProductOffer(currentOrder, productIndex);

    final id = resolvedOrderId;
    if (id == null ||
        id <= 0 ||
        _isLocalDraft ||
        currentOrder.isLocalOnly) {
      return;
    }

    // Server-backed line → PUT `is_offer` immediately (don't wait for Send).
    var serverItemId = 0;
    for (final entry in currentOrder.displayEntries) {
      if (entry.type == OrderDisplayEntryType.product &&
          entry.lineIndex == productIndex) {
        serverItemId = entry.itemId ?? 0;
        break;
      }
    }
    if (serverItemId <= 0) return;

    isAddingProduct.value = true;
    try {
      final updated = await _orderRepository.applyOfferAtLineIndex(
        orderId: id,
        lineIndex: productIndex,
      );
      _syncOrderInSession(updated, orderNumber);
    } on ApiException catch (e) {
      debugPrint(_orderRepository.lastAddItemLog);
      // Local offer already applied — ignore not-found; surface other errors.
      if (_isOrderIdNotFoundError(e)) return;
      ApiDebugDialog.show(title: 'Erreur offre', body: e.message);
    } catch (_) {
      AppSnackbar.show('Erreur', 'Impossible d\'offrir l\'article.');
    } finally {
      isAddingProduct.value = false;
    }
  }

  Future<void> _mutateLineQuantity(int productIndex, int delta) async {
    final id = resolvedOrderId;
    final currentOrder = order;
    if (currentOrder == null ||
        productIndex < 0 ||
        productIndex >= currentOrder.products.length) {
      return;
    }

    if (delta < 0 &&
        _blockIfCannotDeleteOrDecreaseAfterSend(productIndex)) {
      return;
    }

    final line = currentOrder.products[productIndex];
    if (delta < 0) {
      final qty = int.tryParse(line.quantity) ?? 1;
      if (qty <= 1) {
        cancelOrderLine(productIndex);
        return;
      }
    }

    final productId = _productIdForLineIndex(productIndex, currentOrder);
    if (delta > 0 && productId != null) {
      final catalog = catalogProductByName(line.name) ??
          CatalogProductModel(
            id: productId,
            name: line.name,
            price: '0',
            categoryId: 0,
            categoryName: '',
            isComposed: false,
            isActive: true,
          );
      final allowed = await _ensureStockAllowsAdd(catalog, qty: delta);
      if (!allowed) return;
    }

    if (_mutationsAreLocalOnly || id == null || id <= 0) {
      if (!_mutationsAreLocalOnly && !_isLocalDraft) {
        AppSnackbar.show('Erreur', 'Commande introuvable pour cette table.');
        return;
      }
      final predicted = OrderMapper.predictAfterAdjustLineQuantityAtIndex(
        current: currentOrder,
        lineIndex: productIndex,
        delta: delta,
      );
      _syncOrderInSession(predicted, orderNumber);
      final newQty = (int.tryParse(line.quantity) ?? 1) + delta;
      _setLocalDraftLineQtyAt(productIndex, newQty);
      if (productId != null) {
        if (delta > 0) {
          stockVisual.consumeLocally(productId, delta);
        } else {
          stockVisual.restoreLocally(productId, -delta);
        }
      }
      return;
    }

    await _optimisticAdjustLineQuantity(
      orderId: id,
      current: currentOrder,
      lineIndex: productIndex,
      delta: delta,
    );
    if (productId != null) {
      if (delta > 0) {
        stockVisual.consumeLocally(productId, delta);
      } else {
        stockVisual.restoreLocally(productId, -delta);
      }
    }
  }

  void _cancelSuivreSectionLocally(
    int sectionIndex,
    SessionOrder currentOrder,
  ) {
    final lineIndices = OrderMapper.productLineIndicesForSection(
      currentOrder.displayEntries,
      sectionIndex,
    );
    final trimmedDisplay = OrderMapper.removeSuivreSectionFromDisplay(
      currentOrder.displayEntries,
      sectionIndex,
    );

    final sortedIndices = lineIndices.toList()
      ..sort((a, b) => b.compareTo(a));
    for (final i in sortedIndices) {
      if (i >= 0 && i < currentOrder.products.length) {
        final line = currentOrder.products[i];
        final productId =
            _productIdForLineIndex(i, currentOrder) ??
                catalogProductByName(line.name)?.id;
        final qty = int.tryParse(line.quantity) ?? 1;
        if (productId != null && productId > 0) {
          stockVisual.restoreLocally(productId, qty);
        }
      }
      _removeLocalDraftLineAt(i);
    }

    collapsedSuivreSections.remove(sectionIndex);
    collapsedSuivreSections.refresh();
    if (selectedSuivreSection.value == sectionIndex) {
      selectedSuivreSection.value = null;
    }
    suivreUiRevision.value++;
    if (selectedOrderLineIndex.value != null &&
        lineIndices.contains(selectedOrderLineIndex.value)) {
      selectedOrderLineIndex.value = null;
    }

    final optimisticProducts = [
      for (final entry in trimmedDisplay)
        if (entry.type == OrderDisplayEntryType.product && entry.product != null)
          entry.product!,
    ];
    final total = optimisticProducts.isEmpty
        ? OrderMapper.formatPrice('0')
        : OrderMapper.formatPrice(
            optimisticProducts
                .fold<double>(
                  0,
                  (sum, line) => sum + _parseFormattedLineTotal(line.price),
                )
                .toStringAsFixed(2),
          );

    _syncOrderInSession(
      currentOrder.copyWith(
        products: optimisticProducts,
        displayEntries: trimmedDisplay,
        itemCount: optimisticProducts.length,
        total: total,
      ),
      orderNumber,
      displayEntriesOverride: trimmedDisplay,
    );

    final id = orderId ?? currentOrder.id;
    if (id > 0) {
      unawaited(
        _orderRepository.persistSuivreLayoutHints(id, trimmedDisplay),
      );
    }
  }

  Future<void> cancelSuivreSection(int sectionIndex) async {
    if (_blockIfOrderOffered()) return;
    if (_blockIfCannotCancelSuivreSection(sectionIndex)) return;

    final currentOrder = order;
    if (currentOrder == null) return;

    if (_isLocalDraft || _mutationsAreLocalOnly) {
      _cancelSuivreSectionLocally(sectionIndex, currentOrder);
      return;
    }

    final id = resolvedOrderId ?? await _ensureResolvedOrderId();
    if (id == null || id <= 0) {
      AppSnackbar.show('Erreur', 'Commande introuvable pour cette table.');
      return;
    }

    final lineIndices = OrderMapper.productLineIndicesForSection(
      currentOrder.displayEntries,
      sectionIndex,
    );
    final trimmedDisplay = OrderMapper.removeSuivreSectionFromDisplay(
      currentOrder.displayEntries,
      sectionIndex,
    );
    final trimmedSuivre =
        OrderMapper.suivreSeparatorCount(trimmedDisplay);
    final trimmedProducts =
        OrderMapper.productEntryCount(trimmedDisplay);

    // Suppress cancelled suite item ids so background refresh cannot resurrect.
    for (final entry in currentOrder.displayEntries) {
      if (entry.type != OrderDisplayEntryType.product) continue;
      if ((entry.sectionIndex ?? 0) != sectionIndex) continue;
      _suppressDeletedLine(entry.itemId, orderId: id);
    }

    collapsedSuivreSections.remove(sectionIndex);
    collapsedSuivreSections.refresh();
    if (selectedSuivreSection.value == sectionIndex) {
      selectedSuivreSection.value = null;
    }
    suivreUiRevision.value++;
    if (selectedOrderLineIndex.value != null &&
        lineIndices.contains(selectedOrderLineIndex.value)) {
      selectedOrderLineIndex.value = null;
    }

    // Optimistic: remove items + the À SUIVRE row immediately.
    final optimisticProducts = [
      for (final entry in trimmedDisplay)
        if (entry.type == OrderDisplayEntryType.product && entry.product != null)
          entry.product!,
    ];
    final revisionAtStart = _orderRepository.detailRevision(id);
    _orderRepository.bumpDetailRevision(id);
    _invalidateBackgroundApplies();

    _syncOrderInSession(
      currentOrder.copyWith(
        products: optimisticProducts,
        displayEntries: trimmedDisplay,
        itemCount: optimisticProducts.length,
        total: optimisticProducts.isEmpty
            ? OrderMapper.formatPrice('0')
            : currentOrder.total,
      ),
      orderNumber,
      displayEntriesOverride: trimmedDisplay,
    );
    // Persist off the critical path — awaiting here let late syncs wipe a
    // newly recreated À SUIVRE while this cancel was still in flight.
    unawaited(_orderRepository.persistSuivreLayoutHints(id, trimmedDisplay));

    isAddingProduct.value = true;
    try {
      SessionOrder updated;
      if (lineIndices.isNotEmpty) {
        updated = await _orderRepository.cancelOrderLinesAtIndices(
          orderId: id,
          lineIndices: lineIndices,
          previousDisplayEntries: trimmedDisplay,
        );
      } else {
        updated = await _orderRepository.syncDisplayFromTrimmedLayout(
          id,
          trimmedDisplay: trimmedDisplay,
        );
      }
      if (updated.id > 0) orderId = updated.id;

      final live = _rawSessionOrder;
      final liveSuivre = live == null
          ? 0
          : OrderMapper.suivreSeparatorCount(live.displayEntries);
      final liveProducts = live == null
          ? 0
          : OrderMapper.productEntryCount(live.displayEntries);
      final revisionMoved =
          _orderRepository.detailRevision(id) != revisionAtStart + 1;
      // Waiter already opened a new suite / added items — never overwrite.
      if (revisionMoved ||
          liveSuivre > trimmedSuivre ||
          liveProducts > trimmedProducts) {
        _releaseDeletedLinesConfirmedBy(updated);
        if (live != null) {
          unawaited(
            _orderRepository.persistSuivreLayoutHints(id, live.displayEntries),
          );
        }
        return;
      }

      // Keep the waiter-trimmed layout — only refresh product payloads/ids.
      final cleanedDisplay = OrderMapper.stabilizeLiveLayoutWithServer(
        live: trimmedDisplay,
        server: updated.displayEntries,
      );
      final cleanedProducts = [
        for (final entry in cleanedDisplay)
          if (entry.type == OrderDisplayEntryType.product &&
              entry.product != null)
            entry.product!,
      ];
      await _orderRepository.persistSuivreLayoutHints(id, cleanedDisplay);
      _syncOrderInSession(
        updated.copyWith(
          products: cleanedProducts,
          displayEntries: cleanedDisplay,
          itemCount: cleanedProducts.length,
          total: cleanedProducts.isEmpty
              ? OrderMapper.formatPrice('0')
              : updated.total,
        ),
        orderNumber,
        displayEntriesOverride: cleanedDisplay,
      );
    } on ApiException catch (e) {
      debugPrint(_orderRepository.lastAddItemLog);
      ApiDebugDialog.show(title: 'Erreur annulation', body: e.message);
    } catch (_) {
      AppSnackbar.show('Erreur', 'Impossible d\'annuler cette suite.');
    } finally {
      isAddingProduct.value = false;
    }
  }

  void cancelOrderLine(int productIndex) {
    if (_blockIfOrderOffered()) return;
    if (_blockIfCannotDeleteOrDecreaseAfterSend(productIndex)) return;
    unawaited(_cancelOrderLine(productIndex));
  }

  /// Optimistic remove locally, then cancel on the API in the background.
  Future<void> _cancelOrderLine(int productIndex) async {
    final currentOrder = order;
    if (currentOrder == null ||
        productIndex < 0 ||
        productIndex >= currentOrder.products.length) {
      return;
    }

    // Abort in-flight adds only when clearing the whole ticket — partial
    // deletes must not discard items the waiter adds immediately after.
    final predicted = OrderMapper.predictAfterCancelLineAtIndex(
      currentOrder,
      productIndex,
    );
    final clearingTicket = predicted.products.isEmpty;
    if (clearingTicket) {
      _ticketMutationEpoch++;
      _discardPendingSimpleAdds();
    }

    final line = currentOrder.products[productIndex];
    final catalog = catalogProductByName(line.name);
    final restoreProductId =
        _productIdForLineIndex(productIndex, currentOrder) ?? catalog?.id;
    final restoreQty = int.tryParse(line.quantity) ?? 1;
    if (catalog != null && selectedProductId.value == catalog.id) {
      selectedProductId.value = null;
    }
    if (selectedOrderLineIndex.value == productIndex) {
      selectedOrderLineIndex.value = null;
    }

    final snapshot = OrderOptimisticSync.deepSnapshot(currentOrder);
    int? deletedItemId;
    for (final entry in currentOrder.displayEntries) {
      if (entry.type == OrderDisplayEntryType.product &&
          entry.lineIndex == productIndex) {
        deletedItemId = entry.itemId;
        break;
      }
    }

    final predictedAfterCancel = predicted;
    final activeId = orderId ?? currentOrder.id;
    logOrderDelete(
      phase: 'tap',
      orderId: activeId > 0 ? activeId : null,
      tableNumber: orderNumber,
      lineIndex: productIndex,
      itemId: deletedItemId,
      productName: line.name,
      clearingAll: predictedAfterCancel.products.isEmpty,
    );
    _suppressDeletedLine(deletedItemId, orderId: activeId);
    // Also suppress every remaining line id when clearing the ticket so a
    // late add response (new ids) is still blocked by empty-shell + epoch.
    if (predictedAfterCancel.products.isEmpty && activeId > 0) {
      for (final entry in currentOrder.displayEntries) {
        if (entry.type != OrderDisplayEntryType.product) continue;
        final id = entry.itemId ?? 0;
        if (id > 0) {
          _orderRepository.suppressOrderItemIds(activeId, [id]);
        }
      }
      _orderRepository.rememberEmptyShellDisplay(activeId);
      unawaited(_orderRepository.persistSuivreLayoutHints(activeId, const []));
      selectedProductId.value = null;
      selectedOrderLineIndex.value = null;
    }
    _syncOrderInSession(
      predicted,
      orderNumber,
      displayEntriesOverride: predicted.displayEntries,
    );

    if (restoreProductId != null && restoreProductId > 0) {
      stockVisual.restoreLocally(restoreProductId, restoreQty);
    }

    if (_isLocalDraft || _mutationsAreLocalOnly) {
      _removeLocalDraftLineAt(productIndex);
    }

    if (_mutationsAreLocalOnly) {
      return;
    }

    // Clearing the ticket: one cancel-all that keeps/recreates an open order.
    // Per-line cancels let the API cancel the whole order → "ORDER ID not found".
    if (predicted.products.isEmpty) {
      _syncCancelAllInBackground(rollbackSnapshot: snapshot);
      return;
    }

    _syncCancelLineInBackground(
      lineIndex: productIndex,
      itemId: deletedItemId,
      rollbackSnapshot: snapshot,
    );
  }

  void _syncCancelAllInBackground({
    required SessionOrder rollbackSnapshot,
  }) {
    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: rollbackSnapshot,
      apply: _applyDeleteSyncSilently,
      sync: () async {
        final id = await _resolveOrderIdForBackgroundSync();
        if (id == null || id <= 0) {
          return _rawSessionOrder ?? rollbackSnapshot;
        }
        orderId = id;
        final updated = await _orderRepository.cancelAllVisibleLines(
          orderId: id,
          previousDisplayEntries: const [],
          tableNumber: orderNumber,
        );
        if (updated.id > 0) {
          orderId = updated.id;
          seedOrder = updated;
        }
        final live = _rawSessionOrder;
        if (live != null && live.products.isNotEmpty) {
          _orderRepository.clearEmptyShellDisplay(
            updated.id > 0 ? updated.id : id,
          );
          _orderRepository.clearPendingLocalDeleteFlag(
            updated.id > 0 ? updated.id : id,
          );
        }
        return updated;
      },
      recover: (snap) async {
        final id = _fastResolvedOrderId ?? snap.id;
        final live = _rawSessionOrder;
        if (live != null) return live;
        if (id > 0) {
          return _orderRepository.getOrderDetail(
            id,
            previousDisplayEntries: snap.displayEntries,
          );
        }
        return snap;
      },
      onError: (error) {
        if (error is ApiException) {
          final msg = error.message.toLowerCase();
          if (error.statusCode == 404 ||
              msg.contains('not found') ||
              msg.contains('introuvable')) {
            return;
          }
        }
        _showOptimisticMutationError('annuler les articles', error);
      },
    );
  }

  @override
  void onClose() {
    OrderMapper.preferredSeatNumber = null;
    _discardPendingSimpleAdds();
    stockVisual.dispose();
    super.onClose();
  }

  void _syncCancelLineInBackground({
    required int lineIndex,
    required SessionOrder rollbackSnapshot,
    int? itemId,
  }) {
    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: rollbackSnapshot,
      apply: _applyDeleteSyncSilently,
      sync: () async {
        final id = await _resolveOrderIdForBackgroundSync();
        if (id == null || id <= 0) {
          return _rawSessionOrder ?? rollbackSnapshot;
        }

        orderId = id;
        final liveLayout = _rawSessionOrder?.displayEntries ?? const [];
        // If the waiter already cleared the ticket, use cancel-all (keep open /
        // recreate) instead of another single-line cancel that would cancel
        // the order on the API.
        final live = _rawSessionOrder;
        final SessionOrder updated;
        if (live != null && live.products.isEmpty) {
          updated = await _orderRepository.cancelAllVisibleLines(
            orderId: id,
            previousDisplayEntries: const [],
            tableNumber: orderNumber,
          );
        } else {
          updated = await _orderRepository.cancelOrderLineAtIndex(
            orderId: id,
            lineIndex: lineIndex,
            itemId: itemId,
            previousDisplayEntries: liveLayout,
            tableNumber: orderNumber,
          );
        }
        if (updated.id > 0) orderId = updated.id;
        final liveAfter = _rawSessionOrder;
        if (liveAfter != null && liveAfter.products.isNotEmpty) {
          _orderRepository.clearEmptyShellDisplay(
            updated.id > 0 ? updated.id : id,
          );
          _orderRepository.clearPendingLocalDeleteFlag(
            updated.id > 0 ? updated.id : id,
          );
        }
        return updated;
      },
      recover: (snap) async {
        // Keep suppress on failure — do not resurrect the deleted line.
        final id = _fastResolvedOrderId ?? snap.id;
        final live = _rawSessionOrder;
        if (live != null) return live;
        if (id > 0) {
          return _orderRepository.getOrderDetail(
            id,
            previousDisplayEntries: snap.displayEntries,
          );
        }
        return snap;
      },
      onError: (error) {
        _showOptimisticMutationError('annuler l\'article', error);
      },
    );
  }

  Future<void> _optimisticAdjustLineQuantity({
    required int orderId,
    required SessionOrder current,
    required int lineIndex,
    required int delta,
  }) async {
    final snapshot = OrderOptimisticSync.deepSnapshot(current);

    final predicted = OrderMapper.predictAfterAdjustLineQuantityAtIndex(
      current: current,
      lineIndex: lineIndex,
      delta: delta,
    );
    _syncOrderInSession(predicted, orderNumber);

    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: snapshot,
      apply: (updated) {
        // Never adopt an empty / replacement shell after a qty tweak.
        if (updated.products.isEmpty && snapshot.products.isNotEmpty) {
          return;
        }
        _applySyncedOrder(updated);
      },
      sync: () async {
        final updated = await _orderRepository.adjustOrderLineQuantityAtIndex(
          orderId: orderId,
          lineIndex: lineIndex,
          delta: delta,
          previousDisplayEntries:
              order?.displayEntries ?? predicted.displayEntries,
        );
        if (updated.id > 0) this.orderId = updated.id;
        return updated;
      },
      recover: (snap) async {
        try {
          final recovered = await _orderRepository.getOrderDetail(
            this.orderId ?? orderId,
            previousDisplayEntries: snap.displayEntries,
          );
          if (recovered.products.isEmpty && snap.products.isNotEmpty) {
            return snap;
          }
          return recovered;
        } catch (_) {
          return snap;
        }
      },
      onError: (error) =>
          _showOptimisticMutationError('modifier la quantité', error),
    );
  }

  Future<void> _optimisticSetLineQuantity({
    required int orderId,
    required SessionOrder current,
    required int lineIndex,
    required int qty,
  }) async {
    final snapshot = OrderOptimisticSync.deepSnapshot(current);

    final predicted = OrderMapper.predictAfterSetLineQuantityAtIndex(
      current: current,
      lineIndex: lineIndex,
      qty: qty,
    );
    _syncOrderInSession(predicted, orderNumber);

    _optimisticSync.enqueue(
      syncKey: _optimisticSyncKey,
      snapshot: snapshot,
      apply: (updated) {
        if (updated.products.isEmpty && snapshot.products.isNotEmpty) {
          return;
        }
        _applySyncedOrder(updated);
      },
      sync: () async {
        final updated = await _orderRepository.setOrderLineQuantityAtIndex(
          orderId: orderId,
          lineIndex: lineIndex,
          qty: qty,
        );
        if (updated.id > 0) this.orderId = updated.id;
        return updated;
      },
      recover: (snap) async {
        try {
          final recovered = await _orderRepository.getOrderDetail(
            this.orderId ?? orderId,
            previousDisplayEntries: snap.displayEntries,
          );
          if (recovered.products.isEmpty && snap.products.isNotEmpty) {
            return snap;
          }
          return recovered;
        } catch (_) {
          return snap;
        }
      },
      onError: (error) =>
          _showOptimisticMutationError('modifier la quantité', error),
    );
  }

  void _showOptimisticMutationError(String action, Object error) {
    if (error is ApiException) {
      debugPrint(_orderRepository.lastAddItemLog);
      ApiDebugDialog.show(title: 'Erreur', body: error.message);
      return;
    }
    AppSnackbar.show('Erreur', 'Impossible de $action.');
  }

  String _freshDemandeTimeLabel() {
    return OrderMapper.formatDemandeTime(
          DateTime.now().toUtc().toIso8601String(),
        ) ??
        '--:--:--';
  }

  SessionOrder _predictAfterSuivreDemande({
    required SessionOrder current,
    required int sectionIndex,
    String? demandeTimeLabel,
  }) {
    return OrderMapper.rebuildOrderAfterSuivreDemande(
      serverOrder: current,
      liveLayout: current.displayEntries,
      suivreSectionIndex: sectionIndex,
      demandeTimeLabel: demandeTimeLabel ?? _freshDemandeTimeLabel(),
    );
  }

  void _showKitchenMutationError({
    required String title,
    required String action,
    required Object error,
  }) {
    if (error is ApiException) {
      if (_orderRepository.lastKitchenSendLog != null) {
        debugPrint(_orderRepository.lastKitchenSendLog);
      }
      // Prefer the short API message — kitchen logs contain ── markers that
      // would otherwise collapse to a generic "Une erreur est survenue".
      final message = error.message.trim();
      ApiDebugDialog.show(
        title: title,
        body: message.isNotEmpty
            ? message
            : (_orderRepository.lastKitchenSendLog ??
                'Impossible de $action.'),
      );
      return;
    }
    AppSnackbar.show(
      'Erreur',
      'Impossible de $action.',
      snackPosition: SnackPosition.BOTTOM,
      margin: const EdgeInsets.all(16),
    );
  }

  int _resolveDraftCourseNumber() {
    // Seat tabs: courses restart at 1 on every seat.
    if (hasMultipleSeats && (selectedSuivreSection.value ?? 0) <= 0) {
      return _latestCourseForSeat(selectedSeat.value);
    }
    final layout = order?.displayEntries ?? const [];
    return OrderMapper.resolveAppendCourseNumberFromLayout(
          layout,
          selectedSectionIndex: selectedSuivreSection.value,
        ) ??
        1;
  }

  double _parseFormattedLineTotal(String price) {
    final normalized = price
        .replaceAll('€', '')
        .replaceAll('\u00a0', '')
        .replaceAll(' ', '')
        .replaceAll(',', '.')
        .trim();
    return double.tryParse(normalized) ?? 0;
  }

  void _trackLocalDraftAddSimple(
    CatalogProductModel product, {
    double? enteredUnitPrice,
  }) {
    _localDraftLines.add(
      LocalDraftLine(
        productId: product.id,
        unitPrice: _resolveSimpleAddUnitPrice(product, enteredUnitPrice),
        enteredPrice: _enteredPriceFor(product, enteredUnitPrice),
        courseNumber: _resolveDraftCourseNumber(),
        seatNumber: selectedSeat.value,
      ),
    );
  }

  double _resolveSimpleAddUnitPrice(
    CatalogProductModel product,
    double? enteredUnitPrice,
  ) {
    if (enteredUnitPrice != null && enteredUnitPrice > 0) {
      return enteredUnitPrice;
    }
    return product.unitPrice;
  }

  double? _enteredPriceFor(
    CatalogProductModel product,
    double? enteredUnitPrice,
  ) {
    if (enteredUnitPrice == null || enteredUnitPrice <= 0) return null;
    if (product.requiresCashierPrice) return enteredUnitPrice;
    return null;
  }

  void _trackLocalDraftAddComposed({
    required CatalogProductModel product,
    required List<Map<String, dynamic>> menuSelections,
    int quantity = 1,
    String comment = '',
    bool isStillMenuMissing = false,
  }) {
    final supplement = MenuMapper.menuSelectionsSupplement(menuSelections);
    _localDraftLines.add(
      LocalDraftLine(
        productId: product.id,
        unitPrice: product.unitPrice + supplement,
        qty: quantity < 1 ? 1 : quantity,
        menuSelections: menuSelections,
        comment: comment,
        courseNumber: _resolveDraftCourseNumber(),
        seatNumber: selectedSeat.value,
        isStillMenuMissing: isStillMenuMissing,
      ),
    );
  }

  void _removeLocalDraftLineAt(int index) {
    if (index >= 0 && index < _localDraftLines.length) {
      _localDraftLines.removeAt(index);
    }
  }

  void _setLocalDraftLineQtyAt(int index, int qty) {
    if (index < 0 || index >= _localDraftLines.length || qty < 1) return;
    _localDraftLines[index] = _localDraftLines[index].copyWith(qty: qty);
  }

  /// True when any product line already has a server item id (2nd+ Send).
  bool _layoutHasServerItemIds(List<OrderDisplayEntry> layout) {
    for (final entry in layout) {
      if (entry.type != OrderDisplayEntryType.product) continue;
      if ((entry.itemId ?? 0) > 0) return true;
    }
    return false;
  }

  List<LocalDraftLine> _buildDraftLinesForSend({
    List<OrderDisplayEntry>? layout,
    SessionOrder? source,
  }) {
    final current = source ?? order;
    if (current == null) return const [];

    final effectiveLayout = OrderMapper.stripEmptySuivreSectionsForCreate(
      layout ?? current.displayEntries,
    );

    final rebuilt = <LocalDraftLine>[];
    final usedDraftIndexes = <int>{};
    var course = 1;

    // Walk display order so multi-suivre courses stay correct on POST/PUT.
    for (final entry in effectiveLayout) {
      if (entry.isSectionDivider) {
        final above = entry.courseNumber;
        if (above != null && above > 0) {
          course = above + 1;
        } else {
          final section = entry.sectionIndex ?? 0;
          course = section > 0 ? section + 1 : 2;
        }
        continue;
      }
      if (entry.type != OrderDisplayEntryType.product) continue;

      final lineIndex = entry.lineIndex;
      final line = entry.product ??
          ((lineIndex != null &&
                  lineIndex >= 0 &&
                  lineIndex < current.products.length)
              ? current.products[lineIndex]
              : null);
      if (line == null) continue;

      final catalog = catalogProductByName(line.name);
      // After first Send, `_localDraftLines` only holds *new* adds (not 1:1
      // with lineIndex). Attach drafts only to unsynced rows (itemId 0).
      LocalDraftLine? tracked;
      final serverItemId = entry.itemId ?? 0;
      if (serverItemId <= 0 && catalog != null) {
        // Prefer a draft that still carries menu_selections for platters.
        final preferMenus =
            line.menuItems.isNotEmpty || (catalog.isComposed);
        for (var pass = 0; pass < 2 && tracked == null; pass++) {
          for (var d = 0; d < _localDraftLines.length; d++) {
            if (usedDraftIndexes.contains(d)) continue;
            final candidate = _localDraftLines[d];
            if (candidate.productId != catalog.id) continue;
            if (pass == 0 && preferMenus && candidate.menuSelections.isEmpty) {
              continue;
            }
            tracked = candidate;
            usedDraftIndexes.add(d);
            break;
          }
        }
      }
      if (tracked == null &&
          serverItemId <= 0 &&
          lineIndex != null &&
          lineIndex >= 0 &&
          lineIndex < _localDraftLines.length &&
          !usedDraftIndexes.contains(lineIndex)) {
        final atIndex = _localDraftLines[lineIndex];
        if (catalog == null || atIndex.productId == catalog.id) {
          tracked = atIndex;
          usedDraftIndexes.add(lineIndex);
        }
      }

      final productId = catalog?.id ?? tracked?.productId ?? 0;
      if (productId <= 0) {
        logOrderFlow(
          'SEND abort — cannot resolve productId for "${line.name}"',
        );
        return const [];
      }

      final qty = int.tryParse(line.quantity) ?? 1;
      final lineTotal = _parseFormattedLineTotal(line.price);
      final resolvedUnit = line.isOffered
          ? 0.0
          : (qty > 0
              ? lineTotal / qty
              : (tracked?.unitPrice ?? catalog?.unitPrice ?? 0));
      final enteredPrice = tracked?.enteredPrice ??
          (catalog?.requiresCashierPrice == true &&
                  !line.isOffered &&
                  resolvedUnit > 0
              ? resolvedUnit
              : null);

      rebuilt.add(
        LocalDraftLine(
          productId: productId,
          unitPrice: resolvedUnit,
          enteredPrice: enteredPrice,
          qty: qty,
          // Seat tabs: courses are tracked per seat on the draft itself.
          courseNumber: (hasMultipleSeats && tracked != null)
              ? tracked.courseNumber
              : (course > 0 ? course : 1),
          seatNumber: line.seatNumber,
          menuSelections: tracked?.menuSelections ?? const [],
          comment: line.message?.trim().isNotEmpty == true
              ? line.message!.trim()
              : (tracked?.comment ?? ''),
          isOffered: line.isOffered || (tracked?.isOffered ?? false),
          isStillMenuMissing: tracked?.isStillMenuMissing ?? false,
        ),
      );
    }
    return rebuilt;
  }
}
