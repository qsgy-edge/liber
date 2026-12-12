import 'package:flutter/material.dart';

/// Both layouts build only the books in or near the viewport. The parent owns
/// the scroll position across the online, local and imported sections.
class ShelfBooks extends StatelessWidget {
  const ShelfBooks({
    super.key,
    required this.heading,
    required this.grid,
    required this.count,
    required this.itemBuilder,
  });

  final String heading;
  final bool grid;
  final int count;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) {
    if (count == 0) return const SliverToBoxAdapter();
    final theme = Theme.of(context);
    final scale = MediaQuery.textScalerOf(context);
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    heading,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text('$count', style: theme.textTheme.bodySmall),
              ],
            ),
          ),
        ),
        if (grid)
          SliverGrid.builder(
            gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 170 + scale.scale(20),
              crossAxisSpacing: 16,
              mainAxisSpacing: 16,
              mainAxisExtent: 156 + scale.scale(74),
            ),
            itemCount: count,
            itemBuilder: itemBuilder,
          )
        else
          SliverList.builder(itemCount: count, itemBuilder: itemBuilder),
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
      ],
    );
  }
}

class ShelfBookTile extends StatelessWidget {
  const ShelfBookTile({
    super.key,
    required this.grid,
    required this.title,
    required this.progress,
    this.author = '',
    this.onTap,
    this.trailing,
    this.enabled = true,
  });

  final bool grid;
  final String title;
  final String author;
  final String progress;
  final VoidCallback? onTap;
  final Widget? trailing;
  final bool enabled;

  // Keep the ink on the moving tile when the filter or URL field changes
  // the height of the preceding sliver without a scroll notification.
  @override
  Widget build(BuildContext context) =>
      Material(type: MaterialType.transparency, child: _tile(context));

  Widget _tile(BuildContext context) {
    final theme = Theme.of(context);
    final cover = _BookCover(title: title, author: author, large: grid);
    if (!grid) {
      final wide = MediaQuery.sizeOf(context).width >= 900;
      final byline = Text(author, maxLines: 1, overflow: TextOverflow.ellipsis);
      final position = Text(
        progress,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      );
      final name = Text(
        title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.titleMedium,
      );
      return ListTile(
        enabled: enabled,
        contentPadding: EdgeInsets.zero,
        shape: Border(
          bottom: BorderSide(
            color: theme.colorScheme.outlineVariant.withAlpha(90),
          ),
        ),
        leading: SizedBox(width: 40, height: 56, child: cover),
        title: wide
            ? Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        name,
                        if (author.isNotEmpty)
                          DefaultTextStyle(
                            style: theme.textTheme.bodySmall!,
                            child: byline,
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(child: position),
                ],
              )
            : name,
        subtitle: wide
            ? null
            : Wrap(
                spacing: 12,
                children: [if (author.isNotEmpty) byline, position],
              ),
        trailing: trailing,
        onTap: onTap,
      );
    }
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: enabled ? onTap : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(child: cover),
          SizedBox(
            height: 16 + MediaQuery.textScalerOf(context).scale(36),
            child: Row(
              children: [
                Expanded(
                  child: Tooltip(
                    message: progress,
                    excludeFromSemantics: true,
                    child: Text(
                      progress,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                ?trailing,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A local jacket: opening the shelf never sends the reader's book URLs to
/// image hosts. The same book keeps its colour when filtering or switching views.
class _BookCover extends StatelessWidget {
  const _BookCover({
    required this.title,
    required this.author,
    required this.large,
  });

  final String title;
  final String author;
  final bool large;

  static const _inks = [
    Color(0xff164753),
    Color(0xff345f51),
    Color(0xff994a3a),
    Color(0xff424873),
    Color(0xff795829),
    Color(0xff405e70),
  ];

  @override
  Widget build(BuildContext context) {
    final ink = _inks[title.hashCode % _inks.length];
    return Ink(
      decoration: BoxDecoration(
        color: ink,
        borderRadius: BorderRadius.circular(5),
        border: Border(
          left: BorderSide(
            color: Colors.black.withAlpha(38),
            width: large ? 6 : 3,
          ),
        ),
      ),
      child: CustomPaint(
        painter: const _Horizon(),
        child: !large
            ? null
            : Tooltip(
                message: title,
                excludeFromSemantics: true,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 16, 10, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(
                                color: Colors.white,
                                fontWeight: FontWeight.w600,
                              ),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (author.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          author,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(
                            context,
                          ).textTheme.bodySmall?.copyWith(color: Colors.white),
                        ),
                      ],
                      const SizedBox(height: 44),
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}

class _Horizon extends CustomPainter {
  const _Horizon();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    canvas.save();
    canvas.clipRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(5)),
    );
    canvas.drawCircle(
      Offset(w * .74, h * .76),
      size.shortestSide * .075,
      Paint()..color = const Color(0xffffe9bc),
    );
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * .009
      ..color = Colors.white38;
    for (var i = 0; i < 9; i++) {
      final y = h * (.83 + i * .029);
      canvas.drawPath(
        Path()
          ..moveTo(0, y)
          ..cubicTo(w * .38, y - h * .23, w * .54, y + h * .23, w, y - h * .02),
        pen,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Horizon oldDelegate) => false;
}
