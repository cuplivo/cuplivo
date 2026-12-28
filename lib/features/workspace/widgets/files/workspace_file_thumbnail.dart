import 'dart:io';

import 'package:Cuplivo/features/chat/widgets/workspace_tool_ui.dart'
    show workspaceFileTypeIcon;
import 'package:Cuplivo/features/workspace/widgets/files/file_browser_ops.dart';
import 'package:Cuplivo/features/workspace/widgets/preview/preview_file_type.dart';
import 'package:Cuplivo/utils/safe_resize_image.dart';
import 'package:Cuplivo/utils/thumbnail_file_image.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

/// A cached, static thumbnail loaded only when its file row is built.
class WorkspaceFileThumbnail extends StatelessWidget {
  const WorkspaceFileThumbnail({
    super.key,
    required this.entry,
    required this.iconColor,
    this.size = 32,
    this.iconSize = 20,
  });

  static const int maxDecodeEdge = 128;
  static const int maxSourceBytes = ThumbnailFileImage.maxSourceBytes;

  final FileBrowserEntry entry;
  final Color iconColor;
  final double size;
  final double iconSize;

  static bool supports(FileBrowserEntry entry) =>
      !entry.isDirectory &&
      kPreviewImageExtensions.contains(p.extension(entry.name).toLowerCase());

  @override
  Widget build(BuildContext context) {
    final fallback = Center(
      child: Icon(
        workspaceFileTypeIcon(entry.name),
        size: iconSize,
        color: iconColor,
      ),
    );
    final edge = (size * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(
      1,
      maxDecodeEdge,
    );
    return SizedBox.square(
      dimension: size,
      child: entry.size <= 0 || entry.size > maxSourceBytes
          ? fallback
          : ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: Image(
                image: SafeResizeImage.wrap(
                  ThumbnailFileImage(
                    File(entry.hostPath),
                    revision: (modified: entry.modified, size: entry.size),
                    allowAnimatedSource: true,
                  ),
                  width: edge,
                  height: edge,
                  fit: SafeResizeFit.cover,
                  maxEdge: maxDecodeEdge,
                  maxPixels: maxDecodeEdge * maxDecodeEdge,
                ),
                width: size,
                height: size,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.low,
                excludeFromSemantics: true,
                frameBuilder: (_, child, frame, _) =>
                    frame == null ? fallback : child,
                errorBuilder: (_, _, _) => fallback,
              ),
            ),
    );
  }
}
