// Main screen: three swipeable tabs; on wide screens the details open on the right.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api.dart';
import '../desktop.dart';
import '../models.dart';
import '../state.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/package_row.dart';
import 'add.dart';
import 'admin.dart';
import 'detail.dart';
import 'settings.dart';

const wideBreakpoint = 900.0;

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.initialTab = 0});
  final int initialTab;
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with SingleTickerProviderStateMixin {
  int? _selected; // selected package (wide layout)
  bool _refreshing = false;
  bool _retrying = false;
  late final TabController _tabs;
  final List<GlobalKey<_PackageListState>> _listKeys = [
    GlobalKey<_PackageListState>(),
    GlobalKey<_PackageListState>(),
    GlobalKey<_PackageListState>(),
  ];
  int _recvActive = 0;
  int _recvOut = 0;
  int _sendActive = 0;
  int _sendOut = 0;

  bool get _shortcutsSupported =>
      kIsWeb ||
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this, initialIndex: widget.initialTab);
    if (_shortcutsSupported) {
      HardwareKeyboard.instance.addHandler(_onKeyEvent);
    }
  }

  @override
  void dispose() {
    if (_shortcutsSupported) {
      HardwareKeyboard.instance.removeHandler(_onKeyEvent);
    }
    _tabs.dispose();
    super.dispose();
  }

  bool _isEditingText() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    if (ctx.widget is EditableText) return true;
    return ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool _onKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return false;
    final key = event.logicalKey;
    final ctrlOrMeta = HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;
    final alt = HardwareKeyboard.instance.isAltPressed;

    // Ctrl+K / Cmd+K always focuses search on the active tab.
    if (ctrlOrMeta && !alt && key == LogicalKeyboardKey.keyK) {
      _listKeys[_tabs.index].currentState?.focusSearch();
      return true;
    }
    // Esc clears active selection / filters / search focus.
    if (key == LogicalKeyboardKey.escape) {
      final handled = _listKeys[_tabs.index].currentState?.handleEscape() ?? false;
      if (handled) return true;
      if (_selected != null) {
        setState(() => _selected = null);
        return true;
      }
      return false;
    }
    if (ctrlOrMeta || alt || _isEditingText()) return false;
    if (key == LogicalKeyboardKey.slash) {
      _listKeys[_tabs.index].currentState?.focusSearch();
      return true;
    }
    if (key == LogicalKeyboardKey.keyN) {
      _add();
      return true;
    }
    if (key == LogicalKeyboardKey.keyR) {
      if (!_refreshing) _refreshAll();
      return true;
    }
    return false;
  }

  void _onDeletedIds(Set<int> ids) {
    if (_selected != null && ids.contains(_selected)) {
      setState(() => _selected = null);
    }
  }

  void _updateTrayCounts({bool isReceiving = true, required int active, required int outForDelivery}) {
    if (isReceiving) {
      _recvActive = active;
      _recvOut = outForDelivery;
    } else {
      _sendActive = active;
      _sendOut = outForDelivery;
    }
    updateDesktopTraySummary(
      activeCount: _recvActive + _sendActive,
      outForDeliveryCount: _recvOut + _sendOut,
    );
  }

  Future<void> _add() async {
    final created = await Navigator.push<Pkg>(context, MaterialPageRoute(builder: (_) => const AddScreen()));
    if (created != null && mounted && MediaQuery.sizeOf(context).width >= wideBreakpoint) {
      setState(() => _selected = created.id);
    }
  }

  Future<void> _refreshAll() async {
    setState(() => _refreshing = true);
    try {
      final r = await app.api.refreshAll();
      app.markOnline();
      final n = (r['refreshed'] ?? 0) as int;
      final recent = (r['skipped_recent'] ?? 0) as int;
      final wait = (r['retry_after_seconds'] ?? 0) as int;
      if (mounted) {
        if (n == 0 && recent > 0) {
          toast(context, wait > 0 ? 'Checked just now — try again in ${wait}s' : 'Everything was checked less than a minute ago');
        } else {
          toast(context, 'Checked $n package(s) with 17TRACK');
        }
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      app.packagesChanged();
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _retryOffline() async {
    setState(() => _retrying = true);
    final ok = await app.retryConnection();
    if (mounted) {
      setState(() => _retrying = false);
      if (ok) toast(context, 'Back online');
    }
  }

  void _open(Pkg p) {
    if (MediaQuery.sizeOf(context).width >= wideBreakpoint) {
      setState(() => _selected = p.id);
    } else {
      Navigator.push(context, MaterialPageRoute(builder: (_) => DetailScreen(packageId: p.id)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= wideBreakpoint;
    final lists = TabBarView(controller: _tabs, children: [
      PackageList(
        key: _listKeys[0],
        view: 'active',
        direction: 'receiving',
        selected: wide ? _selected : null,
        onOpen: _open,
        onDeletedIds: _onDeletedIds,
        onActiveCounts: (a, o) => _updateTrayCounts(isReceiving: true, active: a, outForDelivery: o),
      ),
      PackageList(
        key: _listKeys[1],
        view: 'active',
        direction: 'sending',
        selected: wide ? _selected : null,
        onOpen: _open,
        onDeletedIds: _onDeletedIds,
        onActiveCounts: (a, o) => _updateTrayCounts(isReceiving: false, active: a, outForDelivery: o),
      ),
      PackageList(
        key: _listKeys[2],
        view: 'history',
        selected: wide ? _selected : null,
        onOpen: _open,
        onDeletedIds: _onDeletedIds,
      ),
    ]);
    final content = Column(children: [
      ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          if (!app.offline) return const SizedBox.shrink();
          return Material(
            color: Theme.of(context).colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(children: [
                Icon(Icons.cloud_off, size: 18, color: Theme.of(context).colorScheme.onErrorContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Offline — showing cached packages',
                    style: TextStyle(fontSize: 13, color: Theme.of(context).colorScheme.onErrorContainer),
                  ),
                ),
                TextButton(
                  onPressed: _retrying ? null : _retryOffline,
                  child: _retrying
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('Retry'),
                ),
              ]),
            ),
          );
        },
      ),
      Expanded(
        child: wide
            ? Row(children: [
                SizedBox(width: 440, child: lists),
                VerticalDivider(width: 3, thickness: 3, color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.7)),
                Expanded(
                  child: _selected == null
                      ? const _NoSelection()
                      : DetailView(
                          key: ValueKey(_selected),
                          packageId: _selected!,
                          embedded: true,
                          onDeleted: () => setState(() => _selected = null)),
                ),
              ])
            : lists,
      ),
    ]);

    return Scaffold(
        appBar: AppBar(
          titleSpacing: 12,
          title: const Row(children: [
            AppLogo(size: 40),
            SizedBox(width: 10),
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Package Buddy', style: TextStyle(fontSize: 21, height: 1.1)),
                  Text('Redux',
                      style: TextStyle(fontSize: 14, height: 1.1, fontStyle: FontStyle.italic, fontWeight: FontWeight.w500, color: tanLight)),
                ]),
              ),
            ),
          ]),
          actions: [
            IconButton(tooltip: 'Add package', icon: const Icon(Icons.add, size: 30), onPressed: _add),
            IconButton(
              tooltip: 'Check all with 17TRACK now',
              icon: _refreshing
                  ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white))
                  : const Icon(Icons.sync),
              onPressed: _refreshing ? null : _refreshAll,
            ),
            if (app.user?.isAdmin ?? false)
              IconButton(
                  tooltip: 'Admin: users and quota',
                  icon: const Icon(Icons.admin_panel_settings_outlined),
                  onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AdminScreen()))),
            IconButton(
                tooltip: 'Settings',
                icon: const Icon(Icons.settings_outlined),
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen()))),
          ],
          bottom: TabBar(controller: _tabs, tabs: const [
            Tab(text: 'Receiving'),
            Tab(text: 'Sending'),
            Tab(text: 'History'),
          ]),
        ),
        body: content,
        floatingActionButton: wide
            ? null
            : FloatingActionButton(tooltip: 'Add package', onPressed: _add, child: const Icon(Icons.add)),
      );
  }
}

class _NoSelection extends StatelessWidget {
  const _NoSelection();
  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6);
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.inventory_2_outlined, size: 72, color: muted),
        const SizedBox(height: 12),
        Text('No package selected.', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w300, color: muted)),
        const SizedBox(height: 6),
        Text('Pick a package on the left.', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w300, color: muted)),
      ]),
    );
  }
}

/// Lets a mouse drag the list too, so pull-to-refresh works on desktop and the web.
class _DragAll extends MaterialScrollBehavior {
  const _DragAll();
  @override
  Set<PointerDeviceKind> get dragDevices =>
      {PointerDeviceKind.touch, PointerDeviceKind.mouse, PointerDeviceKind.trackpad, PointerDeviceKind.stylus};
}

const _stateFilters = <(String?, String)>[
  (null, 'All statuses'),
  ('in_transit', 'In transit'),
  ('out_for_delivery', 'Out for delivery'),
  ('delivered', 'Delivered'),
  ('exception', 'Alert / exception'),
  ('info_received', 'Info received'),
  ('pending', 'Pending'),
  ('not_found', 'Not found'),
  ('carrier_unsupported', 'Carrier unsupported'),
];

const _sortOptions = <(String, String)>[
  ('newest', 'Newest'),
  ('oldest', 'Oldest'),
  ('status', 'Status'),
  ('description', 'Description'),
  ('carrier', 'Carrier'),
];

class PackageList extends StatefulWidget {
  const PackageList({
    super.key,
    required this.view,
    this.direction,
    required this.onOpen,
    this.selected,
    this.onDeletedIds,
    this.onActiveCounts,
  });
  final String view;
  final String? direction;
  final void Function(Pkg) onOpen;
  final int? selected;
  final void Function(Set<int> deletedIds)? onDeletedIds;
  final void Function(int activeCount, int outForDeliveryCount)? onActiveCounts;
  @override
  State<PackageList> createState() => _PackageListState();
}

class _PackageListState extends State<PackageList> with AutomaticKeepAliveClientMixin {
  List<Pkg>? _items;
  Object? _error;
  Timer? _timer;
  Timer? _searchDebounce;

  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  String _query = '';
  String? _stateFilter;
  String _sort = 'newest';
  bool _showFilters = false;

  // Bulk selection mode
  final Set<int> _checked = {};
  bool _bulkBusy = false;

  String get _cacheKey => '${widget.view}_${widget.direction ?? 'all'}';
  bool get _hasActiveFilter => _query.isNotEmpty || _stateFilter != null || _sort != 'newest';
  bool get _multiSelect => _checked.isNotEmpty;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _items = app.readCachedPackages(_cacheKey);
    _load(silent: true);
    app.revision.addListener(_onRevision);
    // The server polls 17TRACK; re-read its cached results every 5 minutes (no quota involved).
    _timer = Timer.periodic(const Duration(minutes: 5), (_) => _load(silent: true));
  }

  void _onRevision() => _load(silent: true);

  @override
  void dispose() {
    app.revision.removeListener(_onRevision);
    _timer?.cancel();
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    try {
      final items = await app.api.packages(
        view: widget.view,
        direction: widget.direction,
        q: _query.isEmpty ? null : _query,
        state: _stateFilter,
        sort: _sort,
      );
      if (!mounted) return;
      app.markOnline();
      if (!_hasActiveFilter) {
        app.cachePackages(_cacheKey, items);
        if (widget.view == 'active') {
          final outCount = items.where((p) => p.state == 'out_for_delivery').length;
          widget.onActiveCounts?.call(items.length, outCount);
        }
      }
      setState(() {
        _items = items;
        _error = null;
        _checked.removeWhere((id) => !items.any((p) => p.id == id));
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.unauthorized) {
        app.sessionExpired();
        return;
      }
      app.markOffline(e.message);
      setState(() => _error = e);
      if (!silent) showError(context, e);
    } catch (e) {
      if (!mounted) return;
      app.markOffline('Could not reach server');
      setState(() => _error = e);
      if (!silent && _items == null) showError(context, e);
    }
  }

  void focusSearch() {
    if (!_showFilters) setState(() => _showFilters = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _clearFilters({bool hideBar = false}) {
    _searchDebounce?.cancel();
    _searchCtrl.clear();
    setState(() {
      _query = '';
      _stateFilter = null;
      _sort = 'newest';
      if (hideBar) _showFilters = false;
    });
    _load();
  }

  bool handleEscape() {
    if (_multiSelect) {
      setState(() => _checked.clear());
      return true;
    }
    if (_hasActiveFilter || _showFilters) {
      _searchFocus.unfocus();
      _clearFilters(hideBar: true);
      return true;
    }
    return false;
  }

  Future<void> _pull() async {
    try {
      if (widget.view == 'active') {
        final r = await app.api.refreshAll();
        final n = (r['refreshed'] ?? 0) as int;
        final recent = (r['skipped_recent'] ?? 0) as int;
        final wait = (r['retry_after_seconds'] ?? 0) as int;
        if (mounted && n == 0 && recent > 0) {
          toast(context, wait > 0 ? 'Checked just now — try again in ${wait}s' : 'Everything was checked less than a minute ago');
        }
      }
    } catch (e) {
      if (mounted && !app.offline) showError(context, e);
    }
    await _load();
  }

  void _toggleSelect(int id) {
    setState(() {
      if (_checked.contains(id)) {
        _checked.remove(id);
      } else {
        _checked.add(id);
      }
    });
  }

  Future<void> _bulkArchive(bool archive) async {
    final ids = _checked.toList();
    if (ids.isEmpty) return;
    setState(() => _bulkBusy = true);
    var ok = 0;
    try {
      for (final id in ids) {
        await app.api.updatePackage(id, {'archived': archive});
        ok++;
      }
      if (mounted) {
        _checked.clear();
        toast(context, archive ? 'Moved $ok package(s) to History' : 'Restored $ok package(s)');
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (ok > 0) app.packagesChanged();
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Future<void> _bulkDelete() async {
    final ids = _checked.toList();
    if (ids.isEmpty) return;
    final yes = await confirm(
      context,
      'Delete ${ids.length} package(s)?',
      'Remove the selected packages from your list? This cannot be undone.',
      ok: 'Delete',
      danger: true,
    );
    if (!yes || !mounted) return;
    setState(() => _bulkBusy = true);
    final deleted = <int>{};
    try {
      for (final id in ids) {
        await app.api.deletePackage(id);
        deleted.add(id);
      }
      if (mounted) {
        _checked.clear();
        toast(context, 'Deleted ${deleted.length} package(s)');
      }
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (deleted.isNotEmpty) {
        widget.onDeletedIds?.call(deleted);
        app.packagesChanged();
      }
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Future<void> _archiveAllDelivered() async {
    final delivered = (_items ?? []).where((p) => p.delivered && !p.archived).toList();
    if (delivered.isEmpty) return;
    final yes = await confirm(
      context,
      'Archive all delivered?',
      'Move ${delivered.length} delivered package(s) to History?',
      ok: 'Archive all',
    );
    if (!yes || !mounted) return;
    setState(() => _bulkBusy = true);
    var ok = 0;
    try {
      for (final p in delivered) {
        await app.api.updatePackage(p.id, {'archived': true});
        ok++;
      }
      if (mounted) toast(context, 'Moved $ok delivered package(s) to History');
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (ok > 0) app.packagesChanged();
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Widget _buildToolbar(ThemeData theme, List<Pkg> items) {
    if (_multiSelect) {
      final isHistory = widget.view == 'history';
      return Container(
        color: theme.colorScheme.primaryContainer.withValues(alpha: 0.35),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(children: [
          IconButton(
            tooltip: 'Cancel selection',
            icon: const Icon(Icons.close, size: 20),
            onPressed: _bulkBusy ? null : () => setState(() => _checked.clear()),
          ),
          Text('${_checked.length} selected', style: const TextStyle(fontWeight: FontWeight.w500)),
          const Spacer(),
          TextButton.icon(
            onPressed: _bulkBusy ? null : () => _bulkArchive(!isHistory),
            icon: Icon(isHistory ? Icons.unarchive_outlined : Icons.archive_outlined, size: 18),
            label: Text(isHistory ? 'Restore' : 'Archive'),
          ),
          TextButton.icon(
            onPressed: _bulkBusy ? null : _bulkDelete,
            icon: Icon(Icons.delete_outline, size: 18, color: theme.colorScheme.error),
            label: Text('Delete', style: TextStyle(color: theme.colorScheme.error)),
          ),
        ]),
      );
    }

    final deliveredCount = widget.view == 'active' ? items.where((p) => p.delivered).length : 0;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
        color: theme.colorScheme.surfaceContainerLow,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(children: [
          IconButton(
            tooltip: _showFilters ? 'Hide search & filters' : 'Search, filter & sort',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              _hasActiveFilter ? Icons.filter_alt : Icons.search,
              size: 20,
              color: _hasActiveFilter ? theme.colorScheme.primary : null,
            ),
            onPressed: () => setState(() => _showFilters = !_showFilters),
          ),
          if (_hasActiveFilter)
            TextButton.icon(
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: () => _clearFilters(),
              icon: const Icon(Icons.filter_alt_off, size: 16),
              label: const Text('Clear filters', style: TextStyle(fontSize: 12.5)),
            ),
          if (deliveredCount > 0)
            TextButton.icon(
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              onPressed: _bulkBusy ? null : _archiveAllDelivered,
              icon: const Icon(Icons.done_all, size: 16),
              label: Text('Archive delivered ($deliveredCount)', style: const TextStyle(fontSize: 12.5)),
            ),
          const Spacer(),
          if (items.isNotEmpty)
            Text('${items.length} PACKAGE${items.length == 1 ? '' : 'S'}',
                style: const TextStyle(fontWeight: FontWeight.w300, fontSize: 14, letterSpacing: 0.5)),
          const SizedBox(width: 4),
        ]),
      ),
      if (_showFilters)
        Container(
          color: theme.colorScheme.surfaceContainerLow,
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
          child: Column(children: [
            TextField(
              controller: _searchCtrl,
              focusNode: _searchFocus,
              decoration: InputDecoration(
                isDense: true,
                hintText: 'Search number or description',
                prefixIcon: const Icon(Icons.search, size: 18),
                suffixIcon: _query.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear, size: 18),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _query = '');
                          _load();
                        },
                      )
                    : null,
              ),
              onChanged: (v) {
                _searchDebounce?.cancel();
                _searchDebounce = Timer(const Duration(milliseconds: 250), () {
                  setState(() => _query = v.trim());
                  _load();
                });
              },
            ),
            const SizedBox(height: 6),
            Row(children: [
              Expanded(
                child: DropdownButtonFormField<String?>(
                  initialValue: _stateFilter,
                  isDense: true,
                  decoration: const InputDecoration(isDense: true, labelText: 'Status', contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
                  items: [
                    for (final (val, label) in _stateFilters) DropdownMenuItem(value: val, child: Text(label, style: const TextStyle(fontSize: 13))),
                  ],
                  onChanged: (v) {
                    setState(() => _stateFilter = v);
                    _load();
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: DropdownButtonFormField<String>(
                  initialValue: _sort,
                  isDense: true,
                  decoration: const InputDecoration(isDense: true, labelText: 'Sort', contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
                  items: [
                    for (final (val, label) in _sortOptions) DropdownMenuItem(value: val, child: Text(label, style: const TextStyle(fontSize: 13))),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      setState(() => _sort = v);
                      _load();
                    }
                  },
                ),
              ),
            ]),
          ]),
        ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final items = _items;
    final theme = Theme.of(context);
    Widget child;
    if (items == null && _error == null) {
      child = const Center(child: CircularProgressIndicator());
    } else if (items == null) {
      child = ListView(children: [
        const SizedBox(height: 80),
        Center(child: Text('Could not load packages.\n$_error', textAlign: TextAlign.center)),
        Center(child: TextButton(onPressed: _load, child: const Text('Try again'))),
      ]);
    } else {
      child = ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 88),
        itemCount: items.isEmpty ? 2 : items.length + 1,
        separatorBuilder: (_, i) => SizedBox(height: i == 0 ? 0 : 6),
        itemBuilder: (_, i) {
          if (i == 0) return _buildToolbar(theme, items);
          if (items.isEmpty) {
            return Padding(
              padding: const EdgeInsets.all(32),
              child: Text(
                _hasActiveFilter ? 'No packages match your search or filter.' : _emptyText(),
                textAlign: TextAlign.center,
                style: const TextStyle(fontWeight: FontWeight.w300),
              ),
            );
          }
          final p = items[i - 1];
          return PackageRow(
            pkg: p,
            selected: p.id == widget.selected,
            multiSelectMode: _multiSelect,
            multiSelected: _checked.contains(p.id),
            onTap: () => _multiSelect ? _toggleSelect(p.id) : widget.onOpen(p),
            onLongPress: () => _toggleSelect(p.id),
          );
        },
      );
    }
    return ScrollConfiguration(
      behavior: const _DragAll(),
      child: RefreshIndicator(onRefresh: _pull, color: theme.colorScheme.primary, child: child),
    );
  }

  String _emptyText() => switch ((widget.view, widget.direction)) {
        ('history', _) => 'No packages in History yet. Delivered packages move here automatically.',
        (_, 'sending') => 'Nothing being sent. Add a package and choose "Sending".',
        _ => 'No packages yet. Tap + to add a tracking number.',
      };
}
