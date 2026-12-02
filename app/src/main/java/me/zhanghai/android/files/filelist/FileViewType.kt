/*
 * Copyright (c) 2023 Hai Zhang <dreaming.in.code.zh@gmail.com>
 * All Rights Reserved.
 */

package me.zhanghai.android.files.filelist

enum class FileViewType {
    LIST,
    GRID,
    COMPACT,
    PREVIEW,
    // Append new values so persisted ordinals from earlier releases keep their meaning.
    EXTRA_COMPACT,
    DENSE
}
