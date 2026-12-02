import '../../core/constants/order_create_constants.dart';
import '../../core/network/api_exception.dart';
import '../../services/connectivity_service.dart';
import '../../utils/api_log.dart';
import '../datasources/catalog_local_datasource.dart';
import '../datasources/catalog_remote_datasource.dart';
import '../models/catalog/catalog_product_model.dart';
import '../models/catalog/category_tree_node.dart';
import '../models/catalog/leaf_category_model.dart';

class CatalogRepository {
  CatalogRepository({
    required CatalogRemoteDataSource remote,
    required CatalogLocalDataSource local,
    required ConnectivityService connectivity,
  })  : _remote = remote,
        _local = local,
        _connectivity = connectivity;

  final CatalogRemoteDataSource _remote;
  final CatalogLocalDataSource _local;
  final ConnectivityService _connectivity;

  CatalogProductModel? _cachedSeedProduct;

  /// Drops the previous server's seed product (Hive catalog is wiped separately).
  void resetForServerSwitch() {
    _cachedSeedProduct = null;
  }

  Future<List<LeafCategoryModel>> getLeafCategories({
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh) {
      final cached = _local.readLeafCategories();
      if (cached != null && cached.isNotEmpty) {
        _refreshLeafCategoriesInBackground();
        return cached;
      }
    }

    if (!await _connectivity.isOnline) {
      final cached = _local.readLeafCategories();
      if (cached != null && cached.isNotEmpty) return cached;
      throw ApiException(
        message: 'Catégories indisponibles hors ligne.',
      );
    }

    final categories = await _remote.fetchLeafCategories();
    await _local.saveLeafCategories(categories);
    return categories;
  }

  Future<List<CategoryTreeNode>> getCategoryTree({
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh) {
      final cachedLeaves = _local.readLeafCategories();
      if (cachedLeaves != null && cachedLeaves.isNotEmpty) {
        final cachedTree = CategoryTreeNode.fromLeafCategories(cachedLeaves);
        if (cachedTree.isNotEmpty) {
          _refreshCategoryTreeInBackground();
          return cachedTree;
        }
      }
    }

    if (!await _connectivity.isOnline) {
      final cachedLeaves = _local.readLeafCategories();
      if (cachedLeaves != null && cachedLeaves.isNotEmpty) {
        return CategoryTreeNode.fromLeafCategories(cachedLeaves);
      }
      throw ApiException(
        message: 'Catégories indisponibles hors ligne.',
      );
    }

    try {
      return await _remote.fetchCategoryTree();
    } on ApiException {
      final leaves = await getLeafCategories(forceRefresh: forceRefresh);
      return CategoryTreeNode.fromLeafCategories(leaves);
    }
  }

  Future<void> _refreshCategoryTreeInBackground() async {
    try {
      if (!await _connectivity.isOnline) return;
      await _remote.fetchCategoryTree();
    } catch (_) {}
  }

  Future<void> _refreshLeafCategoriesInBackground() async {
    try {
      if (!await _connectivity.isOnline) return;
      final categories = await _remote.fetchLeafCategories();
      await _local.saveLeafCategories(categories);
    } catch (_) {}
  }

  /// Product names from the local catalog cache only (no network, no refresh).
  Map<int, String> cachedProductNamesById() {
    final products = _local.readProducts();
    if (products == null) return const {};
    return <int, String>{
      for (final product in products)
        if (product.id > 0 && product.name.trim().isNotEmpty)
          product.id: product.name.trim(),
    };
  }

  Future<List<CatalogProductModel>> getProducts({
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh) {
      final cached = _local.readProducts();
      if (cached != null && cached.isNotEmpty) {
        _refreshProductsInBackground();
        return cached;
      }
    }

    if (!await _connectivity.isOnline) {
      final cached = _local.readProducts();
      if (cached != null && cached.isNotEmpty) return cached;
      throw ApiException(
        message: 'Produits indisponibles hors ligne.',
      );
    }

    final products = await _remote.fetchAllProducts();
    final merged = _mergeWithCachedProducts(products);
    await _local.saveProducts(merged);
    return merged;
  }

  /// Result of the last cache-first background refresh (null if it failed or
  /// was offline). Lets screens swap in menus/`is_composed` changed on the
  /// backend without waiting for the next app start.
  Future<List<CatalogProductModel>?>? lastProductsRefresh;

  void _refreshProductsInBackground() {
    lastProductsRefresh = _refreshProducts();
  }

  Future<List<CatalogProductModel>?> _refreshProducts() async {
    try {
      if (!await _connectivity.isOnline) return null;
      final products = await _remote.fetchAllProducts();
      await _saveProductsMergedWithCache(products);
      return _local.readProducts();
    } catch (_) {
      return null;
    }
  }

  /// List rows may omit `price_type`; keep detail fields from prior cache.
  Future<void> _saveProductsMergedWithCache(
    List<CatalogProductModel> fresh,
  ) async {
    final previous = _local.readProducts() ?? <CatalogProductModel>[];
    final previousById = {for (final p in previous) p.id: p};
    final merged = [
      for (final product in fresh)
        product.mergePreservingDetailFields(previousById[product.id]),
    ];
    await _local.saveProducts(merged);
  }

  List<CatalogProductModel> _mergeWithCachedProducts(
    List<CatalogProductModel> fresh,
  ) {
    final previous = _local.readProducts() ?? <CatalogProductModel>[];
    final previousById = {for (final p in previous) p.id: p};
    return [
      for (final product in fresh)
        product.mergePreservingDetailFields(previousById[product.id]),
    ];
  }

  Future<CatalogProductModel> getProductDetail(
    int productId, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh) {
      final cached = _local.readProducts();
      final match = cached?.where((p) => p.id == productId).firstOrNull;
      if (match != null && match.menuCategories.isNotEmpty) {
        _refreshProductDetailInBackground(productId);
        return match;
      }
    }

    if (!await _connectivity.isOnline) {
      final cached = _local.readProducts();
      final match = cached?.where((p) => p.id == productId).firstOrNull;
      if (match != null) return match;
      throw ApiException(
        message: 'Produit indisponible hors ligne.',
      );
    }

    final product = await _remote.fetchProductDetail(productId);
    await _mergeProductIntoCache(product);
    return product;
  }

  /// Resolves a composed product with nested `menu_categories`.
  ///
  /// Prefers [GET /api/products/list] (POS source of truth for min/max).
  /// Falls back to [GET /api/products/:id] only if the list entry has no
  /// categories. Never uses `/api/menu-categories` (admin dashboard only).
  Future<CatalogProductModel> resolveProductWithMenuCategories(
    int productId, {
    bool forceRefreshList = false,
  }) async {
    final products = await getProducts(forceRefresh: forceRefreshList);
    final fromList = products.where((p) => p.id == productId).firstOrNull;
    if (fromList != null && fromList.menuCategories.isNotEmpty) {
      return fromList;
    }

    return getProductDetail(productId, forceRefresh: true);
  }

  Future<void> _refreshProductDetailInBackground(int productId) async {
    try {
      if (!await _connectivity.isOnline) return;
      final product = await _remote.fetchProductDetail(productId);
      await _mergeProductIntoCache(product);
    } catch (_) {}
  }

  Future<void> _mergeProductIntoCache(CatalogProductModel product) async {
    final cached = _local.readProducts() ?? <CatalogProductModel>[];
    final previous = cached.where((item) => item.id == product.id).firstOrNull;
    final merged = product.mergePreservingDetailFields(previous);
    final updated = [
      merged,
      ...cached.where((item) => item.id != product.id),
    ];
    await _local.saveProducts(updated);
  }

  List<CatalogProductModel> productsForCategory(
    List<CatalogProductModel> products,
    int categoryId,
  ) {
    // Filter first (keeps API relative order), then position — ties stay as API.
    final forCategory = [
      for (final product in products)
        if (product.categoryId == categoryId) product,
    ];
    return CatalogProductModel.sortedByPosition(forCategory);
  }

  /// POS placeholder for POST /api/orders on empty table open.
  /// UI always shows GET detail as returned by the API.
  Future<CatalogProductModel?> resolveSeedProductForEmptyOrder() async {
    if (_cachedSeedProduct != null) return _cachedSeedProduct;
    try {
      const preferredId = OrderCreateConstants.emptyOrderSeedProductId;

      try {
        final preferred = await getProductDetail(preferredId);
        if (preferred.isActive && preferred.id == preferredId) {
          logOrderFlow(
            'resolveSeedProductForEmptyOrder using preferred id=$preferredId '
            '"${preferred.name}" composed=${preferred.isComposed}',
          );
          _cachedSeedProduct = preferred;
          return preferred;
        }
      } catch (_) {}

      final products = await getProducts();
      final fromList =
          products.where((p) => p.id == preferredId && p.isActive).firstOrNull;
      if (fromList != null) {
        if (fromList.isComposed && fromList.menuCategories.isEmpty) {
          try {
            final detailed =
                await getProductDetail(preferredId, forceRefresh: true);
            logOrderFlow(
              'resolveSeedProductForEmptyOrder using preferred id=$preferredId '
              '(detail fetch) "${detailed.name}"',
            );
            _cachedSeedProduct = detailed;
            return detailed;
          } catch (_) {}
        }
        logOrderFlow(
          'resolveSeedProductForEmptyOrder using preferred id=$preferredId '
          'from list "${fromList.name}"',
        );
        _cachedSeedProduct = fromList;
        return fromList;
      }

      CatalogProductModel? best;
      for (final product in products) {
        if (!product.isActive || product.isComposed) continue;
        if (product.id <= 0) continue;
        if (best == null || product.unitPrice < best.unitPrice) {
          best = product;
        }
      }
      if (best != null) {
        logOrderFlow(
          'resolveSeedProductForEmptyOrder fallback id=${best.id} '
          '"${best.name}" (preferred $preferredId unavailable)',
        );
      }
      _cachedSeedProduct = best;
      return best;
    } catch (_) {}
    return null;
  }
}
