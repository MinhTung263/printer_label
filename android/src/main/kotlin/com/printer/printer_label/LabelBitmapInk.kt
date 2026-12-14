package com.printer.printer_label

import android.graphics.Bitmap

/** Độ đậm TSPL (DENSITY 0-15) cho tem nhãn. */
internal const val LABEL_DENSITY = 12

/**
 * Đổi [bitmap] (mutable) sang đen/trắng thuần theo cùng quy tắc [RasterBinarizer]:
 * điểm cháy khi alpha > 50 và xám < 200 (xám = 0.299R + 0.587G + 0.114B).
 */
internal fun blackenForThermal(bitmap: Bitmap) {
    val w = bitmap.width
    val h = bitmap.height
    val row = IntArray(w)
    for (y in 0 until h) {
        bitmap.getPixels(row, 0, w, 0, y, w, 1)
        for (x in 0 until w) {
            val c = row[x]
            val a = (c ushr 24) and 0xFF
            val r = (c shr 16) and 0xFF
            val g = (c shr 8) and 0xFF
            val b = c and 0xFF
            val gray1000 = 299 * r + 587 * g + 114 * b
            row[x] = if (a > 50 && gray1000 < 200_000) 0xFF000000.toInt() else -1
        }
        bitmap.setPixels(row, 0, w, 0, y, w, 1)
    }
}
