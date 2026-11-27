import 'dart:collection';
import '../../core/models/media_creation.dart';
import '../../core/providers/settings_provider.dart';
import '../../core/services/media/media_adapter_resolver.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../core/models/model_spec.dart';
import '../../core/utils/token_format.dart';
import '../../icons/lucide_adapter.dart';
import '../../l10n/app_localizations.dart';
import 'package:Cuplivo/theme/app_font_weights.dart';

IconData _modalityIcon(Modality m) => switch (m) {
  Modality.text => Lucide.Type,
  Modality.image => Lucide.Image,
  Modality.audio => Lucide.AudioLines,
  Modality.video => Lucide.FileVideo,
  Modality.pdf => Lucide.FileText,
};

/// Shared model tag/capsule renderer used across model lists.
class ModelTagWrap extends StatelessWidget {
  const ModelTagWrap({
    super.key,
    required this.model,
    this.alignment = WrapAlignment.start,
  });

  final ModelSpec model;
  final WrapAlignment alignment;

  Widget _abilityChip({
    required bool isDark,
    required String label,
    required Color baseColor,
    required EdgeInsets padding,
    required Widget child,
    required double darkBgAlpha,
    required double lightBgAlpha,
    required double borderAlpha,
  }) {
    return Tooltip(
      message: label,
      child: Semantics(
        label: label,
        child: ExcludeSemantics(
          child: Container(
            decoration: BoxDecoration(
              color: isDark
                  ? baseColor.withValues(alpha: darkBgAlpha)
                  : baseColor.withValues(alpha: lightBgAlpha),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: baseColor.withValues(alpha: borderAlpha),
                width: 0.5,
              ),
            ),
            padding: padding,
            child: child,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bool isEmbedding = model.type == ModelType.embedding;
    final chatLabel = l10n?.modelSelectSheetChatType ?? 'Chat';
    final embeddingLabel = l10n?.modelSelectSheetEmbeddingType ?? 'Embedding';
    final imageTypeLabel = l10n?.modelSpecFormImageType ?? 'Image';
    final textLabel = l10n?.modelDetailSheetTextMode ?? 'Text';
    final imageLabel = l10n?.modelDetailSheetImageMode ?? 'Image';
    final audioLabel = l10n?.modelSpecFormAudioMode ?? 'Audio';
    final videoLabel = l10n?.modelSpecFormVideoMode ?? 'Video';
    final pdfLabel = l10n?.modelSpecFormPdfMode ?? 'PDF';
    final toolsLabel = l10n?.modelDetailSheetToolsAbility ?? 'Tools';
    final reasoningLabel =
        l10n?.modelDetailSheetReasoningAbility ?? 'Reasoning';
    final decisionLabel = l10n?.modelDetailSheetDecisionType ?? 'Decision';
    final contextLabel = l10n?.modelSpecFormContextWindow ?? 'Context window';

    final chips = <Widget>[];

    chips.add(
      Container(
        decoration: BoxDecoration(
          color: isDark
              ? cs.primary.withValues(alpha: 0.25)
              : cs.primary.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: cs.primary.withValues(alpha: 0.2),
            width: 0.5,
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (model.type == ModelType.decision) ...[
              Icon(
                // A decision model points a direction; the compass is the
                // marker a picker shows in front of its name.
                Lucide.Compass,
                size: 11,
                color: isDark ? cs.primary : cs.primary.withValues(alpha: 0.9),
              ),
              const SizedBox(width: 4),
            ],
            Text(
              switch (model.type) {
                ModelType.embedding => embeddingLabel,
                ModelType.image => imageTypeLabel,
                ModelType.video => videoLabel,
                ModelType.decision => decisionLabel,
                ModelType.other =>
                  l10n?.providerDetailPageOtherModelsGroupTitle ?? 'Other',
                ModelType.chat => chatLabel,
              },
              style: TextStyle(
                fontSize: 11,
                color: isDark ? cs.primary : cs.primary.withValues(alpha: 0.9),
                fontWeight: AppFontWeights.medium,
              ),
            ),
          ],
        ),
      ),
    );

    final bool embeddingHasNonTextMods =
        isEmbedding && model.input.any((m) => m != Modality.text);
    final inputMods = (isEmbedding && !embeddingHasNonTextMods)
        ? const [Modality.text]
        : (model.type != ModelType.embedding && model.input.isEmpty
              ? const [Modality.text]
              : model.input);
    final outputMods = isEmbedding
        ? const [Modality.text]
        : (model.type != ModelType.embedding && model.output.isEmpty
              ? const [Modality.text]
              : model.output);

    final inputModsUnique = LinkedHashSet<Modality>.from(
      inputMods,
    ).toList(growable: false);
    final outputModsUnique = LinkedHashSet<Modality>.from(
      outputMods,
    ).toList(growable: false);
    String modLabel(Modality m) => switch (m) {
      Modality.text => textLabel,
      Modality.image => imageLabel,
      Modality.audio => audioLabel,
      Modality.video => videoLabel,
      Modality.pdf => pdfLabel,
    };
    final ioLabel =
        '${inputModsUnique.map(modLabel).join(', ')} -> ${outputModsUnique.map(modLabel).join(', ')}';

    chips.add(
      Tooltip(
        message: ioLabel,
        child: Semantics(
          label: ioLabel,
          child: ExcludeSemantics(
            child: Container(
              decoration: BoxDecoration(
                color: isDark
                    ? cs.tertiary.withValues(alpha: 0.25)
                    : cs.tertiary.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: cs.tertiary.withValues(alpha: 0.2),
                  width: 0.5,
                ),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final mod in inputModsUnique)
                    Padding(
                      padding: const EdgeInsets.only(right: 2),
                      child: Icon(
                        _modalityIcon(mod),
                        size: 12,
                        color: isDark
                            ? cs.tertiary
                            : cs.tertiary.withValues(alpha: 0.9),
                      ),
                    ),
                  Icon(
                    Lucide.ChevronRight,
                    size: 12,
                    color: isDark
                        ? cs.tertiary
                        : cs.tertiary.withValues(alpha: 0.9),
                  ),
                  for (final mod in outputModsUnique)
                    Padding(
                      padding: const EdgeInsets.only(left: 2),
                      child: Icon(
                        _modalityIcon(mod),
                        size: 12,
                        color: isDark
                            ? cs.tertiary
                            : cs.tertiary.withValues(alpha: 0.9),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (!isEmbedding) {
      final uniqueAbilities = LinkedHashSet<ModelAbility>.from(model.abilities);
      for (final ab in uniqueAbilities) {
        switch (ab) {
          case ModelAbility.tool:
            chips.add(
              _abilityChip(
                isDark: isDark,
                label: toolsLabel,
                baseColor: cs.primary,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                child: Icon(
                  Lucide.Hammer,
                  size: 12,
                  color: isDark
                      ? cs.primary
                      : cs.primary.withValues(alpha: 0.9),
                ),
                darkBgAlpha: 0.25,
                lightBgAlpha: 0.15,
                borderAlpha: 0.2,
              ),
            );
          case ModelAbility.reasoning:
            chips.add(
              _abilityChip(
                isDark: isDark,
                label: reasoningLabel,
                baseColor: cs.secondary,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                child: SvgPicture.asset(
                  'assets/icons/deepthink.svg',
                  width: 12,
                  height: 12,
                  colorFilter: ColorFilter.mode(
                    isDark ? cs.secondary : cs.secondary.withValues(alpha: 0.9),
                    BlendMode.srcIn,
                  ),
                  errorBuilder: (_, __, ___) {
                    if (kDebugMode) {
                      debugPrint(
                        '[ModelTagWrap] Failed to load assets/icons/deepthink.svg',
                      );
                    }
                    return Icon(
                      Lucide.Brain,
                      size: 12,
                      color: isDark
                          ? cs.secondary
                          : cs.secondary.withValues(alpha: 0.9),
                    );
                  },
                  placeholderBuilder: (_) {
                    return Icon(
                      Lucide.Brain,
                      size: 12,
                      color: isDark
                          ? cs.secondary
                          : cs.secondary.withValues(alpha: 0.9),
                    );
                  },
                ),
                darkBgAlpha: 0.3,
                lightBgAlpha: 0.18,
                borderAlpha: 0.25,
              ),
            );
          case ModelAbility.structuredOutput:
            break;
        }
      }
    }

    final contextWindow = model.contextWindow;
    if (contextWindow != null) {
      chips.add(
        Tooltip(
          message: contextLabel,
          child: Semantics(
            label: '$contextLabel ${formatTokenCount(contextWindow)}',
            child: ExcludeSemantics(
              child: Container(
                decoration: BoxDecoration(
                  color: isDark
                      ? cs.onSurface.withValues(alpha: 0.12)
                      : cs.onSurface.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: cs.onSurface.withValues(alpha: 0.16),
                    width: 0.5,
                  ),
                ),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                child: Text(
                  formatTokenCount(contextWindow),
                  style: TextStyle(
                    fontSize: 11,
                    color: cs.onSurface.withValues(alpha: isDark ? 0.86 : 0.78),
                    fontWeight: AppFontWeights.medium,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Wrap(
      spacing: 6,
      runSpacing: 6,
      alignment: alignment,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: chips,
    );
  }
}

/// Show the reference inputs the configured media adapter actually supports.
ModelSpec mediaCapsuleModel(ProviderConfig provider, ModelSpec model) {
  if (!model.type.isMedia) return model;
  final video = model.type == ModelType.video;
  final caps = const MediaAdapterResolver().capabilities(
    provider,
    video ? MediaMode.video : MediaMode.image,
    model.id,
  );
  return model.copyWith(
    input: [
      Modality.text,
      if (caps != null && caps.maxReferences > 0) Modality.image,
    ],
    output: [if (video) Modality.video else Modality.image],
    abilities: const [],
  );
}

class ModelCapsulesRow extends StatelessWidget {
  const ModelCapsulesRow({
    super.key,
    required this.model,
    this.iconSize = 12,
    this.pillPadding = const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
    this.bgOpacityDark = 0.20,
    this.bgOpacityLight = 0.16,
    this.borderOpacity = 0.25,
    this.itemSpacing = 4,
    this.alignment = WrapAlignment.start,
  }) : _mobilePicker = null,
       _providerList = false,
       _wrap = false,
       selected = false,
       trailing = null;

  /// Borderless badges for the model picker (single-line by default, or wrapping
  /// onto a clean second row with an optional trailing widget).
  const ModelCapsulesRow.picker({
    Key? key,
    required ModelSpec model,
    required bool mobile,
    bool wrap = false,
    Widget? trailing,
  }) : this._compact(
         key: key,
         model: model,
         mobile: mobile,
         providerList: false,
         wrap: wrap,
         trailing: trailing,
       );

  /// Provider settings use the same badges, with wrapping at their natural size.
  const ModelCapsulesRow.providerList({
    Key? key,
    required ModelSpec model,
    required bool mobile,
    bool selected = false,
    Widget? trailing,
  }) : this._compact(
         key: key,
         model: model,
         mobile: mobile,
         providerList: true,
         trailing: trailing,
         selected: selected,
       );

  const ModelCapsulesRow._compact({
    super.key,
    required this.model,
    required bool mobile,
    required bool providerList,
    this.selected = false,
    bool wrap = false,
    this.trailing,
  }) : iconSize = 12,
       pillPadding = EdgeInsets.zero,
       bgOpacityDark = .15,
       bgOpacityLight = .12,
       borderOpacity = 0,
       itemSpacing = mobile ? 3 : 4,
       alignment = (mobile && providerList) || wrap
           ? WrapAlignment.start
           : WrapAlignment.end,
       _mobilePicker = mobile,
       _providerList = providerList,
       _wrap = wrap;

  final bool selected;
  final bool _providerList;
  final bool _wrap;
  final Widget? trailing;
  final bool? _mobilePicker;
  final ModelSpec model;
  final double iconSize;
  final EdgeInsets pillPadding;
  final double bgOpacityDark;
  final double bgOpacityLight;
  final double borderOpacity;
  final double itemSpacing;
  final WrapAlignment alignment;

  bool get _mobileProviderList => _providerList && _mobilePicker == true;

  Set<Modality> get _inputIcons => model.input.toSet()..remove(Modality.text);
  Set<Modality> get _outputIcons => {
    if (model.type != ModelType.embedding &&
        model.output.contains(Modality.image))
      Modality.image,
    if (model.output.contains(Modality.video)) Modality.video,
    if (_mobileProviderList && model.output.contains(Modality.audio))
      Modality.audio,
  };
  Set<ModelAbility> get _abilityIcons => {
    if (model.type == ModelType.chat ||
        (_mobileProviderList && model.type == ModelType.other))
      ...model.abilities.where(
        (ability) =>
            ability == ModelAbility.tool || ability == ModelAbility.reasoning,
      ),
  };
  double get _pickerIconWidth => _mobilePicker! && !_providerList ? 19 : 22;
  double get _pickerContextPadding => _mobilePicker! && !_providerList ? 5 : 6;
  String? get _contextCount {
    final tokens = model.contextWindow;
    if (tokens == null || model.type.isMedia) return null;
    final count = formatTokenCount(tokens);
    return _mobilePicker == null ? count : count.toUpperCase();
  }

  /// Whether any picker badge will be rendered for this model.
  bool get hasPickerBadges =>
      _inputIcons.isNotEmpty ||
      _outputIcons.isNotEmpty ||
      _abilityIcons.isNotEmpty ||
      _contextCount != null;

  /// Width of each individual picker badge, used for exact wrap measurement.
  List<double> pickerItemWidths(double Function(String) measureCount) {
    final icons =
        _inputIcons.length + _outputIcons.length + _abilityIcons.length;
    final count = _contextCount;
    return [
      for (var i = 0; i < icons; i++) _pickerIconWidth,
      if (count != null) measureCount(count) + 2 * _pickerContextPadding,
    ];
  }

  /// Natural width of the picker badges before the row scales them to fit.
  double pickerWidth(double Function(String) measureCount) {
    final icons =
        _inputIcons.length + _outputIcons.length + _abilityIcons.length;
    final count = _contextCount;
    final badges = icons + (count == null ? 0 : 1);
    if (badges == 0) return 0;
    return icons * _pickerIconWidth +
        (badges - 1) * itemSpacing +
        (count == null ? 0 : measureCount(count) + 2 * _pickerContextPadding);
  }

  static TextStyle get pickerCountStyle =>
      TextStyle(fontSize: 11, height: 1, fontWeight: AppFontWeights.medium);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final inputLabel = l10n?.modelDetailSheetInputModesLabel ?? 'Input';
    final outputLabel = l10n?.modelDetailSheetOutputModesLabel ?? 'Output';
    final imageLabel = l10n?.modelDetailSheetImageMode ?? 'Image';
    final audioLabel = l10n?.modelSpecFormAudioMode ?? 'Audio';
    final videoLabel = l10n?.modelSpecFormVideoMode ?? 'Video';
    final pdfLabel = l10n?.modelSpecFormPdfMode ?? 'PDF';
    final toolsLabel = l10n?.modelDetailSheetToolsAbility ?? 'Tools';
    final reasoningLabel =
        l10n?.modelDetailSheetReasoningAbility ?? 'Reasoning';
    final contextLabel = l10n?.modelSpecFormContextWindow ?? 'Context window';

    Widget pillCapsule(Widget icon, Color color, {required bool contextBadge}) {
      if (_mobilePicker case final mobile?) {
        final textColor = cs.onSurface.withValues(alpha: isDark ? .68 : .64);
        final bg = _mobileProviderList && selected
            ? cs.surface
            : contextBadge
            ? cs.onSurface.withValues(alpha: isDark ? .07 : .055)
            : color.withValues(
                alpha: color == cs.primary
                    ? (isDark ? .14 : .10)
                    : (isDark ? .15 : .12),
              );
        final height = mobile && !_providerList ? 19.0 : 20.0;
        return Container(
          constraints: contextBadge && _providerList
              ? BoxConstraints(minHeight: height)
              : null,
          height: contextBadge && _providerList ? null : height,
          width: contextBadge ? null : _pickerIconWidth,
          padding: contextBadge
              ? EdgeInsets.symmetric(horizontal: _pickerContextPadding)
              : null,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Align(
            widthFactor: 1,
            heightFactor: 1,
            child: contextBadge
                ? DefaultTextStyle.merge(
                    style: TextStyle(color: textColor),
                    child: icon,
                  )
                : icon,
          ),
        );
      }
      final bg = isDark
          ? color.withValues(alpha: bgOpacityDark)
          : color.withValues(alpha: bgOpacityLight);
      final bd = color.withValues(alpha: borderOpacity);
      return Container(
        padding: pillPadding,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: bd, width: 0.5),
        ),
        child: icon,
      );
    }

    Widget labeledCapsule({
      required String label,
      required Widget icon,
      required Color color,
      bool contextBadge = false,
    }) {
      return Tooltip(
        message: label,
        child: Semantics(
          label: label,
          child: ExcludeSemantics(
            child: pillCapsule(icon, color, contextBadge: contextBadge),
          ),
        ),
      );
    }

    final caps = <Widget>[];
    final inputs = _inputIcons;
    final outputs = _outputIcons;

    final visionColor = _mobilePicker == null ? cs.secondary : cs.tertiary;
    if (inputs.contains(Modality.image)) {
      caps.add(
        labeledCapsule(
          label: '$inputLabel: $imageLabel',
          icon: Icon(Lucide.Eye, size: iconSize, color: visionColor),
          color: visionColor,
        ),
      );
    }

    if (inputs.contains(Modality.audio)) {
      caps.add(
        labeledCapsule(
          label: '$inputLabel: $audioLabel',
          icon: Icon(Lucide.AudioLines, size: iconSize, color: cs.tertiary),
          color: cs.tertiary,
        ),
      );
    }

    if (inputs.contains(Modality.video)) {
      caps.add(
        labeledCapsule(
          label: '$inputLabel: $videoLabel',
          icon: Icon(Lucide.FileVideo, size: iconSize, color: cs.tertiary),
          color: cs.tertiary,
        ),
      );
    }

    if (inputs.contains(Modality.pdf)) {
      caps.add(
        labeledCapsule(
          label: '$inputLabel: $pdfLabel',
          icon: Icon(Lucide.FileText, size: iconSize, color: cs.tertiary),
          color: cs.tertiary,
        ),
      );
    }

    if (outputs.contains(Modality.image)) {
      caps.add(
        labeledCapsule(
          label: '$outputLabel: $imageLabel',
          icon: Icon(Lucide.Image, size: iconSize, color: cs.tertiary),
          color: cs.tertiary,
        ),
      );
    }

    if (outputs.contains(Modality.video)) {
      caps.add(
        labeledCapsule(
          label: '$outputLabel: $videoLabel',
          icon: Icon(LucideIcons.video, size: iconSize, color: cs.tertiary),
          color: cs.tertiary,
        ),
      );
    }

    if (outputs.contains(Modality.audio)) {
      caps.add(
        labeledCapsule(
          label: '$outputLabel: $audioLabel',
          icon: Icon(LucideIcons.volume2, size: iconSize, color: cs.tertiary),
          color: cs.tertiary,
        ),
      );
    }

    for (final ab in _abilityIcons) {
      switch (ab) {
        case ModelAbility.tool:
          caps.add(
            labeledCapsule(
              label: toolsLabel,
              icon: Icon(Lucide.Hammer, size: iconSize, color: cs.primary),
              color: cs.primary,
            ),
          );
        case ModelAbility.reasoning:
          caps.insert(
            _mobilePicker == null ? caps.length : 0,
            labeledCapsule(
              label: reasoningLabel,
              icon: SvgPicture.asset(
                'assets/icons/deepthink.svg',
                width: iconSize,
                height: iconSize,
                colorFilter: ColorFilter.mode(cs.secondary, BlendMode.srcIn),
                errorBuilder: (_, __, ___) {
                  if (kDebugMode) {
                    debugPrint(
                      '[ModelCapsulesRow] Failed to load assets/icons/deepthink.svg',
                    );
                  }
                  return Icon(
                    Lucide.Brain,
                    size: iconSize,
                    color: cs.secondary,
                  );
                },
                placeholderBuilder: (_) {
                  return Icon(
                    Lucide.Brain,
                    size: iconSize,
                    color: cs.secondary,
                  );
                },
              ),
              color: cs.secondary,
            ),
          );
        case ModelAbility.structuredOutput:
          break;
      }
    }

    if (_mobileProviderList) {
      final specialType = switch (model.type) {
        ModelType.embedding => (
          LucideIcons.binary,
          l10n?.modelDetailSheetEmbeddingType ?? 'Embedding',
        ),
        ModelType.decision => (
          LucideIcons.gitBranch,
          l10n?.modelTypeDecision ?? 'Decision',
        ),
        ModelType.other => (
          LucideIcons.box,
          l10n?.providerDetailPageOtherModelsGroupTitle ?? 'Other',
        ),
        _ => null,
      };
      if (specialType != null) {
        caps.insert(
          0,
          labeledCapsule(
            label: specialType.$2,
            icon: Icon(specialType.$1, size: iconSize, color: cs.secondary),
            color: cs.secondary,
          ),
        );
      }
    }

    final count = _contextCount;
    if (count != null) {
      caps.add(
        labeledCapsule(
          label: _providerList ? '$contextLabel $count' : contextLabel,
          contextBadge: true,
          icon: Text(
            count,
            style: _mobilePicker != null
                ? pickerCountStyle
                : TextStyle(
                    fontSize: iconSize,
                    height: 1,
                    color: cs.onSurface.withValues(alpha: .82),
                    fontWeight: AppFontWeights.medium,
                  ),
          ),
          color: cs.onSurface,
        ),
      );
    }

    if (trailing != null) {
      caps.add(trailing!);
    }

    if (caps.isEmpty) return const SizedBox.shrink();

    if (_mobilePicker != null && !_providerList && !_wrap) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: itemSpacing,
        children: caps,
      );
    }
    return Wrap(
      spacing: itemSpacing,
      runSpacing: itemSpacing,
      alignment: alignment,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: caps,
    );
  }
}
