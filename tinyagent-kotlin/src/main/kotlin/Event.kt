// Event ADT passed between input and render loops over a Channel.
// Step 1 defined the keyboard events; step 3 adds stream lifecycle events
// so the render loop can pattern-match on token chunks and cancellation
// without caring which provider produced them.
sealed class Event {
    data class Char(val ch: kotlin.Char) : Event()
    data object Backspace : Event()
    data object Enter : Event()
    data object EscapeKey : Event()
    data object Resize : Event()
    data object ExitRequested : Event()  // Ctrl-D — exit 0
    data object Interrupt : Event()      // Ctrl-C — exit 130

    // Step 3: stream lifecycle. Emitted by the render loop itself (or by
    // the streaming coroutine) and consumed inline — not sent over the
    // input channel. Kept in the ADT so `when`-dispatch stays uniform.
    data object Cancel : Event()
}
