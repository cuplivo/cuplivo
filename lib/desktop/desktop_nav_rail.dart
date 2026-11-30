import 'dart:io' show File, Platform;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../shared/widgets/emoji_text.dart';
import '../l10n/app_localizations.dart';
import '../core/providers/user_provider.dart';
import '../core/providers/settings_provider.dart';
import 'user_profile_dialog.dart';
import '../icons/lucide_adapter.dart' as lucide;
import '../utils/sandbox_path_resolver.dart';
import '../core/models/sidebar_layout.dart';
import '../shared/widgets/sidebar_entry_labels.dart';
import 'desktop_context_menu.dart';
import 'desktop_sidebar_customization.dart';
import 'desktop_tab.dart';
import '../theme/app_font_weights.dart';
import 'widgets/desktop_pane_surface.dart';

/// A compact left rail for desktop with avatar, primary actions, and bottom system toggles.
class DesktopNavRail extends StatelessWidget {
  const DesktopNavRail({
    super.key,
    required this.activeTab,
    this.globalSearchActive = false,
    required this.onTapChat,
    required this.onTapEntry,
    required this.onTapSettings,
  });

  /// The tab on screen. The rail names tabs, not numbers: the shell owns the
  /// stack, so it owns the order too.
  final DesktopTab activeTab;
  final bool globalSearchActive;
  final VoidCallback onTapChat;

  /// Opens an entry's own tab. Which entries the rail shows, in which order and
  /// whether one is tucked into the overflow, comes from
  /// `settings.desktopRailEntries` — the same map the settings editor writes.
  final ValueChanged<SidebarEntry> onTapEntry;
  final VoidCallback onTapSettings;

  static const double width = 64.0;

  bool _isActive(SidebarEntry entry) => switch (entry) {
    SidebarEntry.search => globalSearchActive,
    SidebarEntry.history => false,
    _ => activeTab == desktopTabForEntry(entry),
  };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context)!;
    final settings = context.watch<SettingsProvider>();
    final isMac = Platform.isMacOS;
    final double topGap = isMac ? 36.0 : 8.0;
    final isChatActive = activeTab == DesktopTab.chat && !globalSearchActive;
    final isSettingsActive = activeTab == DesktopTab.settings;

    // History is reached from the chat surface, so the rail does not repeat it.
    final shown = sidebarEntriesWithVisibility(
      settings.desktopRailEntries,
      SidebarVisibility.show,
    ).where((entry) => entry != SidebarEntry.history);
    final more = sidebarEntriesWithVisibility(
      settings.desktopRailEntries,
      SidebarVisibility.more,
    );

    Widget entryButton(SidebarEntry entry) => _CircleAction(
      key: ValueKey(entry),
      tooltip: entry.label(l10n),
      icon: entry.icon,
      unread: entry == SidebarEntry.media && !settings.mediaEntrySeen,
      onTap: () => onTapEntry(entry),
      onSecondaryTapDown: (details) => showDesktopSidebarEntryMenu(
        context,
        details.globalPosition,
        entry: entry,
      ),
      size: 40,
      iconSize: 18,
      iconColor: _isActive(entry) ? cs.primary : null,
    );

    return SizedBox(
      width: width,
      child: DesktopPaneSurface(
        child: Column(
          children: [
            SizedBox(height: topGap),
            _UserAvatarButton(),
            const SizedBox(height: 12),
            _CircleAction(
              tooltip: l10n.desktopNavChatTooltip,
              icon: lucide.Lucide.MessageCircle,
              onTap: onTapChat,
              onSecondaryTapDown: (details) =>
                  showDesktopSidebarEntryMenu(context, details.globalPosition),
              size: 40,
              iconSize: 18,
              iconColor: isChatActive ? cs.primary : null,
            ),
            for (final entry in shown) ...[
              const SizedBox(height: 8),
              entryButton(entry),
            ],
            if (more.isNotEmpty) ...[
              const SizedBox(height: 8),
              Builder(
                builder: (buttonContext) => _CircleAction(
                  tooltip: l10n.sidebarMore,
                  icon: lucide.Lucide.Ellipsis,
                  onTap: () {
                    final box = buttonContext.findRenderObject()! as RenderBox;
                    showDesktopContextMenuAt(
                      context,
                      globalPosition: box.localToGlobal(
                        Offset(box.size.width, 0),
                      ),
                      items: [
                        for (final entry in more)
                          DesktopContextMenuItem(
                            icon: entry.icon,
                            label: entry.label(l10n),
                            checked: _isActive(entry),
                            onTap: () => onTapEntry(entry),
                          ),
                        DesktopContextMenuItem(
                          icon: lucide.Lucide.panelLeft,
                          label: l10n.sidebarCustomize,
                          startsGroup: true,
                          onTap: () {
                            if (context.mounted) {
                              const DesktopCustomizeSidebarNotification()
                                  .dispatch(context);
                            }
                          },
                        ),
                      ],
                    );
                  },
                  size: 40,
                  iconSize: 18,
                  iconColor: more.any(_isActive) ? cs.primary : null,
                ),
              ),
            ],
            const Spacer(),
            _ThemeCycleButton(),
            const SizedBox(height: 8),
            _CircleAction(
              tooltip: l10n.desktopNavSettingsTooltip,
              icon: lucide.Lucide.Settings,
              onTap: onTapSettings,
              size: 40,
              iconSize: 18,
              iconColor: isSettingsActive ? cs.primary : null,
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}

class _UserAvatarButton extends StatefulWidget {
  @override
  State<_UserAvatarButton> createState() => _UserAvatarButtonState();
}

class _UserAvatarButtonState extends State<_UserAvatarButton> {
  @override
  Widget build(BuildContext context) {
    final up = context.watch<UserProvider>();
    final cs = Theme.of(context).colorScheme;
    Widget avatar;
    final type = up.avatarType;
    final value = up.avatarValue;
    if (type == 'emoji' && value != null && value.isNotEmpty) {
      avatar = Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: 0.15),
          shape: BoxShape.circle,
        ),
        alignment: Alignment.center,
        child: EmojiText(value, fontSize: 18, optimizeEmojiAlign: true),
      );
    } else if (type == 'url' && value != null && value.isNotEmpty) {
      avatar = ClipOval(
        child: Image.network(
          value,
          width: 36,
          height: 36,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) {
            return _initialAvatar(up.name, cs);
          },
        ),
      );
    } else if (type == 'file' && value != null && value.isNotEmpty) {
      // Local file path (gracefully handle missing files from imported backups)
      final fixed = SandboxPathResolver.fix(value);
      final f = File(fixed);
      if (f.existsSync()) {
        avatar = ClipOval(
          child: Image(
            image: FileImage(f),
            width: 36,
            height: 36,
            fit: BoxFit.cover,
          ),
        );
      } else {
        avatar = _initialAvatar(up.name, cs);
      }
    } else {
      avatar = _initialAvatar(up.name, cs);
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: GestureDetector(
        onTap: () {
          // Open centered profile dialog
          showUserProfileDialog(context);
        },
        onSecondaryTap: () {
          // Also open dialog on right-click for consistency
          showUserProfileDialog(context);
        },
        child: _HoverCircle(size: 42, child: avatar),
      ),
    );
  }

  Widget _initialAvatar(String name, ColorScheme cs) {
    final letter = name.isNotEmpty ? name.characters.first : '?';
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.15),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Text(
        letter,
        style: TextStyle(
          color: cs.primary,
          fontWeight: AppFontWeights.emphasis,
          decoration: TextDecoration.none,
          fontSize: 36 * 0.44, // keep initial scaled to avatar size
        ),
      ),
    );
  }

  // Context menu moved into the centered dialog (avatar tap opens menu there).
}

class _CircleAction extends StatelessWidget {
  const _CircleAction({
    super.key,
    required this.icon,
    required this.onTap,
    required this.tooltip,
    this.onSecondaryTapDown,
    this.unread = false,
    this.size = 44,
    this.iconSize = 20,
    this.iconColor,
  });
  final IconData icon;
  final VoidCallback onTap;
  final String tooltip;
  final GestureTapDownCallback? onSecondaryTapDown;
  final bool unread;
  final double size;
  final double iconSize;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 300),
      child: GestureDetector(
        onTap: onTap,
        onSecondaryTapDown: onSecondaryTapDown,
        child: _HoverCircle(
          size: size,
          child: SidebarEntryGlyph(
            icon: icon,
            size: iconSize,
            color: (iconColor ?? cs.onSurface.withValues(alpha: 0.8)),
            unread: unread,
          ),
        ),
      ),
    );
  }
}

class _HoverCircle extends StatefulWidget {
  const _HoverCircle({required this.child, this.size = 44});
  final Widget child;
  final double size;
  @override
  State<_HoverCircle> createState() => _HoverCircleState();
}

class _HoverCircleState extends State<_HoverCircle> {
  bool _hovered = false;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          color: _hovered
              ? cs.primary.withValues(alpha: 0.10)
              : Colors.transparent,
          shape: BoxShape.circle,
        ),
        alignment: Alignment.center,
        child: widget.child,
      ),
    );
  }
}

class _ThemeCycleButton extends StatefulWidget {
  @override
  State<_ThemeCycleButton> createState() => _ThemeCycleButtonState();
}

class _ThemeCycleButtonState extends State<_ThemeCycleButton> {
  @override
  Widget build(BuildContext context) {
    final sp = context.watch<SettingsProvider>();
    final cs = Theme.of(context).colorScheme;
    final icon = _iconFor(sp.themeMode);
    final l10n = AppLocalizations.of(context)!;
    return Tooltip(
      message: l10n.desktopNavThemeToggleTooltip,
      waitDuration: const Duration(milliseconds: 300),
      child: GestureDetector(
        onTap: () => _cycleTheme(context),
        child: _HoverCircle(
          size: 40,
          child: Icon(
            icon,
            size: 20,
            color: cs.onSurface.withValues(alpha: 0.8),
          ),
        ),
      ),
    );
  }

  IconData _iconFor(ThemeMode mode) {
    switch (mode) {
      case ThemeMode.light:
        return lucide.Lucide.Sun;
      case ThemeMode.dark:
        return lucide.Lucide.Moon;
      case ThemeMode.system:
        return lucide.Lucide.Monitor;
    }
  }

  void _cycleTheme(BuildContext context) {
    final sp = context.read<SettingsProvider>();
    final current = sp.themeMode;
    final next = () {
      switch (current) {
        case ThemeMode.system:
          return ThemeMode.light;
        case ThemeMode.light:
          return ThemeMode.dark;
        case ThemeMode.dark:
          return ThemeMode.system;
      }
    }();
    sp.setThemeMode(next);
  }
}
