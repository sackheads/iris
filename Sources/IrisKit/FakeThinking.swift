import Foundation

/// `/fake-thinking`'s script (#1949): a dev build plays it into the thinking bubble so the bubble can be checked by hand
/// with the same text every time. It holds each Markdown form the bubble renders, and runs long enough to scroll up mid-stream.
enum FakeThinking {
    static let command = "/fake-thinking"

    static let notice = "Playing a scripted thinking stream (dev build, no model call). Scroll the bubble up while it runs; Stop ends it."

    /// About 25 s over `fragments`, steady.
    static let pace: Duration = .milliseconds(100)

    static let script = """
        ## Reading the request

        The owner wants the **thinking bubble** checked by hand, so this text is the same on every run.
        Each line arrives a word at a time, the way a model's thinking streams.

        ### What to look at

        - Scroll the bubble up: it should **hold still** while new text arrives below.
        - Inline code such as `ThinkingNotes.append` and `ThinkingBubbleVisibility.shouldShow` should look like code.
        - A **bold phrase** should be bold, and a heading should stand out from the body.

        ## Working through it

        1. First, the stream starts and the bubble opens on its own.
        2. Then, more lines arrive at a steady pace, about ten words a second.
        3. Last, the round ends, and the bubble stays while the pointer is on it.

        Some filler so there is enough to scroll: the quick brown fox jumps over the lazy dog, and the lazy dog
        does not mind. The fox does it again, a little slower, and the dog still does not mind at all.
        Here is `one more` code span, and here is one more **bold** word, to see them mid-paragraph.

        ### Checking the end

        - Move the pointer onto the bubble before this line finishes.
        - When the stream stops, the bubble should stay until the pointer leaves it.

        ## Done

        That is the whole script. The round ends after this line.
        """

    /// The script cut after each run of spaces or line breaks, so it streams a word at a time and joins back to itself.
    static let fragments: [String] = {
        var out: [String] = []
        var current = ""
        var inGap = false
        for character in script {
            let gap = character == " " || character == "\n"
            if inGap, !gap {
                out.append(current)
                current = ""
            }
            inGap = gap
            current.append(character)
        }
        if !current.isEmpty { out.append(current) }
        return out
    }()
}
