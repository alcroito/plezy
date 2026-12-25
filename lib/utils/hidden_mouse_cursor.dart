import 'dart:io';

import 'package:flutter/services.dart';

/// Cursor for areas where the pointer should be invisible.
///
/// On webOS (Linux) the runner drops `wl_pointer.set_cursor`, so the image the
/// embedder uses to hide the pointer shows up as a window and minimizes Plezy.
/// The TV hides its pointer by itself.
final MouseCursor hiddenMouseCursor = Platform.isLinux ? SystemMouseCursors.basic : SystemMouseCursors.none;
