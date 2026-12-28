package nl.denoronha.deckhand.monitor.onbar

import java.net.URLDecoder
import kotlin.math.abs

/**
 * The pure parts of the Chess app, the same as the Mac's `UltraBarKit/Chess.swift`: positions from FEN, a game's moves
 * from its PGN replayed square by square (for the last move, the check and the captured pieces), and the small readings
 * of Chess.com's public data. Plain Kotlin without Android, so it can be checked on real games off the bar.
 */
internal object Chess {
    /** 0 = a1, 7 = h1, 56 = a8, 63 = h8; null when [name] is not a square. */
    fun square(name: String): Int? =
        if (name.length == 2 && name[0] in 'a'..'h' && name[1] in '1'..'8') (name[1] - '1') * 8 + (name[0] - 'a') else null
    fun name(sq: Int): String = "${'a' + sq % 8}${sq / 8 + 1}"

    class Move(val from: Int, val to: Int, val san: String)

    private val knight = listOf(1 to 2, 2 to 1, 2 to -1, 1 to -2, -1 to -2, -2 to -1, -2 to 1, -1 to 2)
    private val kingSteps = listOf(1 to 0, 1 to 1, 0 to 1, -1 to 1, -1 to 0, -1 to -1, 0 to -1, 1 to -1)
    private val straight = listOf(1 to 0, -1 to 0, 0 to 1, 0 to -1)
    private val diagonal = listOf(1 to 1, 1 to -1, -1 to 1, -1 to -1)

    /** Pieces as FEN letters (upper case white, null empty), the side to move, castling rights, the en passant square. */
    class Position private constructor(private val board: Array<Char?>, whiteToMove: Boolean, private var castling: Set<Char>, private var enPassant: Int?) {
        var whiteToMove = whiteToMove; private set

        companion object {
            private const val START = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"
            fun start(): Position = of(START)!!

            fun of(fen: String): Position? {
                val f = fen.split(' ').filter { it.isNotEmpty() }
                val ranks = (f.firstOrNull() ?: return null).split('/')
                if (ranks.size != 8) return null
                val b = arrayOfNulls<Char>(64)
                ranks.forEachIndexed { i, r ->
                    var file = 0
                    for (ch in r) {
                        if (ch in '0'..'9') { file += ch - '0'; continue }
                        if (ch !in "pnbrqkPNBRQK" || file >= 8) return null
                        b[(7 - i) * 8 + file] = ch; file++
                    }
                    if (file != 8) return null
                }
                return Position(b, f.getOrNull(1) != "b", f.getOrNull(2)?.filter { it in "KQkq" }?.toSet() ?: emptySet(), f.getOrNull(3)?.let(::square))
            }
        }

        private fun copy() = Position(board.copyOf(), whiteToMove, castling, enPassant)

        val placement: String get() = (7 downTo 0).joinToString("/") { rank ->
            val row = StringBuilder(); var empty = 0
            for (file in 0..7) {
                val p = board[rank * 8 + file]
                if (p == null) { empty++; continue }
                if (empty > 0) { row.append(empty); empty = 0 }
                row.append(p)
            }
            if (empty > 0) row.append(empty)
            row.toString()
        }

        private fun at(file: Int, rank: Int): Int? = if (file in 0..7 && rank in 0..7) rank * 8 + file else null
        private fun isMan(sq: Int?, kind: Char, white: Boolean): Boolean = sq?.let { board[it] }?.let { it.isUpperCase() == white && it.lowercaseChar() == kind } ?: false

        fun attacked(sq: Int, byWhite: Boolean): Boolean {
            val f = sq % 8; val r = sq / 8
            val pawnRank = r + if (byWhite) -1 else 1      // an attacking white pawn stands one rank below
            if (isMan(at(f - 1, pawnRank), 'p', byWhite) || isMan(at(f + 1, pawnRank), 'p', byWhite)) return true
            if (knight.any { (df, dr) -> isMan(at(f + df, r + dr), 'n', byWhite) }) return true
            if (kingSteps.any { (df, dr) -> isMan(at(f + df, r + dr), 'k', byWhite) }) return true
            fun slides(dirs: List<Pair<Int, Int>>, kinds: String) = dirs.any { (df, dr) ->
                val p = generateSequence(1) { it + 1 }.map { at(f + df * it, r + dr * it) }.takeWhile { it != null }.firstNotNullOfOrNull { board[it!!] }
                p != null && p.isUpperCase() == byWhite && p.lowercaseChar() in kinds
            }
            return slides(straight, "rq") || slides(diagonal, "bq")
        }

        private fun kingAttacked(white: Boolean): Boolean {
            val k = board.indexOf(if (white) 'K' else 'k')
            return k >= 0 && attacked(k, !white)
        }
        val inCheck: Boolean get() = kingAttacked(whiteToMove)

        /** Where a piece of [kind] of the side to move could come from to reach [to], ignoring pins. */
        private fun origins(kind: Char, to: Int, capture: Boolean): List<Int> {
            val white = whiteToMove; val f = to % 8; val r = to / 8
            fun mine(sq: Int?) = isMan(sq, kind, white)
            return when (kind) {
                'p' -> {
                    val dir = if (white) 1 else -1
                    if (capture) listOf(-1, 1).mapNotNull { at(f + it, r - dir) }.filter { mine(it) }
                    else {
                        val one = at(f, r - dir)
                        when {
                            board[to] != null || one == null -> emptyList()
                            mine(one) -> listOf(one)
                            board[one] == null && r == (if (white) 3 else 4) -> listOfNotNull(at(f, r - 2 * dir)).filter { mine(it) }
                            else -> emptyList()
                        }
                    }
                }
                'n' -> knight.mapNotNull { (df, dr) -> at(f + df, r + dr) }.filter { mine(it) }
                'k' -> kingSteps.mapNotNull { (df, dr) -> at(f + df, r + dr) }.filter { mine(it) }
                else -> (when (kind) { 'r' -> straight; 'b' -> diagonal; else -> straight + diagonal }).mapNotNull { (df, dr) ->
                    generateSequence(1) { it + 1 }.map { at(f + df * it, r + dr * it) }.takeWhile { it != null }.firstOrNull { board[it!!] != null }?.takeIf { mine(it) }
                }
            }
        }

        private fun place(from: Int, to: Int, ep: Boolean, promotion: Char?) {
            val piece = board[from]
            board[to] = if (promotion != null && piece != null) (if (piece.isUpperCase()) promotion.uppercaseChar() else promotion.lowercaseChar()) else piece
            board[from] = null
            if (ep) board[to + if (whiteToMove) -8 else 8] = null
        }

        /** Plays one move in standard algebraic notation (`e4`, `Nbd7`, `exd6`, `O-O-O`, `e8=Q+`); null, and nothing
         *  changed, when it is not a legal move here. */
        fun play(sanIn: String): Move? {
            val san = sanIn.trim('+', '#', '!', '?', ' ')
            val white = whiteToMove
            if (san == "O-O" || san == "0-0" || san == "O-O-O" || san == "0-0-0") {
                val home = if (white) 0 else 56; val long = san.length > 3
                val king = home + 4; val to = home + if (long) 2 else 6
                val rook = home + if (long) 0 else 7; val rookTo = home + if (long) 3 else 5
                if (!isMan(king, 'k', white) || !isMan(rook, 'r', white)) return null
                if ((if (long) 1..3 else 5..6).any { board[home + it] != null }) return null
                if ((if (long) 2..4 else 4..6).any { attacked(home + it, !white) }) return null
                board[to] = board[king]; board[king] = null; board[rookTo] = board[rook]; board[rook] = null
                castling = castling - (if (white) setOf('K', 'Q') else setOf('k', 'q'))
                enPassant = null; whiteToMove = !white
                return Move(king, to, sanIn)
            }
            var body = san
            var promotion: Char? = null
            val eq = body.indexOf('=')
            if (eq >= 0) { promotion = body.getOrNull(eq + 1); body = body.substring(0, eq) }
            else if (body.length >= 3 && body.last() in "QRBN" && body.first() in 'a'..'h') { promotion = body.last(); body = body.dropLast(1) }
            if (body.length < 2) return null
            val to = square(body.takeLast(2)) ?: return null
            var head = body.dropLast(2)
            var kind = 'p'
            if (head.isNotEmpty() && head[0] in "KQRBN") { kind = head[0].lowercaseChar(); head = head.drop(1) }
            val capture = 'x' in head
            var fromFile: Int? = null; var fromRank: Int? = null
            for (ch in head.filter { it != 'x' }) when (ch) {
                in 'a'..'h' -> fromFile = ch - 'a'
                in '1'..'8' -> fromRank = ch - '1'
                else -> return null
            }
            val target = board[to]
            if (target != null && target.isUpperCase() == white) return null
            val ep = kind == 'p' && capture && target == null && to == enPassant
            if (kind == 'p' && capture && target == null && !ep) return null
            fun after(from: Int) = copy().also { it.place(from, to, ep, promotion) }
            var cands = origins(kind, to, capture || target != null).filter { (fromFile == null || it % 8 == fromFile) && (fromRank == null || it / 8 == fromRank) }
            // Two pieces could go there: the one that is not pinned to its king is meant.
            if (cands.size > 1) cands = cands.filter { !after(it).kingAttacked(white) }
            val from = cands.singleOrNull() ?: return null
            if (after(from).kingAttacked(white)) return null
            place(from, to, ep, promotion)
            // Castling rights: a king or rook that moves, or a rook that is taken, ends them.
            for ((sq, right) in listOf(4 to "KQ", 0 to "Q", 7 to "K", 60 to "kq", 56 to "q", 63 to "k")) if (from == sq || to == sq) castling = castling - right.toSet()
            enPassant = if (kind == 'p' && abs(to - from) == 16) (from + to) / 2 else null
            whiteToMove = !white
            return Move(from, to, sanIn)
        }

        /** Material on the board, white minus black (pawn 1, knight and bishop 3, rook 5, queen 9). */
        val materialDiff: Int get() = board.filterNotNull().sumOf { p ->
            val v = when (p.lowercaseChar()) { 'p' -> 1; 'n', 'b' -> 3; 'r' -> 5; 'q' -> 9; else -> 0 }
            if (p.isUpperCase()) v else -v
        }

        /** The pieces one side has lost, as FEN letters, most valuable first: what is missing from the starting set (a
         *  promoted pawn counts as the piece it became). */
        fun missing(white: Boolean): String {
            val full = listOf('q' to 1, 'r' to 2, 'b' to 2, 'n' to 2)
            fun have(k: Char) = board.count { it != null && it.isUpperCase() == white && it.lowercaseChar() == k }
            val promoted = full.sumOf { (k, n) -> maxOf(0, have(k) - n) }
            return (full + ('p' to 8 - promoted)).joinToString("") { (k, n) -> (if (white) k.uppercaseChar() else k).toString().repeat(maxOf(0, n - have(k))) }
        }
    }

    // ---- PGN

    class Game(val headers: Map<String, String>, val sans: List<String>)

    /** Headers and main-line moves of one PGN game: comments, variations, NAGs, move numbers and the result left out. */
    fun pgn(text: String): Game {
        val headers = HashMap<String, String>()
        val moves = StringBuilder()
        for (line in text.lineSequence()) {
            val t = line.trim()
            val sp = t.indexOf(' ')
            if (t.startsWith("[") && t.endsWith("]") && sp > 0) headers[t.substring(1, sp)] = t.substring(sp + 1, t.length - 1).trim().removeSurrounding("\"")
            else moves.append(t.substringBefore(';')).append(' ')
        }
        val clean = StringBuilder(); var brace = false; var paren = 0
        for (ch in moves) when {
            brace -> if (ch == '}') brace = false
            ch == '{' -> brace = true
            ch == '(' -> paren++
            ch == ')' -> paren = maxOf(0, paren - 1)
            paren == 0 -> clean.append(ch)
        }
        val results = setOf("1-0", "0-1", "1/2-1/2", "*")
        // A move number (`12.`, `12...`, or glued to the move as `12.e4`); `0-0` has digits but no dot.
        val sans = clean.split(' ').filter { it.isNotEmpty() && it !in results }.map { it.replace(Regex("^[0-9]+\\.+"), "") }.filter { it.isNotEmpty() && !it.startsWith("$") }
        return Game(headers, sans)
    }

    /** Replays a game from its start (the `FEN` header, else the normal start); stops at the first move it cannot play,
     *  so fewer moves than `sans` means the record was not understood to the end. */
    fun replay(game: Game): Pair<List<Move>, Position> {
        val pos = game.headers["FEN"]?.let(Position::of) ?: Position.start()
        val moves = ArrayList<Move>()
        for (san in game.sans) moves.add(pos.play(san) ?: break)
        return moves to pos
    }

    // ---- Chess.com readings

    /** `https://api.chess.com/pub/player/erik` → `erik`. */
    fun lastPart(url: String): String = url.split('/').lastOrNull { it.isNotEmpty() } ?: url

    /** `https://www.chess.com/openings/Pirc-Defense-2.d4-Nf6-3.Bd3-e5` → `Pirc Defense` (the name, without the moves). */
    fun opening(url: String?): String? {
        val words = ArrayList<String>()
        for (w in lastPart(url ?: return null).split('-').filter { it.isNotEmpty() }) {
            // The moves start at a number ("2.d4") or after an ellipsis glued to a word ("Variation...5.d3").
            val dots = w.indexOf("...")
            if (dots >= 0) { if (dots > 0) words.add(w.substring(0, dots)); break }
            if (w[0].isDigit() || (w.length <= 3 && '.' in w)) break
            words.add(w)
        }
        val s = words.joinToString(" ")
        return (try { URLDecoder.decode(s.replace("+", "%2B"), "UTF-8") } catch (_: Exception) { s }).ifEmpty { null }
    }

    /** Chess.com's result code for one side as win, draw or loss. */
    fun outcome(code: String): String = when (code) {
        "win" -> "win"
        "agreed", "repetition", "stalemate", "insufficient", "50move", "timevsinsufficient" -> "draw"
        else -> "loss"
    }

    /** How a game ended, in words, from the loser's (or a draw's) result code. */
    fun ending(code: String): String = when (code) {
        "checkmated" -> "checkmate"; "resigned" -> "resignation"; "timeout" -> "time"; "abandoned" -> "abandonment"; "agreed" -> "agreement"
        "insufficient", "timevsinsufficient" -> "insufficient material"; "50move" -> "50-move rule"; else -> code
    }

    /** The order the time classes are shown in, with their labels. */
    val classes = listOf("rapid" to "Rapid", "blitz" to "Blitz", "bullet" to "Bullet", "daily" to "Daily")

    /** `1/259200` → `3 days`, `600` → `10 min`, `180+2` → `3 | 2`. */
    fun timeControl(s: String): String {
        if (s.startsWith("1/")) s.drop(2).toIntOrNull()?.let { val d = it / 86400; return if (d == 1) "1 day" else "$d days" }
        val parts = s.split('+').mapNotNull { it.toIntOrNull() }
        val base = parts.firstOrNull() ?: return s
        val minutes = if (base < 60) "${base}s" else if (base % 60 == 0) "${base / 60}" else String.format(java.util.Locale.US, "%.1f", base / 60.0)
        return if (parts.size > 1 && parts[1] > 0) "$minutes | ${parts[1]}" else if (base >= 60) "$minutes min" else minutes
    }

    /** A username Deckhand sent (it cleans what was typed); null when it cannot be one, so nothing odd gets into a URL. */
    fun username(s: String): String? = s.trim().lowercase().takeIf { it.matches(Regex("^[a-z0-9_-]{3,25}$")) }
}
