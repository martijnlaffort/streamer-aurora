import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/providers.dart'
    show activeAccountProvider, activeHasLiveProvider, activeHasSeriesProvider;
import '../../features/player/presentation/cast_controls.dart';
import '../platform/television.dart';
import '../theme/app_colors.dart';
import '../widgets/no_playlist_view.dart';

/// Navigation chrome around the tab branches (PRD §8.2).
///
/// Two shells over the same branches: a bottom bar for handhelds, and a left
/// rail for televisions (PRD Phase 3). A bottom bar is the wrong shape for a
/// remote — reaching it means walking focus down past every rail on the page,
/// and it wastes the vertical space a 16:9 screen is short of. Every screen
/// inside is shared; only the chrome differs.
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key, required this.shell});

  final StatefulNavigationShell shell;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  StatefulNavigationShell get shell => widget.shell;

  /// Separate scopes for the rail and the page, so focus can be moved between
  /// them explicitly.
  ///
  /// This is the part that made the rail unreachable on a real Streamer.
  /// go_router puts each branch inside its own Navigator, and a Navigator
  /// carries a FocusScope; Flutter's directional traversal does not cross a
  /// scope boundary. So pressing LEFT from the page could never find the rail
  /// no matter how focusable the rail was — the traversal never looked outside
  /// the branch. Left and Right are therefore handled here and hand focus over
  /// deliberately rather than hoping traversal finds its way.
  final _contentFocus = FocusScopeNode(debugLabel: 'tv-content');

  /// One node per rail item. Focus is handed to a *specific* item rather than
  /// to a scope: requesting focus on a FocusScopeNode focuses the scope itself
  /// and leaves every widget inside it unfocused, which looks exactly like the
  /// key press having done nothing.
  late final List<FocusNode> _railItemFocus = [
    for (final d in _destinations)
      FocusNode(debugLabel: 'rail-${d.label}'),
  ];

  bool get _railHasFocus => _railItemFocus.any((n) => n.hasFocus);

  /// Collapsed the rail shows icons only and the page keeps the screen; focused
  /// it widens over the page to reveal labels. This is the shape Netflix and
  /// HBO both use, and it is a deliberate trade: a permanently open rail either
  /// eats a fifth of a 16:9 screen or stays too narrow to read from a sofa —
  /// which is exactly what the first version did.
  static const _collapsedWidth = 96.0;
  static const _expandedWidth = 300.0;

  @override
  void initState() {
    super.initState();
    // The rail expands on focus, and focus changes do not rebuild by
    // themselves.
    for (final node in _railItemFocus) {
      node.addListener(() {
        if (mounted) setState(() {});
      });
    }
    // Put the cursor somewhere real as soon as there is something to put it
    // on, so the app opens with a highlighted card instead of waiting for a
    // press to reveal where focus is.
    //
    // This used to try once, two frames in — and bail out, because the "is
    // this a TV" answer is asynchronous and had not arrived yet; even when it
    // had, Home's rails were still loading. So the app opened with nothing
    // highlighted and the first press was spent finding the cursor.
    Future(() async {
      final tv = await ref.read(isTelevisionProvider.future);
      if (tv) await _enterContentWhenReady(const Duration(seconds: 6));
    });
  }

  /// Focuses the page's first card once it exists, waiting up to [timeout] for
  /// it to load; falls back to the rail. Gives up at once if the viewer has
  /// already put the cursor somewhere themselves.
  Future<void> _enterContentWhenReady(Duration timeout) async {
    final deadline = DateTime.now().add(timeout);
    while (mounted) {
      final primary = FocusManager.instance.primaryFocus;
      final settled = primary != null &&
          primary != _shellFocus &&
          primary is! FocusScopeNode &&
          !_railHasFocus;
      if (settled) return;
      if (_firstContentLeaf() != null) {
        _enterContent();
        return;
      }
      if (DateTime.now().isAfter(deadline)) {
        if (!_railHasFocus) _enterRail();
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
  }

  /// The shell's own key node. It holds focus only in the limbo before
  /// anything real does.
  final _shellFocus =
      FocusNode(debugLabel: 'tv-shell', skipTraversal: true);

  /// When BACK was last pressed on Home's menu, for "press again to exit".
  DateTime? _exitArmedAt;

  @override
  void dispose() {
    _shellFocus.dispose();
    _contentFocus.dispose();
    for (final n in _railItemFocus) {
      n.dispose();
    }
    super.dispose();
  }

  /// Moves focus onto a real widget inside the page.
  ///
  /// [FocusScopeNode.requestFocus] stops at the scope: go_router wraps every
  /// branch in its own Navigator (its own scope), so requesting focus on the
  /// content scope left the actual poster cards unfocused — the page scrolled
  /// under the D-pad but nothing ever highlighted, and there was no way to tell
  /// what was selected. Focusing a concrete descendant crosses that boundary.
  ///
  /// A scope remembers where focus last sat, so re-entering the page returns
  /// you to the card you left rather than jumping back to the top.
  /// The first REAL widget on the page, or null when it has none (yet).
  ///
  /// Scopes are excluded on purpose: go_router wraps each branch in a
  /// Navigator (a FocusScopeNode), and that scope is always present, so its
  /// mere existence says nothing about whether the page has content.
  /// traversalDescendants recurses into it, so the leaves (poster cards, list
  /// rows) are found here when they exist.
  FocusNode? _firstContentLeaf() => _contentFocus.traversalDescendants
      .where((n) =>
          n is! FocusScopeNode && n.canRequestFocus && !n.skipTraversal)
      .firstOrNull;

  void _enterContent() {
    final scope = _contentFocus;
    // Computed BEFORE the restore check below — that check keys off the
    // branch scope, which is non-null even on an empty page, and letting it win
    // first is exactly what parked focus on a bare scope: invisible cursor,
    // dead UP/DOWN/OK, and only LEFT (which handles bare scopes) still working.
    final first = _firstContentLeaf();
    if (first == null) {
      // Nothing to focus — Home still loading, an empty tab, an error with no
      // button. The rail is the one thing always on screen, so the cursor goes
      // there rather than nowhere.
      _enterRail();
      return;
    }
    // A real control remembered from last time on this tab is restored;
    // otherwise the first one. "Remembered" is followed down through the
    // nested scopes to an actual widget: the branch's route scope is always
    // somebody's focusedChild, so trusting `scope.focusedChild != null` put
    // the cursor on that bare scope — at launch and on every first visit to a
    // tab — and nothing was highlighted until the first press.
    FocusNode? remembered = scope.focusedChild;
    while (remembered is FocusScopeNode) {
      remembered = remembered.focusedChild;
    }
    if (remembered != null &&
        remembered.canRequestFocus &&
        remembered.context != null) {
      remembered.requestFocus();
    } else {
      first.requestFocus();
    }
  }

  void _enterRail() => _railItemFocus[shell.currentIndex].requestFocus();

  /// The remote's BACK, as a key.
  static bool _isBack(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.goBack ||
      key == LogicalKeyboardKey.browserBack ||
      key == LogicalKeyboardKey.escape;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    // BACK at a tab's top level is handled here, as a key, before Android
    // turns it into "leave the app". The PopScope below alone was never asked:
    // with nothing on the tab to pop, the router reported "can't pop" and the
    // system closed the app — from anywhere, on the first press. A page pushed
    // INSIDE a tab (a category grid) still closes as usual; the up of the
    // press is swallowed too, so Android never sees half of it.
    if (_isBack(key) && !GoRouter.of(context).canPop()) {
      if (event is KeyDownEvent) _onTvBack();
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    // The shell node holds focus only in the brief limbo before anything real
    // does — on first launch, or just after a tab switch. Any directional
    // press from there should land on actual content rather than do nothing,
    // which was the whole reason the remote felt dead on the Home screen.
    final inLimbo = node.hasPrimaryFocus;

    if (key == LogicalKeyboardKey.arrowLeft) {
      if (_railHasFocus) return KeyEventResult.handled; // already leftmost
      if (inLimbo) {
        _enterRail();
        return KeyEventResult.handled;
      }
      // In content: move left through the row first, and only fall through to
      // the rail when there is nothing further left — so LEFT scrubs a poster
      // rail exactly as expected and reaches the nav only at the edge.
      //
      // The move MUST be asked of the focused card itself, not of
      // _contentFocus. go_router nests each branch in its own Navigator scope,
      // so _contentFocus's focused child is that whole nested scope — its rect
      // is the entire page, "is anything to my left?" always answered no, and
      // the rail opened on every single LEFT press. The primary focus is the
      // real card, sitting in the branch scope beside its neighbours, so a left
      // move finds the previous card and only fails at the true edge of the row.
      //
      // And it must not be asked of a bare scope. When the page has no
      // focusable widget (a spinner, an empty list) the scope itself holds
      // focus, and Flutter's directional traversal answers a move from a scope
      // with no focused child by re-focusing that same scope — and reporting
      // success. Trusting that answer is what made the rail unreachable while
      // Home was loading: LEFT "moved" every time and never fell through.
      final primary = FocusManager.instance.primaryFocus;
      final moved = primary != null &&
          primary is! FocusScopeNode &&
          primary.focusInDirection(TraversalDirection.left);
      if (!moved) _enterRail();
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowRight) {
      if (_railHasFocus || inLimbo) {
        _enterContent();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored; // content traversal moves between cards
    }

    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      if (inLimbo) {
        _enterContent();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored; // traversal within the rail or the page
    }

    return KeyEventResult.ignored;
  }

  static const _destinations = <({IconData icon, IconData selected, String label})>[
    (icon: Icons.home_outlined, selected: Icons.home, label: 'Home'),
    (icon: Icons.live_tv_outlined, selected: Icons.live_tv, label: 'Live'),
    (icon: Icons.movie_outlined, selected: Icons.movie, label: 'Movies'),
    (
      icon: Icons.video_library_outlined,
      selected: Icons.video_library,
      label: 'Series'
    ),
    (
      icon: Icons.apps_outlined,
      selected: Icons.apps,
      // "Services", not "Providers": in IPTV the provider is the company you
      // pay for the line. This tab is Netflix, Prime Video, Disney+…
      label: 'Services'
    ),
    (icon: Icons.search, selected: Icons.search, label: 'Search'),
    (icon: Icons.settings_outlined, selected: Icons.settings, label: 'Settings'),
  ];

  /// Which branches the PHONE's bottom bar carries.
  ///
  /// Search and Settings are deliberately absent: seven destinations is past
  /// what a bottom bar can hold legibly, and those two are tools rather than
  /// places — everything left in the bar is somewhere content lives. They move
  /// to the app bar (see [ShellActions]), which is also where a phone user's
  /// thumb expects a search icon.
  ///
  /// The television keeps all seven. A vertical rail has the room, and a
  /// top-right icon is a long walk with a D-pad.
  List<int> _phoneBarBranches({required bool live, required bool series}) => [
        0,
        if (live) _liveBranch,
        2,
        if (series) _seriesBranch,
        if (_showServices) _servicesBranch,
      ];

  /// The Live tab, which only exists while the active source has live
  /// streams (see [activeHasLiveProvider]). A library of films and files has
  /// nothing to put there.
  static const _liveBranch = 1;

  /// The Series tab, likewise only while the active source has series (see
  /// [activeHasSeriesProvider]).
  static const _seriesBranch = 3;

  /// The Services tab: shelves named after Netflix, Disney+ and the rest,
  /// built from playlist group names. Store review reads other companies'
  /// brands fronting third-party content as an IP and 5.2.3 problem, so store
  /// builds leave it out of the navigation and only sideloaded Android builds
  /// (`--dart-define=DAWN_SIDELOAD=true`) show it. Never on iOS, sideloaded or
  /// not. The branch itself stays in the router so every other branch keeps
  /// its index.
  static const _servicesBranch = 4;
  static const _sideload = bool.fromEnvironment('DAWN_SIDELOAD');
  static bool get _showServices => _sideload && !Platform.isIOS;

  /// Which branches the TV rail carries: all of them, Live, Series and
  /// Services permitting.
  List<int> _railBranches({required bool live, required bool series}) => [
        0,
        if (live) _liveBranch,
        2,
        if (series) _seriesBranch,
        if (_showServices) _servicesBranch,
        5, 6,
      ];

  /// Whether the Live tab is shown. Keeps the last answer while it reloads, so
  /// the bar does not flicker on every account refresh.
  bool _hasLive() => ref.watch(activeHasLiveProvider).value ?? false;

  /// Whether the Series tab is shown, on the same terms as [_hasLive].
  bool _hasSeries() => ref.watch(activeHasSeriesProvider).value ?? false;

  /// Leaves a tab that has just disappeared (Live or Series, after switching
  /// to a source without them) rather than stranding the viewer on it.
  void _leaveHiddenTab({required bool live, required bool series}) {
    bool hidden(int index) =>
        (index == _liveBranch && !live) || (index == _seriesBranch && !series);
    if (!hidden(shell.currentIndex)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && hidden(shell.currentIndex)) _go(0);
    });
  }

  void _go(int index) {
    shell.goBranch(
      index,
      // Re-selecting the current tab pops it back to its root.
      initialLocation: index == shell.currentIndex,
    );
    // Hand focus into the new branch once it has actually built.
    //
    // Without this the remote felt broken for one press after every tab switch:
    // the new branch's cards do not exist yet when goBranch returns, so there is
    // nothing to focus, focus stays on the shell's own node, and the next
    // direction press is spent getting into the content instead of moving
    // within it. A post-frame hand-off means the tab is live the moment it
    // appears.
    //
    // Waits for the page's first card rather than trying once after a frame: a
    // tab visited for the first time builds its content later than that, and
    // the one-shot attempt found nothing and left the cursor nowhere.
    if (!isTelevisionOf(ref)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _enterContentWhenReady(const Duration(milliseconds: 1500));
    });
  }

  /// BACK at the top level of a tab, on a TV. Netflix's order: the page hands
  /// the cursor to the menu, the menu goes Home, and only BACK on Home's menu
  /// leaves — after a second press, since one stray BACK used to close the app
  /// from anywhere.
  void _onTvBack() {
    if (!_railHasFocus) {
      _enterRail();
      return;
    }
    if (shell.currentIndex != 0) {
      _go(0);
      _railItemFocus[0].requestFocus();
      return;
    }
    final armed = _exitArmedAt;
    if (armed != null &&
        DateTime.now().difference(armed) < const Duration(seconds: 3)) {
      SystemNavigator.pop();
      return;
    }
    _exitArmedAt = DateTime.now();
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(
        content: Text('Press BACK again to exit'),
        duration: Duration(seconds: 3),
      ));
  }

  /// Settings' branch — where a playlist is added, so never covered.
  static const _settingsBranch = 6;

  /// The page area. Without a playlist, every tab but Home (which shows the
  /// same view itself) and Settings shows [NoPlaylistView] instead of its own
  /// dead end ("No channels in this playlist."), and the tab behind it is kept
  /// out of focus so the remote cannot land on its hidden chips.
  Widget _content() {
    final active = ref.watch(activeAccountProvider);
    final cover = active.hasValue &&
        active.value == null &&
        shell.currentIndex != 0 &&
        shell.currentIndex != _settingsBranch;
    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(excluding: cover, child: shell),
        if (cover) const NoPlaylistView(),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final live = _hasLive();
    final series = _hasSeries();
    _leaveHiddenTab(live: live, series: series);
    if (isTelevisionOf(ref)) return _tvShell(live: live, series: series);
    final phoneBarBranches = _phoneBarBranches(live: live, series: series);
    return Scaffold(
      body: _content(),
      // The cast mini bar rides directly above the navigation while something is
      // playing on a TV, so leaving the screen you cast from does not strand the
      // controls. It collapses to nothing when nothing is casting. Sitting inside
      // the bottom bar (rather than floated over the body) means it never has to
      // guess the nav's height and the page never reflows under it.
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CastMiniBar(),
          NavigationBar(
            backgroundColor: AppColors.surface,
            indicatorColor: AppColors.accent.withValues(alpha: 0.24),
            // Search and Settings are branches the bar does not carry, so while
            // one of them is showing there is no bar item to light up. Fall back
            // to the first rather than leave the bar in an impossible state — the
            // bar has to stay usable, since it is the only way back to content.
            selectedIndex: phoneBarBranches
                .indexOf(shell.currentIndex)
                .clamp(0, phoneBarBranches.length - 1),
            onDestinationSelected: (i) => _go(phoneBarBranches[i]),
            destinations: [
              for (final branch in phoneBarBranches)
                NavigationDestination(
                    icon: Icon(_destinations[branch].icon),
                    selectedIcon: Icon(_destinations[branch].selected),
                    label: _destinations[branch].label),
            ],
          ),
        ],
      ),
    );
  }

  Widget _tvShell({required bool live, required bool series}) {
    // Only consulted when no page inside can pop: a pushed detail screen
    // still closes with BACK as before.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _onTvBack();
      },
      child: _tvShellBody(live: live, series: series),
    );
  }

  Widget _tvShellBody({required bool live, required bool series}) {
    return Scaffold(
      body: Focus(
        focusNode: _shellFocus,
        onKeyEvent: _onKey,
        // Holds focus on first build so the very first D-pad press is handled
        // rather than lost to the root view (which left the remote apparently
        // dead until something happened to grab focus). skipTraversal keeps it
        // out of the traversal order once real widgets take over; autofocus
        // seeds it.
        autofocus: true,
        skipTraversal: true,
        // Overscan. Televisions crop the outer few percent of the signal, so
        // anything anchored to an edge — the rail's icons, the right-hand end of
        // every poster rail, the A-Z index — is physically off-screen on a real
        // set while looking correct in an emulator. Padding the whole stack
        // insets the rail and the content together, which is why it goes here
        // and not inside each screen.
        //
        // The player is a root-level route that covers this shell and carries
        // its own, larger inset (see _tvControls) — it is full-bleed video with
        // controls floated on top, a different problem.
        child: Padding(
          padding: tvOverscan,
          child: Stack(
            children: [
              // The page is inset by the COLLAPSED width only, so expanding the
              // rail never reflows it. Pushing the page sideways every time focus
              // touched the rail would make the whole screen twitch.
              Padding(
                padding: const EdgeInsets.only(left: _collapsedWidth),
                child: FocusScope(node: _contentFocus, child: _content()),
              ),
              // Pinned to the full height explicitly. Left to size itself in a
              // Stack it takes its content's height, which on a short landscape
              // screen overflows — and Flutter reports that every single frame,
              // which was enough to hang the app outright.
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                child: _TvRail(
                  destinations: _destinations,
                  branches: _railBranches(live: live, series: series),
                  selectedIndex: shell.currentIndex,
                  onSelected: _go,
                  itemFocus: _railItemFocus,
                  expanded: _railHasFocus,
                  collapsedWidth: _collapsedWidth,
                  expandedWidth: _expandedWidth,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The television navigation rail.
///
/// Hand-built rather than Material's [NavigationRail] because that widget's
/// destinations do not take D-pad focus: on a real Streamer the rail rendered
/// perfectly and was completely unreachable — pressing LEFT moved focus to the
/// root Android view (the whole screen outlined) instead of into the rail, so
/// Settings, and therefore pairing, could not be opened at all.
///
/// InkWell is the fix, for the same reason it was on the poster cards: a D-pad
/// OK press arrives as an ActivateIntent, which only widgets registering an
/// Actions handler respond to.
class _TvRail extends StatelessWidget {
  const _TvRail({
    required this.destinations,
    required this.branches,
    required this.selectedIndex,
    required this.onSelected,
    required this.itemFocus,
    required this.expanded,
    required this.collapsedWidth,
    required this.expandedWidth,
  });

  final List<({IconData icon, IconData selected, String label})> destinations;

  /// Indexes into [destinations] to show, in order.
  final List<int> branches;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final List<FocusNode> itemFocus;
  final bool expanded;
  final double collapsedWidth;
  final double expandedWidth;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      width: expanded ? expandedWidth : collapsedWidth,
      decoration: BoxDecoration(
        // A gradient rather than a panel: expanded, the rail floats over the
        // page and fades out instead of ending on a hard edge, which is what
        // stops it reading as a phone drawer bolted onto a television.
        gradient: LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: expanded
              ? [
                  AppColors.background,
                  AppColors.background.withValues(alpha: 0.97),
                  AppColors.background.withValues(alpha: 0.0),
                ]
              : [
                  AppColors.background.withValues(alpha: 0.85),
                  AppColors.background.withValues(alpha: 0.0),
                ],
          stops: expanded ? const [0.0, 0.62, 1.0] : const [0.0, 1.0],
        ),
      ),
      // Clear of the overscan crop, which eats the outer few percent of the
      // picture on a real set. Scrollable so the rail cannot overflow on a
      // short screen — six items at a readable size do not fit every panel,
      // and an overflow here is a hang rather than a cosmetic glitch.
      padding: const EdgeInsets.only(top: 28, bottom: 20, left: 20),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final i in branches)
              _TvRailItem(
                icon: i == selectedIndex
                    ? destinations[i].selected
                    : destinations[i].icon,
                label: destinations[i].label,
                selected: i == selectedIndex,
                expanded: expanded,
                focusNode: itemFocus[i],
                onTap: () => onSelected(i),
              ),
          ],
        ),
      ),
    );
  }
}

class _TvRailItem extends StatefulWidget {
  const _TvRailItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.expanded,
    required this.focusNode,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final bool expanded;
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  State<_TvRailItem> createState() => _TvRailItemState();
}

class _TvRailItemState extends State<_TvRailItem> {
  bool _focused = false;

  /// Height of one row. Generous on purpose — a 10-foot UI wants targets you
  /// can land on without aiming.
  static const _rowHeight = 56.0;

  /// Width of the icon column, matched to the rail's collapsed width so icons
  /// do not shift sideways when the labels appear.
  static const _iconColumn = 56.0;

  @override
  Widget build(BuildContext context) {
    // Three states, and they have to be told apart instantly from a sofa:
    //   focused  — where the remote is now: solid accent, dark text
    //   selected — the tab you are on: accent text, no fill
    //   neither  — muted
    // The old version filled BOTH focused and selected, which on a real screen
    // read as two cursors at once.
    final Color foreground = _focused
        ? Colors.black
        : widget.selected
            ? AppColors.accentAlt
            : AppColors.textSecondary;

    return Padding(
      padding: const EdgeInsets.only(bottom: 6, right: 20),
      child: InkWell(
        onTap: widget.onTap,
        focusNode: widget.focusNode,
        onFocusChange: (v) => setState(() => _focused = v),
        borderRadius: BorderRadius.circular(_rowHeight / 2),
        focusColor: Colors.transparent,
        hoverColor: Colors.transparent,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          height: _rowHeight,
          decoration: BoxDecoration(
            color: _focused ? AppColors.accent : Colors.transparent,
            borderRadius: BorderRadius.circular(_rowHeight / 2),
          ),
          child: Row(
            children: [
              SizedBox(
                width: _iconColumn,
                child: Icon(widget.icon, size: 26, color: foreground),
              ),
              // Laid out at full width and clipped, so the label slides out
              // from behind the icon column instead of being re-wrapped
              // character by character while the rail is mid-animation.
              Expanded(
                child: ClipRect(
                  child: OverflowBox(
                    alignment: Alignment.centerLeft,
                    minWidth: 0,
                    maxWidth: 200,
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 160),
                      opacity: widget.expanded ? 1 : 0,
                      child: Text(
                        widget.label,
                        maxLines: 1,
                        softWrap: false,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          color: foreground,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
