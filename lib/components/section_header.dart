import 'package:flutter/material.dart';

import '../utils/constants.dart';

/// A quiet label that introduces a group of rows.
Widget sectionHeader(String title) {
  return Builder(
    builder: (context) => Padding(
      padding:
          const EdgeInsets.only(left: kPagePadding + 4, right: kPagePadding),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          title.toUpperCase(),
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w800,
            letterSpacing: 1.1,
            color: Theme.of(context).hintColor,
          ),
        ),
      ),
    ),
  );
}
