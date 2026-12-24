import 'package:flutter/widgets.dart';

/// Active-tab index shared between the app shell and its cached pages.
///
/// Deliberately dependency-free: it never disposes, so a page that unsubscribes
/// while the shell tears down can never trip a "used after disposed" assert.
class ShellTabIndex {
  int _value = 0;
  final List<void Function()> _listeners = <void Function()>[];

  int get value => _value;

  void setValue(int next) {
    if (next == _value) {
      return;
    }
    _value = next;
    // Copy first: a listener may unsubscribe itself while being notified.
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  void addListener(void Function() listener) => _listeners.add(listener);

  void removeListener(void Function() listener) => _listeners.remove(listener);
}

/// Tells a cached app-shell page which tab it belongs to and exposes the
/// shell's currently selected tab.
///
/// The shell keeps every visited tab mounted inside an [IndexedStack], so a
/// hidden screen stays alive and keeps receiving data-change events. Screens
/// that read this scope through [maybeOf] can tell whether they are the tab
/// the user is actually looking at, skip expensive reloads while another tab
/// is in front, and catch up as soon as they become visible again.
///
/// Reading the scope registers a dependency that is only notified when the
/// scope itself changes — switching tabs never rebuilds the cached pages, it
/// only fires [ShellTabIndex].
class ShellTabScope extends InheritedWidget {
  const ShellTabScope({
    super.key,
    required this.index,
    required this.activeIndex,
    required super.child,
  });

  /// Index of the tab this subtree belongs to.
  final int index;

  /// Notifies when the shell's selected tab changes.
  final ShellTabIndex activeIndex;

  /// Returns the scope wrapping the calling widget, if the shell provides one.
  static ShellTabScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ShellTabScope>();

  /// Whether this tab is the one on screen.
  bool get isActive => index == activeIndex.value;

  @override
  bool updateShouldNotify(ShellTabScope oldWidget) =>
      index != oldWidget.index || !identical(activeIndex, oldWidget.activeIndex);
}
