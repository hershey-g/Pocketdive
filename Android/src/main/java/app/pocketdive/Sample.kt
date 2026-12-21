// SPDX-License-Identifier: GPL-3.0-only
package app.pocketdive

import android.graphics.*

// Static sample content, rendered locally. Uses the same viewer as a live frame.
internal fun sampleDesktop(): Bitmap {
    val image = Bitmap.createBitmap(1440, 900, Bitmap.Config.ARGB_8888)
    val canvas = Canvas(image)
    val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    fun text(value: String, x: Int, y: Int, size: Int, color: Int, bold: Boolean = false) {
        paint.textSize = size.toFloat()
        paint.typeface = if (bold) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
        paint.color = color
        canvas.drawText(value, x.toFloat(), y.toFloat(), paint)
    }
    val ink = Color.rgb(20, 47, 59)
    val sea = Color.rgb(8, 106, 107)
    val slate = Color.rgb(80, 102, 116)
    paint.shader = LinearGradient(0f, 0f, 1440f, 900f, Color.rgb(31, 67, 96),
        Color.rgb(39, 151, 148), Shader.TileMode.CLAMP)
    canvas.drawPaint(paint)
    paint.shader = null
    paint.color = Color.WHITE
    canvas.drawRoundRect(90f, 64f, 1350f, 836f, 24f, 24f, paint)
    listOf(0xfffa8174, 0xffffc568, 0xff52c997).forEachIndexed { index, color ->
        paint.color = color.toInt()
        canvas.drawCircle(130f + index * 31, 102f, 10f, paint)
    }
    text("Field notes     /     Summer trips", 558, 111, 23, slate)
    paint.color = Color.rgb(219, 237, 231)
    canvas.drawRect(90f, 138f, 1350f, 410f, paint)
    paint.color = Color.rgb(255, 176, 105)
    canvas.drawCircle(1100f, 246f, 66f, paint)
    fun ridge(start: Float, peak: Float, top: Float, color: Int) {
        val path = Path().apply {
            moveTo(start, 410f)
            lineTo(peak, top)
            lineTo(1350f, 365f)
            lineTo(1350f, 410f)
            close()
        }
        paint.color = color
        canvas.drawPath(path, paint)
    }
    ridge(530f, 918f, 204f, Color.rgb(103, 180, 166))
    ridge(824f, 1220f, 249f, sea)
    ridge(650f, 1000f, 326f, ink)
    text("TRIP  03    /    SATURDAY", 150, 225, 22, sea, true)
    text("North coast", 146, 310, 68, ink, true)
    text("One day along the water", 150, 361, 28, slate)
    text("Itinerary", 150, 490, 35, ink, true)
    val stops = listOf(
        Triple("08:30", "Harbor overlook", "Meet at the lighthouse"),
        Triple("11:00", "Cliff trail", "Follow the blue markers"),
        Triple("14:30", "Picnic by the bay", "Bring a blanket and water"),
        Triple("18:00", "Sunset ferry", "Board at pier three")
    )
    stops.forEachIndexed { index, (time, title, note) ->
        val y = 560 + index * 70
        text(time, 150, y, 27, sea, true)
        text(title, 355, y, 29, ink, true)
        text(note, 805, y, 27, slate)
    }
    return image
}
