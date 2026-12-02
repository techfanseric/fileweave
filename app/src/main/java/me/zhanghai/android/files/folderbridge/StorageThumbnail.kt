package me.zhanghai.android.files.folderbridge

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.InputStream
import java.io.ByteArrayOutputStream

/** Bounded image thumbnail decoder shared by phone storage and screenshot scopes. */
internal fun imageThumbnail(maxSide: Int, open: () -> InputStream): ByteArray? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    open().use { BitmapFactory.decodeStream(it, null, bounds) }
    val largest = maxOf(bounds.outWidth, bounds.outHeight)
    if (largest < 1) return null
    val options = BitmapFactory.Options().apply {
        inSampleSize = 1
        while (largest / inSampleSize > maxSide) inSampleSize *= 2
    }
    val bitmap = open().use { BitmapFactory.decodeStream(it, null, options) } ?: return null
    return try {
        ByteArrayOutputStream().use { output ->
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, 80, output)) output.toByteArray() else null
        }
    } finally {
        bitmap.recycle()
    }
}
