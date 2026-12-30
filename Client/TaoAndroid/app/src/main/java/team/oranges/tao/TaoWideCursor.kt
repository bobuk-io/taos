package team.oranges.tao

import android.database.Cursor
import android.database.CursorWrapper
import android.database.sqlite.SQLiteDatabase

/** A value of a wide column past this many bytes stays out of the row and is read on its own, in chunks. */
internal const val TAO_WIDE_VALUE_BYTES = 64 * 1024

/** One chunk of such a value: well inside the 2 MB window with room for the row around it. */
private const val WIDE_CHUNK_BYTES = 1024 * 1024

/**
 * `SELECT columns FROM table tail`, for tables whose `wide` columns may hold more than SQLite's 2 MB
 * cursor window: one row that does not fit makes the whole query throw, so a single message with a
 * file inside it would stop the outbox and the launch. A wide value longer than
 * [TAO_WIDE_VALUE_BYTES] comes as its length instead, and [TaoWideCursor] fetches it by its row when
 * it is asked for. The caller reads the rows as from any cursor.
 */
internal fun SQLiteDatabase.wideQuery(table: String, columns: List<String>, wide: Set<String>, tail: String = "", args: Array<String>? = null): Cursor {
    val selected = columns.joinToString { column ->
        if (column !in wide) return@joinToString column
        val length = "length(CAST($column AS BLOB))"
        // Negative for text, positive for bytes: a wide column never holds a number of its own.
        "CASE WHEN $length > $TAO_WIDE_VALUE_BYTES THEN (CASE typeof($column) WHEN 'text' THEN -$length ELSE $length END) ELSE $column END"
    }
    return TaoWideCursor(rawQuery("SELECT $selected, rowid FROM $table $tail", args), this, table, columns, wide)
}

private class TaoWideCursor(cursor: Cursor, private val database: SQLiteDatabase, private val table: String,
                            private val columns: List<String>, private val wide: Set<String>) : CursorWrapper(cursor) {
    /** The length the query put in place of a long value; null when the value itself is in the row. */
    private fun longLength(index: Int): Long? =
        if (columns.getOrNull(index) in wide && super.getType(index) == Cursor.FIELD_TYPE_INTEGER) super.getLong(index) else null

    override fun getType(index: Int): Int = when (val length = longLength(index)) {
        null -> super.getType(index)
        else -> if (length < 0) Cursor.FIELD_TYPE_STRING else Cursor.FIELD_TYPE_BLOB
    }

    override fun getBlob(index: Int): ByteArray = longLength(index)?.let { read(index, Math.abs(it)) } ?: super.getBlob(index)

    override fun getString(index: Int): String? =
        longLength(index)?.let { String(read(index, Math.abs(it)), Charsets.UTF_8) } ?: super.getString(index)

    private fun read(index: Int, length: Long): ByteArray {
        val row = super.getLong(columns.size)
        val out = ByteArray(Math.toIntExact(length))
        var offset = 0
        while (offset < out.size) {
            val chunk = database.rawQuery("SELECT substr(CAST(${columns[index]} AS BLOB), ${offset + 1}, $WIDE_CHUNK_BYTES) FROM $table WHERE rowid = $row", null)
                .use { if (it.moveToFirst()) it.getBlob(0) else null }
            check(chunk != null && chunk.isNotEmpty() && offset + chunk.size <= out.size) { "A row of $table changed while it was read." }
            chunk.copyInto(out, offset)
            offset += chunk.size
        }
        return out
    }
}
