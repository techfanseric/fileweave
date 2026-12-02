package me.zhanghai.android.files.filelist

/** Column sizing for the measured file area, rather than the entire device screen. */
internal object FileListLayout {
    data class ItemStyle(
        val minimumHeightDp: Int,
        val verticalPaddingDp: Int,
        val nameTextSp: Float,
        val detailsTextSp: Float,
        val pathTextSp: Float
    )

    fun itemStyle(viewType: FileViewType): ItemStyle = when (viewType) {
        // A three-line recent-file row needs hierarchy, not 72dp of empty air. 68dp keeps a
        // distinct regular-list density above Compact while retaining a generous touch target.
        FileViewType.LIST, FileViewType.PREVIEW -> ItemStyle(68, 4, 16f, 12f, 11f)
        FileViewType.COMPACT -> ItemStyle(64, 4, 16f, 12f, 11f)
        FileViewType.EXTRA_COMPACT -> ItemStyle(56, 4, 15f, 12f, 11f)
        FileViewType.DENSE -> ItemStyle(48, 0, 15f, 12f, 11f)
        FileViewType.GRID -> error("Grid items use their own layout")
    }

    fun showPreview(viewType: FileViewType, widthDp: Float, fontScale: Float, picking: Boolean): Boolean =
        viewType == FileViewType.PREVIEW && !picking && widthDp >= 640 * fontScale.coerceAtLeast(1f)

    fun spanCount(
        viewType: FileViewType,
        widthDp: Float,
        fontScale: Float,
        forceSingleColumn: Boolean = false
    ): Int {
        if (viewType == FileViewType.PREVIEW) return 1
        if (forceSingleColumn && viewType != FileViewType.GRID) return 1
        // List cells retain their thumbnail, metadata and 48dp overflow target. Increase the
        // minimum width for large text instead of squeezing file names into narrow columns.
        val minimumWidth = when (viewType) {
            FileViewType.LIST, FileViewType.PREVIEW -> 320
            FileViewType.COMPACT -> 280
            FileViewType.EXTRA_COMPACT -> 260
            FileViewType.DENSE -> 240
            FileViewType.GRID -> 180
        } * fontScale.coerceAtLeast(1f)
        return (widthDp / minimumWidth).toInt().coerceAtLeast(1)
    }
}
