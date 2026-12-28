package nl.denoronha.deckhand.monitor.onbar

import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone

/**
 * Chess: one Chess.com player's ratings, daily games and recent games, and the puzzle of the day, fetched by the bar
 * itself from Chess.com's public data API (no account, no key; the username is the only thing sent). The username and
 * whether to show the puzzle come from `apps.chess` in the config (`{"user","puzzle"}`). One request at a time, each
 * with its last ETag so an unchanged answer is a 304, and only while the app is open:
 *
 *  - `/pub/player/{u}/games` (the daily games in progress) every 85 seconds;
 *  - `/pub/player/{u}/stats` (ratings, best, win/loss/draw) every 10 minutes;
 *  - this month's archive `/pub/player/{u}/games/{yyyy}/{mm}` every 5 minutes, last month's every 6 hours;
 *  - `/pub/player/{u}` (name, title) and the archive list every 6 hours; `/pub/puzzle` every 3 hours.
 *
 * The games are replayed here ([Chess]), so the page gets the board, the last move and the captured pieces ready to
 * draw. A busy player's month is several MB: only what is shown is kept of it. The answer is the same as the Mac's
 * `ChessFeed.swift` gives, plus `complete` once everything was read at least once ([Feed] keeps only those).
 */
internal object ChessFeed {
    private const val API = "https://api.chess.com/pub/"
    private const val MIN = 60_000L
    private const val HOUR = 60 * MIN
    private const val SHOWN = 12

    /** One finished game, from the user's side; [pgn] and [fen] only for the newest of a month. */
    private class Done(
        val url: String, val endS: Long, val cls: String, val rules: String, val rated: Boolean, val tc: String, val eco: String?,
        val white: Boolean, val mine: JSONObject, val theirs: JSONObject, val accuracy: Pair<Double, Double>?,
        var pgn: String?, var fen: String?,
    )

    private var me = ""
    private var profile = JSONObject()
    private var stats = JSONObject()
    private var current = JSONArray()
    private var archives = emptyList<String>()
    private var months = emptyMap<String, List<Done>>()
    private var puzzle = JSONObject()
    private val fetchedAt = HashMap<String, Long>()
    private val etags = HashMap<String, String>()
    private var waitUntil = 0L
    /** Chess.com has no player by this name: no more requests until the name changes (or an hour later). */
    private var unknownUntil = 0L
    private var error: String? = null
    private var complete = false

    private class Failure(message: String) : Exception(message)

    @Synchronized fun chess(cfg: BarConfig): JSONObject {
        val o = try { JSONObject(cfg.raw).optJSONObject("apps")?.optJSONObject("chess") } catch (_: Exception) { null }
        val user = Chess.username(o?.optString("user", "") ?: "") ?: return JSONObject().put("hasUser", false).put("user", "")
        val showPuzzle = o?.optBoolean("puzzle", true) ?: true
        if (user != me) {
            me = user; profile = JSONObject(); stats = JSONObject(); current = JSONArray(); archives = emptyList(); months = emptyMap()
            fetchedAt.keys.retainAll(setOf("puzzle")); etags.keys.retainAll(setOf("puzzle"))
            unknownUntil = 0; error = null; complete = false
        }
        val now = System.currentTimeMillis()
        if (now >= waitUntil && now >= unknownUntil) {
            error = try { refresh(showPuzzle); complete = true; null } catch (f: Failure) { f.message } catch (e: Exception) {
                Log.w(TAG, "chess: ${e.message}"); "Chess.com did not answer"
            }
        }
        val out = if (complete || stats.length() > 0) build(showPuzzle) else JSONObject()
        return out.put("hasUser", true).put("user", me).put("at", now / 1000).put("complete", complete).also { j -> error?.let { j.put("error", it) } }
    }

    // ---- fetching

    private fun due(key: String, ms: Long) = System.currentTimeMillis() - (fetchedAt[key] ?: 0L) >= ms

    private fun refresh(showPuzzle: Boolean) {
        val base = API + "player/" + me
        if (due("games", 80_000)) get("$base/games", "games")?.let { current = it.optJSONArray("games") ?: JSONArray() }
        if (due("stats", 10 * MIN)) get("$base/stats", "stats")?.let { stats = it }
        if (due("profile", 6 * HOUR)) get(base, "profile")?.let { profile = it }
        // The list again as soon as a new month has started and is not in it yet.
        if (due("archives", 6 * HOUR) || archives.none { it.endsWith(monthPath()) } && due("archives", 10 * MIN)) {
            get("$base/games/archives", "archives")?.let { archives = (it.optJSONArray("archives") ?: JSONArray()).strings().filter { u -> u.startsWith(API) } }
        }
        // This month and the one before: enough for the last games and a month of rating history.
        val wanted = archives.takeLast(2)
        months = months.filterKeys { it in wanted }
        wanted.forEachIndexed { i, url ->
            if (url !in months) etags.remove(url)
            if (url !in months || due(url, if (i == wanted.size - 1) 5 * MIN - 10_000 else 6 * HOUR)) get(url, url)?.let { months = months + (url to slim(it.optJSONArray("games"))) }
        }
        if (showPuzzle && due("puzzle", 3 * HOUR)) get(API + "puzzle", "puzzle")?.let { puzzle = it }
    }

    private fun monthPath(): String = Calendar.getInstance(TimeZone.getTimeZone("UTC")).let { String.format(Locale.US, "/games/%04d/%02d", it.get(Calendar.YEAR), it.get(Calendar.MONTH) + 1) }

    /** The answer, or null when it is unchanged; throws [Failure] with what to tell the user. */
    private fun get(url: String, key: String): JSONObject? {
        val c = URL(url).openConnection() as HttpURLConnection
        try {
            c.connectTimeout = 10_000; c.readTimeout = 20_000
            c.setRequestProperty("User-Agent", USER_AGENT)
            c.setRequestProperty("Accept", "application/json")
            etags[key]?.let { c.setRequestProperty("If-None-Match", it) }
            when (val code = c.responseCode) {
                304 -> { fetchedAt[key] = System.currentTimeMillis(); return null }
                200 -> {
                    val body = c.inputStream.use { i -> ByteArrayOutputStream().also { i.copyTo(it) }.toString("UTF-8") }
                    val j = try { JSONObject(body) } catch (_: Exception) { throw Failure("Chess.com sent something the bar couldn't read") }
                    fetchedAt[key] = System.currentTimeMillis()
                    c.getHeaderField("ETag")?.let { etags[key] = it }
                    return j
                }
                404, 410 -> {
                    if (key == "profile" || key == "stats" || key == "games") {
                        unknownUntil = System.currentTimeMillis() + HOUR
                        throw Failure("Chess.com has no player called “$me”")
                    }
                    fetchedAt[key] = System.currentTimeMillis(); return JSONObject()
                }
                429 -> {
                    val s = (c.getHeaderField("Retry-After")?.toLongOrNull() ?: 60).coerceIn(10, 3600)
                    waitUntil = System.currentTimeMillis() + s * 1000
                    throw Failure("Chess.com asked to slow down")
                }
                else -> throw Failure("Chess.com answered $code")
            }
        } finally { c.disconnect() }
    }

    private fun slim(games: JSONArray?): List<Done> {
        val out = ArrayList<Done>()
        for (i in 0 until (games?.length() ?: 0)) {
            val g = games!!.optJSONObject(i) ?: continue
            val end = (g.opt("end_time") as? Number)?.toLong() ?: continue
            val w = g.optJSONObject("white") ?: continue; val b = g.optJSONObject("black") ?: continue
            val white = when (me) { w.optString("username").lowercase() -> true; b.optString("username").lowercase() -> false; else -> continue }
            val acc = g.optJSONObject("accuracies")?.let { a -> a.dbl("white")?.let { x -> a.dbl("black")?.let { y -> if (white) x to y else y to x } } }
            out.add(Done(g.optString("url"), end, g.optString("time_class"), g.optString("rules"), g.optBoolean("rated", true), g.optString("time_control"),
                g.text("eco"), white, if (white) w else b, if (white) b else w, acc, g.optString("pgn"), g.text("fen")))
        }
        out.sortBy { it.endS }
        out.dropLast(SHOWN).forEach { it.pgn = null; it.fen = null }
        return out
    }

    private fun JSONObject.text(k: String): String? = opt(k) as? String

    // ---- what the page gets

    private fun build(showPuzzle: Boolean): JSONObject {
        val out = JSONObject()
        out.put("profile", JSONObject().put("name", profile.text("name") ?: profile.text("username") ?: me).put("username", profile.text("username") ?: me)
            .put("title", profile.text("title") ?: "").put("league", profile.text("league") ?: "").put("country", profile.text("country")?.let(Chess::lastPart) ?: ""))

        // Ratings: Chess.com's current and best per time class, the change over 30 days from the games.
        val finished = months.values.flatten().sortedBy { it.endS }
        val history = HashMap<String, ArrayList<Int>>(); val counts = HashMap<String, Int>(); val startOfWindow = HashMap<String, Int>()
        val monthAgo = System.currentTimeMillis() / 1000 - 30 * 86400
        for (g in finished) {
            if (g.rules != "chess" || !g.rated || g.cls.isEmpty()) continue
            val r = g.mine.int("rating") ?: continue
            val h = history.getOrPut(g.cls) { ArrayList() }.also { it.add(r) }
            if (g.endS >= monthAgo) {
                counts[g.cls] = (counts[g.cls] ?: 0) + 1
                if (g.cls !in startOfWindow) startOfWindow[g.cls] = h.getOrNull(h.size - 2) ?: r
            }
        }
        val ratings = JSONArray()
        for ((id, label) in Chess.classes) {
            val s = stats.optJSONObject("chess_$id") ?: continue
            val last = s.optJSONObject("last")?.int("rating") ?: continue
            val d = JSONObject().put("id", id).put("label", label).put("rating", last)
            s.optJSONObject("best")?.int("rating")?.let { d.put("best", it) }
            s.optJSONObject("record")?.let { d.put("w", it.optInt("win")).put("l", it.optInt("loss")).put("d", it.optInt("draw")) }
            startOfWindow[id]?.let { d.put("delta", last - it) }
            ratings.put(d)
        }
        out.put("ratings", ratings)
        stats.optJSONObject("tactics")?.optJSONObject("highest")?.int("rating")?.let { out.put("puzzleBest", it) }
        out.put("history", JSONObject().also { j -> history.forEach { (k, v) -> j.put(k, JSONArray(v.takeLast(60))) } })
        out.put("main", counts.maxByOrNull { it.value }?.key ?: ratings.optJSONObject(0)?.optString("id") ?: "rapid")

        // Daily games in progress: the user's move first, soonest deadline first.
        val daily = (0 until current.length()).mapNotNull { current.optJSONObject(it) }.mapNotNull { g ->
            val w = g.text("white") ?: return@mapNotNull null; val b = g.text("black") ?: return@mapNotNull null
            val white = Chess.lastPart(w).lowercase() == me
            val pgn = Chess.pgn(g.optString("pgn")); val h = pgn.headers
            val d = board(pgn, g.text("fen"), g.text("rules")).put("kind", "daily").put("id", g.optString("url")).put("you", if (white) "w" else "b")
                .put("opp", h[if (white) "Black" else "White"] ?: Chess.lastPart(if (white) b else w))
                .put("turn", g.optString("turn") == if (white) "white" else "black").put("cls", "daily")
                .put("tc", Chess.timeControl(g.optString("time_control"))).put("url", shortUrl(g.optString("url")))
            h[if (white) "BlackElo" else "WhiteElo"]?.toIntOrNull()?.let { d.put("oppRating", it) }
            h[if (white) "WhiteElo" else "BlackElo"]?.toIntOrNull()?.let { d.put("youRating", it) }
            (g.opt("move_by") as? Number)?.toLong()?.takeIf { it > 0 }?.let { d.put("moveBy", it) }
            Chess.opening(h["ECOUrl"])?.let { d.put("opening", it) }
            d
        }.sortedWith(compareBy({ !it.optBoolean("turn") }, { it.optLong("moveBy", Long.MAX_VALUE) }))
        out.put("waiting", daily.count { it.optBoolean("turn") })
        val games = JSONArray(daily)

        // The last finished games, newest first.
        val recent = JSONArray()
        for (g in finished.takeLast(SHOWN).reversed()) {
            val pgn = Chess.pgn(g.pgn ?: "")
            val mine = g.mine.optString("result"); val outcome = Chess.outcome(mine)
            val d = board(pgn, g.fen, g.rules).put("kind", "done").put("id", g.url).put("you", if (g.white) "w" else "b").put("opp", g.theirs.optString("username", "?"))
                .put("result", outcome).put("how", Chess.ending(if (outcome == "win") g.theirs.optString("result") else mine))
                .put("ended", g.endS).put("cls", g.cls).put("tc", Chess.timeControl(g.tc)).put("url", shortUrl(g.url))
            g.theirs.int("rating")?.let { d.put("oppRating", it) }
            g.mine.int("rating")?.let { d.put("youRating", it) }
            g.accuracy?.let { d.put("acc", JSONArray(listOf(round1(it.first), round1(it.second)))) }
            Chess.opening(g.eco ?: pgn.headers["ECOUrl"])?.let { d.put("opening", it) }
            games.put(d)
            if (recent.length() < 10) recent.put(outcome)
        }
        out.put("games", games).put("recent", recent)

        // The puzzle of the day: every position on the way, so the page can check taps without knowing the rules.
        val pos = if (showPuzzle) puzzle.text("fen")?.let(Chess.Position::of) else null
        if (pos != null) {
            val fen = pos.placement; val toMove = if (pos.whiteToMove) "w" else "b"
            val steps = JSONArray()
            for (san in Chess.pgn(puzzle.optString("pgn")).sans) {
                val m = pos.play(san) ?: break
                steps.put(JSONObject().put("from", m.from).put("to", m.to).put("san", m.san).put("fen", pos.placement).put("check", pos.inCheck))
            }
            if (steps.length() > 0) out.put("puzzle", JSONObject().put("title", puzzle.text("title") ?: "Puzzle of the day").put("fen", fen).put("toMove", toMove)
                .put("steps", steps).put("url", shortUrl(puzzle.optString("url"))))
        }
        return out
    }

    private fun shortUrl(s: String) = s.replace("https://www.", "")

    /** One game's position: the board, whose move, the last move and check, the captured pieces and the last moves
     *  written out. A game the rules here do not cover (Chess960) gets only Chess.com's own position. */
    private fun board(pgn: Chess.Game, fen: String?, rules: String?): JSONObject {
        val d = JSONObject()
        var pos = fen?.let(Chess.Position::of)
        if (rules == null || rules == "chess") {
            val (moves, end) = Chess.replay(pgn)
            if (moves.size == pgn.sans.size) {
                pos = end
                moves.lastOrNull()?.let { d.put("last", JSONArray(listOf(it.from, it.to))) }
                d.put("ply", moves.size)
                // "11. Ng5 Nbd5": the last six half-moves, numbered from the game's start.
                val start = pgn.headers["FEN"]
                val offset = if (start?.let(Chess.Position::of)?.whiteToMove == false) 1 else 0
                val first = start?.trim()?.substringAfterLast(' ')?.toIntOrNull() ?: 1
                val from = maxOf(0, moves.size - 6)
                d.put("moves", JSONArray((from until moves.size).map { i ->
                    val ply = i + offset; val n = first + ply / 2
                    if (ply % 2 == 0) "$n. ${moves[i].san}" else if (i == from) "$n… ${moves[i].san}" else moves[i].san
                }))
            }
        }
        val p = pos ?: return d
        return d.put("fen", p.placement).put("toMove", if (p.whiteToMove) "w" else "b").put("check", p.inCheck)
            .put("lost", JSONObject().put("w", p.missing(true)).put("b", p.missing(false))).put("diff", p.materialDiff)
    }
}
