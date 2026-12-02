package com.igng.opencode.lagoon.core

import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject

internal enum class QueueCancelPhase { PREPARED, UNKNOWN, ACKNOWLEDGED, CONFIRMED }

/** One replacement request for the original session and item, retained until admission is known. */
internal class QueuedPromptReplacement private constructor(
  val sessionId: String,
  val itemId: String,
  val body: JSONObject
) {
  @Volatile var phase = QueueCancelPhase.PREPARED

  fun matchesInbox(item: JSONObject): Boolean = item.isPromptAdmission(sessionId, body.getString("id")) &&
    item.obj("payload").opt("text") == body.opt("text") && matchesContent(item.getJSONObject("payload"))

  fun matchesHistory(item: JSONObject): Boolean =
    item.opt("id") == body.opt("id") && item.opt("type") == "user" && item.opt("text") == body.opt("text") && matchesContent(item)

  /** A readback is not a POST receipt. Verify the same files, selections and metadata as well as text. */
  private fun matchesContent(payload: JSONObject): Boolean {
    if (!sameJson(body.opt("metadata"), payload.opt("metadata"))) return false
    for (field in listOf("files", "agents", "skills")) {
      val expected = body.optJSONArray(field) ?: JSONArray()
      val actual = payload.optJSONArray(field) ?: if (!payload.has(field)) JSONArray() else return false
      if (expected.length() != actual.length()) return false
      for (index in 0 until actual.length()) {
        val item = actual.optJSONObject(index) ?: return false
        val matched = when (field) {
          "files" -> {
            val uri = resolvedPromptDataUri(item, verifyBase64 = true) ?: return false
            val input = expected.getJSONObject(index)
            val actualFile = item.select("source", "name", "description", "mention").put("uri", uri)
            if (!input.has("source") && actualFile.obj("source").str("type") == "inline") actualFile.remove("source")
            sameJson(input, actualFile)
          }
          "skills" -> sameJson(expected.opt(index), item.select("id", "mention"))
          else -> sameJson(expected.opt(index), item)
        }
        if (!matched) return false
      }
    }
    return true
  }

  companion object {
    fun prepare(sessionId: String, itemId: String, original: JSONObject, action: QueueAction.Edit,
      promptFileSource: Boolean): QueuedPromptReplacement {
      try {
        require(original.opt("sessionID") == sessionId && original.opt("id") == itemId)
        require(original.opt("type") == "user" && original.opt("delivery") == Delivery.QUEUE.wire)
        val payload = original.optJSONObject("payload") ?: error("payload")
        require(payload.keys().asSequence().all { it in setOf("text", "files", "agents", "skills", "metadata") })
        val originalText = payload.opt("text") as? String ?: error("text")
        val metadata = payload.optJSONObject("metadata")?.let { JSONObject(it.toString()) }
        require(!payload.has("metadata") || metadata != null)
        val displayText = metadata?.opt("displayText") as? String
        require(metadata?.has("displayText") != true || displayText != null)
        val text = if (displayText.isNullOrEmpty() || displayText == originalText) action.text else {
          // Other composers may embed context beyond the text the user can see. Replace only the
          // unique editable span or leave the original pending input intact.
          val at = originalText.indexOf(displayText)
          require(at >= 0 && at == originalText.lastIndexOf(displayText))
          originalText.replaceRange(at, at + displayText.length, action.text)
        }
        val body = JSONObject().put("id", action.replacementId).put("text", text).put("delivery", Delivery.QUEUE.wire)
        if (metadata != null) {
          if (displayText != null) metadata.put("displayText", action.text)
          body.put("metadata", metadata)
        }
        payload.mapItems("files") { file ->
          require(file.keys().asSequence().all { it in setOf("data", "mime", "source", "name", "description", "mention") })
          val source = file.optJSONObject("source") ?: error("source")
          when (source.opt("type")) {
            "inline" -> require(source.length() == 1)
            "uri" -> require(source.length() == 2 && (source.opt("uri") as? String)?.isNotBlank() == true)
            else -> error("source")
          }
          val uri = resolvedPromptDataUri(file, verifyBase64 = true) ?: error("attachment")
          val input = JSONObject().put("uri", uri)
          if (promptFileSource) input.put("source", source)
          else if (source.opt("type") != "inline") {
            throw ApiException(422, "当前服务未声明可保留原文件来源，原消息仍在队列中")
          }
          file.copyStringIfPresent("name", input)
          file.copyStringIfPresent("description", input)
          file.copyMention(input, displayText ?: originalText, action.text)
          input
        }?.let { body.put("files", it) }
        payload.mapItems("agents") { agent ->
          require(agent.keys().asSequence().all { it == "name" || it == "mention" })
          val input = JSONObject().put("name", (agent.opt("name") as? String)?.takeIf(String::isNotBlank) ?: error("agent"))
          agent.copyMention(input, displayText ?: originalText, action.text)
          input
        }?.let { body.put("agents", it) }
        payload.mapItems("skills") { skill ->
          require(skill.keys().asSequence().all { it in setOf("id", "name", "text", "mention") })
          val input = JSONObject().put("id", (skill.opt("id") as? String)?.takeIf(String::isNotBlank) ?: error("skill"))
          skill.copyMention(input, displayText ?: originalText, action.text)
          input
        }?.let { body.put("skills", it) }
        return QueuedPromptReplacement(sessionId, itemId, body)
      } catch (_: IllegalArgumentException) {
        throw invalidEdit()
      } catch (_: IllegalStateException) {
        throw invalidEdit()
      }
    }

    private fun invalidEdit() = ApiException(422, "原排队消息包含无法完整恢复的内容，编辑草稿已保留")
  }
}

private fun JSONObject.select(vararg keys: String): JSONObject = JSONObject().apply {
  for (key in keys) if (this@select.has(key)) put(key, this@select.opt(key))
}

private fun sameJson(expected: Any?, actual: Any?): Boolean = when (expected) {
  is JSONObject -> actual is JSONObject && expected.length() == actual.length() &&
    expected.keys().asSequence().all { actual.has(it) && sameJson(expected.opt(it), actual.opt(it)) }
  is JSONArray -> actual is JSONArray && expected.length() == actual.length() &&
    (0 until expected.length()).all { sameJson(expected.opt(it), actual.opt(it)) }
  else -> expected == actual
}

private fun JSONObject.mapItems(key: String, map: (JSONObject) -> JSONObject): JSONArray? {
  if (!has(key)) return null
  val raw = optJSONArray(key) ?: error("array")
  return JSONArray().apply {
    repeat(raw.length()) { index -> put(map(raw.optJSONObject(index) ?: error("item"))) }
  }
}

private fun JSONObject.copyStringIfPresent(key: String, output: JSONObject) {
  if (has(key)) output.put(key, opt(key) as? String ?: error(key))
}

private fun JSONObject.copyMention(output: JSONObject, original: String, edited: String) {
  if (!has("mention")) return
  val mention = optJSONObject("mention") ?: error("mention")
  val start = mention.opt("start") as? Number ?: error("start")
  val end = mention.opt("end") as? Number ?: error("end")
  val text = mention.opt("text") as? String ?: error("text")
  require(mention.length() == 3 && start.toDouble() == start.toInt().toDouble() && end.toDouble() == end.toInt().toDouble())
  require(start.toInt() in 0 until end.toInt() && end.toInt() <= original.length)
  val span = original.substring(start.toInt(), end.toInt())
  val moved = if (edited.regionMatches(start.toInt(), span, 0, span.length)) start.toInt() else edited.indexOf(span)
  if (moved < 0) return
  require(moved == start.toInt() || moved == edited.lastIndexOf(span))
  output.put("mention", JSONObject().put("start", moved).put("end", moved + span.length).put("text", text))
}

private val promptMime = Regex("[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+")

/** Rebuild the URI from the bytes that were admitted, including files originally selected by path. */
internal fun resolvedPromptDataUri(file: JSONObject, verifyBase64: Boolean = false): String? {
  val mime = file.opt("mime") as? String ?: return null
  val data = file.opt("data") as? String ?: return null
  if (!promptMime.matches(mime)) return null
  if (verifyBase64) {
    val decoded = runCatching { Base64.getDecoder().decode(data) }.getOrNull() ?: return null
    if (Base64.getEncoder().encodeToString(decoded) != data) return null
  }
  return "data:$mime;base64,$data"
}
