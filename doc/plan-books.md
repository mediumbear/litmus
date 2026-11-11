# Books and Shelves

This plan lets one project have many books. The first project it is for is the Hop virtual machine: a book on the VM's implementation, one on the live coding environment, a programmer's guide with sample code of its own, and a book for each sample app or game. They share one source root.

Two features carry it:

1. **The shelf.** A file, `litmus.shelf`, lists the books. Every command can act on all of them, each book keeps its own map, and no two books tangle the same file.
2. **Quotes.** A block labeled `… :quote: path` shows code that the document does not own. Tangle ignores it, and untangle copies the file's current lines into it. This is how the guide shows the VM's code, and how one book shows a few lines another book explains.

The rules are in the spec: Quotes (Q1 to Q9), Shelves (K1 to K8, C13 to C15), and the rules they change (L1, L4, C7, C11, N3, I1, W2, E6, B1, V7, V8).

The ground rules of `doc/plan.md` apply: the spec first, Zig 0.17 with only the standard library, no regular expressions, `zig build test`, `cases` and `self` before each commit, one commit per phase, and changes to Litmus carried into the book with `litmus untangle`, with the prose it asks for.

## Why It Is Built This Way

- **A file has one owner.** Every line of a tangled file comes from exactly one document line (C2, C3), and that is what makes untangle exact. Books keep this by owning disjoint files (K5). A book that wants to show another book's code quotes it.
- **Quotes stay out of tangle.** They are not in any excerpt, and not in the documents' hash. So U1, U7 and U9 do not change: a quote can never cause a conflict, and refreshing one never changes what tangle writes.
- **A quote is found by its own lines.** Line numbers break at the first edit above the quote. Markers in the code are a burden the code's owner did not ask for, and code that has no book has none. Positions kept in the map would be lost with the map, which is not committed. A quote's lines are always there, and they are enough while the code changes a little at a time. When the code is rewritten, untangle reports the quote and a writer picks the lines again.
- **One map per book.** Today a run replaces the whole map with its own set's files (`main.zig`, the calls to `map.render`), so two sets in one `DIR` overwrite each other's maps, and T5 reports the other set's files as orphans. `.litmus/maps/ID` fixes both.
- **A quote's path is an input.** It is relative to its document, like an include and a style file, and `:litmus-dir:` does not apply. A guide with `:litmus-dir: guide/examples` for its own samples can still quote `../../vm/src/frame.zig`.

## Refreshing a Quote

A quote is a list of parts, separated by elisions, and an indent. For each file a set's quotes name, the file is read once.

**Fresh.** Search the file for the first part, with the indent put in front of each non-empty line. Each later part is searched for after the end of the one before it, at least one line further on. Searching is a scan for the part's first line, then a comparison of the rest. Most quotes are fresh, so this is the case that must be fast.

**Stale.** For each part, in order, in the file after the previous part:

1. Take the part's lines that occur once in the part and once in the rest of the file. These are anchors.
2. Keep the longest run of anchors that comes in the same order in both, as patience diff does. If fewer than half the part's non-empty lines are anchors or equal lines next to them, report it (Q6).
3. The window is the file from a little before the first anchor to a little after the last, as far as the part reaches beyond its anchors.
4. Diff the part against the window with `diff.zig` (U2). The part's first line becomes a file line, either equal or the line that replaced it in a hunk of one changed line. The same goes for its last line. If either became nothing, report it.
5. The part's new lines are the file's lines between those two. Take the indent off each. A non-empty line that does not start with it is reported.

Then the elisions go back between the new parts, and the block's lines are replaced in the document, as untangle already does for its own edits. The `needs prose` lines and the final check (U9) work as before.

The indent: a quote's indent is the longest string that, put in front of the quote's first non-empty line, gives a line of the file. When a part is found, its indent is checked against every one of its lines.

## Phases

- **P0, spec.** Q1 to Q9, K1 to K8, C13 to C15, and the changes to L1, L4, C7, C11, N3, I1, W2, E6, B1, V7 and V8. Drafted, for review.
- **P1 and P2 were built together**, since the refreshing of parts is the same code with one part or many.
- **P1, quotes without elisions.** `:quote:` parsed (L1, C11), ignored by resolve and tangle (Q2), C7 for its path. Fresh or stale (Q4), `check` reporting stale quotes (Q8), untangle refreshing them (Q5, Q6, Q7), also when no tangled file changed. `litmus quotes` (Q9) without the shelf part. `blocks` lists quotes (B1). Golden cases: fresh, stale and refreshed, a quote with a removed indent, a missing file, a rewritten function reported, a hand-edited quote overwritten, a quote in a Markdown document, and a document that only quotes and tangles nothing.
- **P2, elisions.** Parts (Q3), matched in order with a gap (Q4), refreshed one by one (Q5), and overlap or order reported (Q6). Cases: an elision at the start, at the end, two in a row, a part that moved past the next part.
- **P3, the shelf.** `litmus.shelf` read (K1, C13). Books as document sets (K2, C14). Commands with no documents, `-b`, and a `book ID` line before each book's output (K3, N3). Maps at `DIR/.litmus/maps/ID` (K4). Ownership checked against the other books' documents before any command acts (K5, C15). `where` across books (K6). `litmus shelf` (K8). Cases: a shelf of two books, two books that tangle one file, a document in two books, a bad shelf line, `where` naming the book, one book tangled without touching the other's map.
- **P3 also did part of P4:** watch already acts on the whole shelf and watches the shelf file (K7), and live pages read every book's map. Tangling the whole shelf passes over a companion, and K3 says so now. The implementation book has chapter 13, on shelves.
- **P4, watch, init and the guide.** Watch over the shelf and the files quotes name (K7, W2). `init` with no documents (I1). `litmus guide` and the `litmus-document` skill learn about books and quotes: when to quote, and that a quote is changed by changing its file.
- **P4 done:** init writes the paragraph for a shelf, the guide and the skill know books and quotes, and live pages open a quote's file (E6, server side; the weave's link is P5). A watch test over a shelf found that a file tangled by one book and quoted by another was watched twice, and looked changed on every look; `syncAll` now watches each path once.
- **P5, the weave.** Quote labels and elisions (V7), with `from TITLE` from `litmus quotes` in a shelf. `book:` links and the shelf page (V8). Each book woven into its folder by a build script that reads `litmus shelf`. Live pages open a quote's file at its line (E6). For links into a split book, each book's main page carries a table from anchor to page, and the link goes through it.
- **P5 done:** `litmus quotes` gives `from ID DOCUMENT:LINE (EXCERPT)` in a shelf, sharing `where`'s lookup of the books' maps. The weave runs `litmus shelf` and `litmus quotes` (the command is `$LITMUS`, or `litmus`), from the directory of the shelf. Every labeled block in a shelf gets an anchor named by its document and label line, which is what a quote's `from` links to. A split book's main page sends an anchor that is on another page there. A `book:` link to a book the shelf does not have is a warning, so a build with `--failure-level WARN` stops on it. The build script is P6.
- **P6, Litmus as a shelf.** This repository becomes the first shelf: `spec` (`doc/litmus.adoc`) and `implementation` (`doc/implementation.adoc`), with `doc/index.adoc` as the shelf page, and `doc/build.sh` and `AGENTS.md` changed to match. The implementation book gets chapters for the new code, through untangle.
- **P6 done:** `litmus.shelf` names `spec` and `implementation`. `doc/build.sh` runs from the root and weaves each book into `doc/build/ID/`, with `doc/index.adoc` as the shelf page. The build's check and the self test use the book's map. Becoming a shelf showed that `where` must fall back to `DIR/.litmus/map` when no book tangles the file, and K6 says so now.
- **P7, a trial on Hop,** with the user: the VM book adopted or moved under the shelf, the guide written with quotes, and one sample app's book. What it teaches goes back into the spec.

## Open Questions

- **Assemble and quotes.** A placeholder could stand for a quote of the skeleton's code, so a review document can quote lines it does not own. Not needed yet.
- **Quoting by excerpt name.** In a shelf, `… :quote: path :excerpt: Frame.push` could name the block a quote follows. The book's map would then find it exactly, even after a rewrite. Worth it only if content matching proves too weak in the trial.
- **Checking `book:` links.** `check` could report links to books or anchors that do not exist. That needs the anchors of every book, which only the weave knows today.
