import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../utils/constants.dart';

/// The title row at the top of a page. Tab roots pass [hideBack] and get a
/// large title; pushed pages get a round back button beside a smaller one.
Widget header(BuildContext context, String title,
    {bool hideBack = false, VoidCallback? onMoreOptions, Widget? trailing}) {
  // A Builder, so the status-bar inset is read where the header actually
  // sits (inside any SafeArea), not where the caller's build method runs.
  return Builder(builder: (context) {
    final theme = Theme.of(context);
    final buttonColor = theme.colorScheme.onSurface.withValues(alpha: 0.07);

    return Padding(
      padding: EdgeInsets.fromLTRB(
        hideBack ? kPagePadding : 12,
        // Whatever status-bar inset no SafeArea above has consumed yet.
        MediaQuery.paddingOf(context).top + (hideBack ? 20 : 10),
        8,
        hideBack ? 8 : 10,
      ),
      child: Row(
        children: [
          if (!hideBack) ...[
            Material(
              color: buttonColor,
              shape: const CircleBorder(),
              clipBehavior: Clip.antiAlias,
              child: IconButton(
                tooltip: 'Back',
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(CupertinoIcons.back, size: 20),
              ),
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: hideBack
                  ? theme.textTheme.headlineMedium
                  : theme.textTheme.titleLarge?.copyWith(fontSize: 21),
            ),
          ),
          if (trailing != null) trailing,
          if (onMoreOptions != null)
            IconButton(
              icon: const Icon(Icons.more_vert),
              onPressed: onMoreOptions,
            )
          else
            const SizedBox(width: 12),
        ],
      ),
    );
  });
}
