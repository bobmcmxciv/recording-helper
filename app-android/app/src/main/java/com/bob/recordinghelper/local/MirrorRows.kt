package com.bob.recordinghelper.local

import android.util.JsonReader
import android.util.JsonToken
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/** Mirrors can exceed the heap when decoded as a String. Keep only the current row. */
internal fun File.mirrorRows(key: String): Sequence<JSONObject> = sequence {
    JsonReader(bufferedReader()).use { reader ->
        reader.beginObject()
        while (reader.hasNext()) {
            if (reader.nextName() != key) {
                reader.skipValue()
                continue
            }
            reader.beginArray()
            while (reader.hasNext()) yield(reader.readValue() as JSONObject)
            reader.endArray()
        }
        reader.endObject()
        check(reader.peek() == JsonToken.END_DOCUMENT)
    }
}

private fun JsonReader.readValue(): Any = when (peek()) {
    JsonToken.BEGIN_OBJECT -> {
        beginObject()
        val obj = JSONObject()
        while (hasNext()) obj.put(nextName(), readValue())
        endObject()
        obj
    }
    JsonToken.BEGIN_ARRAY -> {
        beginArray()
        val array = JSONArray()
        while (hasNext()) array.put(readValue())
        endArray()
        array
    }
    JsonToken.BOOLEAN -> nextBoolean()
    JsonToken.STRING -> nextString()
    JsonToken.NUMBER -> nextString().let { it.toLongOrNull() ?: it.toDouble() }
    JsonToken.NULL -> { nextNull(); JSONObject.NULL }
    else -> error("Invalid mirror value")
}
